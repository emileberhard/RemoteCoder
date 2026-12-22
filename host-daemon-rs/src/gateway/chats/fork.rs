use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use futures_util::future::join_all;
use serde::Deserialize;
use serde_json::{Value, json};

use super::{Activity, invalid, single, store_error};
use crate::chats::store::{ForkRequest, ForkedMember};
use crate::chats::{Fork, HISTORY_ONLY, Harness, Member, Selection, TimelineTurn};
use crate::gateway::Gateway;
use crate::gateway::claude_fork::ClaudeForkSource;
use crate::gateway::fork_note::{ForkEnd, fork_note};
use crate::gateway::transport::ClientFrame;
use crate::providers::claude::projection::ForkBoundary;
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};

const GEMINI: &str = "antigravity:antigravity";
const CODEX_FORK_TIMEOUT: Duration = Duration::from_secs(150);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ForkParams {
    last_turn_id: Option<String>,
    last_item_id: Option<String>,
}

struct ForkPoint {
    position: u64,
    member: String,
    turn: String,
    newest: bool,
}

struct Cut {
    member: Member,
    turn: String,
    item: Option<String>,
}

struct Copied {
    source: Member,
    native: String,
    model_provider: Option<String>,
}

impl Gateway {
    pub(in crate::gateway) async fn fork_chat(
        self: &Arc<Self>,
        chat: &str,
        params: Value,
    ) -> RpcResult {
        let request: ForkParams =
            serde_json::from_value(params).map_err(|error| invalid(error.to_string()))?;
        if request.last_item_id.is_some() && request.last_turn_id.is_none() {
            return Err(invalid("thread/fork lastItemId requires lastTurnId"));
        }
        let rows = self
            .chats
            .store
            .timeline(chat, None, None, i64::MAX as usize, false)
            .await?;
        let members = self.chat_members(chat).await?;
        let stored = self.chats.store.chat(chat).await?;
        let point = self
            .fork_point(chat, &rows, &members, request.last_turn_id)
            .await?;
        let cuts = self
            .fork_cuts(chat, &rows, members, &point, request.last_item_id.as_ref())
            .await?;
        let current = self
            .effective_selection(chat, Harness::for_thread(chat), stored.as_ref())
            .await?;
        let owner = cuts
            .iter()
            .map(|cut| &cut.member)
            .find(|member| member.native == point.member)
            .ok_or_else(|| super::missing_turn(chat, &point.turn))?;
        let author = if point.newest && request.last_item_id.is_none() {
            None
        } else {
            self.turn_selection(chat, owner, &point.turn, &rows).await
        };
        let revision = match (&author, &stored) {
            (None, Some(stored)) => Some(stored.revision),
            _ => None,
        };
        let target = match (&author, &stored) {
            (Some(author), _) if author.provider == Harness::Antigravity => Some(GEMINI.to_owned()),
            (None, Some(stored)) => stored.target.clone(),
            (None, None) if owner.harness == Harness::Antigravity => Some(GEMINI.to_owned()),
            _ => owner.model_provider.clone(),
        };
        let source = self
            .review_header(chat)
            .await
            .map_err(|_| RpcError::conversation_unresolved(chat))?;
        let cwd = self.chat_cwd(chat, stored.as_ref()).await?;
        let note = fork_note(&source["thread"], ForkEnd::AfterTurn)?;
        let mut coverage = HashMap::with_capacity(cuts.len());
        for cut in &cuts {
            coverage.insert(
                cut.member.native.clone(),
                self.forked_coverage(&cut.member, point.position).await?,
            );
        }
        let (copies, inside_turn) = self.copy_members(&cuts).await?;
        let id = copies
            .iter()
            .find(|copy| copy.source.native == chat)
            .or(copies.first())
            .map(|copy| copy.native.clone())
            .ok_or_else(|| invalid("this conversation has no finished turn to fork"))?;
        let committed = self
            .chats
            .store
            .fork(ForkRequest {
                source: chat.to_owned(),
                id: id.clone(),
                cwd,
                selection: Selection {
                    route: None,
                    ..author.unwrap_or(current)
                },
                target,
                revision,
                members: copies
                    .iter()
                    .map(|copy| ForkedMember {
                        source: copy.source.native.clone(),
                        native: copy.native.clone(),
                        harness: copy.source.harness,
                        model_provider: copy.model_provider.clone(),
                        coverage: coverage[&copy.source.native],
                    })
                    .collect(),
                fork: Fork {
                    position: point.position,
                    note,
                    inside_turn,
                },
            })
            .await;
        if let Err(error) = committed {
            self.discard_copies(&copies).await;
            return Err(store_error(error));
        }
        for copy in &copies {
            let source = if copy.native == id {
                chat
            } else {
                &copy.source.native
            };
            self.copy_visual_state(source, &copy.native).await;
        }
        let keeps_origin = copies.iter().any(|copy| copy.source.native == chat);
        if !keeps_origin
            && let Some(name) = source["thread"]["name"].as_str()
            && let Err(error) = self
                .write_thread_name(&json!({"threadId": id, "name": name}))
                .await
        {
            tracing::warn!(error = ?error.into_error(), %id, "a fork did not keep its source's name");
        }
        self.journal.runtime(
            "thread_forked",
            json!({
                "threadId": id,
                "sourceThreadId": chat,
                "throughTurnId": point.turn,
                "throughItemId": request.last_item_id,
                "members": copies.iter().map(|copy| json!({"sourceThreadId":copy.source.native,"threadId":copy.native})).collect::<Vec<_>>(),
            }),
        );
        let response = self
            .chat_history_rpc(
                &id,
                "thread/resume",
                &json!({"threadId": id, "excludeTurns": true}),
            )
            .await?;
        self.announce_fork(&response["thread"]);
        Ok(response)
    }

    async fn fork_point(
        &self,
        chat: &str,
        rows: &[TimelineTurn],
        members: &[Member],
        turn: Option<String>,
    ) -> Result<ForkPoint, RpcError> {
        if let Some(turn) = turn {
            let named = rows.iter().filter(|row| row.turn == turn).collect();
            return Ok(match single(named, chat, &turn)? {
                Some(row) => ForkPoint {
                    position: row.position,
                    member: row.member.clone(),
                    newest: rows.last() == Some(row),
                    turn,
                },
                None => ForkPoint {
                    position: 0,
                    member: chat.to_owned(),
                    newest: rows.is_empty()
                        && self.newest_unindexed_turn(chat).await?.as_ref() == Some(&turn),
                    turn,
                },
            });
        }
        let running: HashSet<String> =
            join_all(members.iter().map(|member| self.member_activity(member)))
                .await
                .into_iter()
                .filter_map(|activity| match activity {
                    Activity::Running(turn) => Some(turn),
                    _ => None,
                })
                .collect();
        if let Some(row) = rows.iter().rfind(|row| !running.contains(&row.turn)) {
            return Ok(ForkPoint {
                position: row.position,
                member: row.member.clone(),
                turn: row.turn.clone(),
                newest: true,
            });
        }
        let turn = self
            .newest_unindexed_turn(chat)
            .await?
            .ok_or_else(|| invalid("this conversation has no finished turn to fork"))?;
        Ok(ForkPoint {
            position: 0,
            member: chat.to_owned(),
            turn,
            newest: true,
        })
    }

    async fn fork_cuts(
        &self,
        chat: &str,
        rows: &[TimelineTurn],
        members: Vec<Member>,
        point: &ForkPoint,
        item: Option<&String>,
    ) -> Result<Vec<Cut>, RpcError> {
        let mut cuts = Vec::with_capacity(members.len());
        for member in members {
            if member.native == point.member {
                cuts.push(Cut {
                    member,
                    turn: point.turn.clone(),
                    item: item.cloned(),
                });
                continue;
            }
            let kept = rows
                .iter()
                .rfind(|row| row.member == member.native && row.position <= point.position)
                .map(|row| row.turn.clone());
            let turn = match kept {
                None if member.native == chat => self.newest_unindexed_turn(chat).await?,
                kept => kept,
            };
            if let Some(turn) = turn {
                cuts.push(Cut {
                    member,
                    turn,
                    item: None,
                });
            }
        }
        Ok(cuts)
    }

    async fn newest_unindexed_turn(&self, chat: &str) -> Result<Option<String>, RpcError> {
        let indexed = self.chats.store.indexed_turns(chat, chat).await?;
        let mut cursor = Value::Null;
        loop {
            let page = match self
                .cluster_history_page(
                    "thread/turns/list",
                    json!({"threadId":chat,"limit":100,"sortDirection":"desc","itemsView":"notLoaded","cursor":cursor}),
                )
                .await
            {
                Ok(page) => page,
                Err(error)
                    if crate::gateway::control::is_unmaterialized_turns_error(chat, &error) =>
                {
                    return Ok(None);
                }
                Err(error) => return Err(error.into()),
            };
            let turn = page["data"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|turn| turn["status"] != "inProgress")
                .filter_map(|turn| turn["id"].as_str())
                .find(|turn| !indexed.contains(*turn));
            if let Some(turn) = turn {
                return Ok(Some(turn.to_owned()));
            }
            cursor = page["nextCursor"].clone();
            if cursor.is_null() {
                return Ok(None);
            }
        }
    }

    async fn copy_members(self: &Arc<Self>, cuts: &[Cut]) -> Result<(Vec<Copied>, bool), RpcError> {
        let mut sources = Vec::new();
        let mut inside_turn = cuts
            .iter()
            .any(|cut| cut.item.is_some() && cut.member.harness != Harness::Claude);
        for cut in cuts
            .iter()
            .filter(|cut| cut.member.harness == Harness::Claude)
        {
            let source = self.claude_cut(cut).await?;
            inside_turn |= source.ends_inside_turn();
            sources.push((&cut.member, source));
        }
        let (mut copies, mut failure) = (Vec::with_capacity(cuts.len()), None);
        for outcome in join_all(
            cuts.iter()
                .filter(|cut| cut.member.harness != Harness::Claude)
                .map(|cut| self.copy_cut(cut)),
        )
        .await
        {
            match outcome {
                Ok(copy) => copies.push(copy),
                Err(error) => failure = Some(error),
            }
        }
        for (member, source) in sources {
            if failure.is_some() {
                break;
            }
            match self.copy_claude_thread(&member.native, source, None).await {
                Ok(native) => copies.push(Copied {
                    source: member.clone(),
                    native,
                    model_provider: member.model_provider.clone(),
                }),
                Err(error) => failure = Some(error),
            }
        }
        match failure {
            None => Ok((copies, inside_turn)),
            Some(error) => {
                self.discard_copies(&copies).await;
                Err(error)
            }
        }
    }

    async fn claude_cut(&self, cut: &Cut) -> Result<ClaudeForkSource, RpcError> {
        let turn = cut.turn.clone();
        self.claude_fork_source(
            &cut.member.native,
            match cut.item.clone() {
                Some(item) => ForkBoundary::Item { turn, item },
                None => ForkBoundary::Turn(turn),
            },
        )
        .await
    }

    async fn copy_cut(self: &Arc<Self>, cut: &Cut) -> Result<Copied, RpcError> {
        let (native, model_provider) = if cut.member.harness == Harness::Codex {
            let response = self
                .call_control_with_timeout(
                    "thread/fork",
                    json!({
                        "threadId": cut.member.native,
                        "lastTurnId": cut.turn,
                        "lastItemId": cut.item,
                        "excludeTurns": true,
                    }),
                    CODEX_FORK_TIMEOUT,
                )
                .await?;
            let native = response
                .pointer("/thread/id")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::new(RpcCode::Internal, "Codex returned no fork"))?;
            (native.to_owned(), cut.member.model_provider.clone())
        } else {
            let copy = self
                .job_antigravity()?
                .fork_through(&cut.member.native, &cut.turn, cut.item.as_deref())
                .await?;
            let model_provider = if copy.resumable { GEMINI } else { HISTORY_ONLY };
            (copy.thread_id, Some(model_provider.to_owned()))
        };
        Ok(Copied {
            source: cut.member.clone(),
            native,
            model_provider,
        })
    }

    async fn discard_copies(&self, copies: &[Copied]) {
        for copy in copies {
            let discarded = match copy.source.harness {
                Harness::Codex => self
                    .call_control("thread/delete", json!({"threadId": copy.native}))
                    .await
                    .map(drop),
                Harness::Antigravity => match self.job_antigravity() {
                    Ok(provider) => provider.discard_copy(&copy.native).await,
                    Err(error) => Err(error),
                }
                .map_err(anyhow::Error::from),
                Harness::Claude => Err(anyhow::anyhow!("a Claude transcript stays on disk")),
            };
            if let Err(error) = discarded {
                tracing::warn!(error = %format!("{error:#}"), native = %copy.native, "a failed fork left a copy behind");
            }
        }
    }

    async fn forked_coverage(&self, source: &Member, through: u64) -> anyhow::Result<u64> {
        match source.harness {
            Harness::Codex => Ok(self
                .chats
                .store
                .seen(&source.chat, &source.native, Some(through))
                .await?
                .through
                .min(source.coverage)),
            Harness::Claude => self.proven_claude_coverage(source, Some(through)).await,
            Harness::Antigravity => Ok(0),
        }
    }

    pub(super) async fn answering_selection(
        &self,
        chat: &str,
        turn: &str,
    ) -> Result<Option<Selection>, RpcError> {
        let rows = self
            .chats
            .store
            .timeline(chat, None, None, i64::MAX as usize, false)
            .await?;
        let named = rows.iter().filter(|row| row.turn == turn).collect();
        let native = single(named, chat, turn)?.map_or(chat, |row| row.member.as_str());
        let members = self.chat_members(chat).await?;
        Ok(
            match members.iter().find(|member| member.native == native) {
                Some(member) => self.turn_selection(chat, member, turn, &rows).await,
                None => None,
            },
        )
    }

    async fn turn_selection(
        &self,
        chat: &str,
        member: &Member,
        turn: &str,
        rows: &[TimelineTurn],
    ) -> Option<Selection> {
        match self.chats.store.turn_input(chat, turn).await {
            Ok(Some(input))
                if input.member.as_ref() == Some(&member.native) && input.selection.is_some() =>
            {
                return input.selection;
            }
            Ok(_) => {}
            Err(error) => {
                tracing::warn!(%error, %chat, %turn, "a turn's stored selection is unreadable");
            }
        }
        let marked = rows
            .iter()
            .filter(|row| row.member == member.native)
            .rev()
            .skip_while(|row| row.turn != turn)
            .find_map(|row| row.switch.as_ref())
            .and_then(Selection::from_marker);
        if marked
            .as_ref()
            .is_some_and(|selection| selection.effort.is_some())
        {
            return marked;
        }
        let recorded = match member.harness {
            Harness::Codex => self.codex_turn_selection(turn).await,
            Harness::Claude => self
                .claude_history
                .turn_selection(&member.native, turn)
                .await
                .map_err(|error| anyhow::anyhow!("{error:?}")),
            Harness::Antigravity => match self.job_antigravity() {
                Ok(provider) => provider.turn_selection(&member.native, turn).await,
                Err(error) => Err(error),
            }
            .map_err(anyhow::Error::from),
        };
        match recorded {
            Ok(Some((model, effort))) => Some(Selection {
                provider: member.harness,
                model,
                effort,
                route: None,
                service_tier: None,
                summary: None,
            }),
            Ok(None) => marked,
            Err(error) => {
                tracing::warn!(error = %format!("{error:#}"), %chat, %turn, "the model that wrote a turn is unknown");
                marked
            }
        }
    }

    pub(super) async fn starting_fork_note(
        &self,
        chat: &str,
        native: Option<&str>,
        rows: &[TimelineTurn],
    ) -> anyhow::Result<Option<String>> {
        let Some(fork) = self.chats.store.forked(chat).await? else {
            return Ok(None);
        };
        let mut continued = rows
            .iter()
            .filter(|row| row.position > fork.position)
            .peekable();
        let end = if fork.inside_turn && continued.peek().is_none() {
            ForkEnd::InsideTurn
        } else {
            ForkEnd::AfterTurn
        };
        Ok((!continued.any(|row| Some(row.member.as_str()) == native))
            .then(|| end.complete(fork.note)))
    }

    fn announce_fork(&self, thread: &Value) {
        let mut thread = thread.clone();
        if let Some(thread) = thread.as_object_mut() {
            thread.remove("turns");
        }
        let header = thread["rcConversation"].clone();
        let started = json!({"method":"thread/started","params":{"thread":thread}});
        match ClientFrame::encode(&started) {
            Ok(frame) => self.broadcast_claude_content(&frame, &started),
            Err(error) => tracing::warn!(%error, "failed to announce a forked conversation"),
        }
        self.publish_chat_changed(&header);
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::super::observe::ChatView;
    use super::*;
    use crate::chats::store::SaveRequest;
    use crate::chats::{Coverage, Disposition, InputMode, InputRecord, MemberState};
    use crate::gateway::claude_fork::tests::{Fixture, SOURCE_THREAD};
    use crate::test_support::FakeControl;

    const CODEX: &str = "11111111-2222-4333-8444-555555555555";
    const CODEX_COPY: &str = "22222222-2222-4333-8444-555555555555";
    const BROKEN: &str = "33333333-2222-4333-8444-555555555555";

    type Requests = Arc<Mutex<Vec<(String, Value)>>>;

    fn selection(provider: Harness, model: &str) -> Selection {
        Selection {
            provider,
            model: model.into(),
            effort: Some("high".into()),
            route: None,
            service_tier: None,
            summary: None,
        }
    }

    fn started(input: &str, turn: &str) -> InputRecord {
        InputRecord {
            chat: SOURCE_THREAD.into(),
            producer: "operator".into(),
            input_id: input.into(),
            fingerprint: input.into(),
            disposition: Disposition::Accepted,
            attempt: 1,
            revision: Some(1),
            member: Some(CODEX.into()),
            provider: Some(Harness::Codex),
            mode: Some(InputMode::Start),
            turn_id: Some(turn.into()),
            reason: None,
            coverage: Some(Coverage::Complete),
            through: None,
            retryable: false,
            access: None,
            account: None,
            selection: Some(selection(Harness::Codex, "gpt-a")),
        }
    }

    async fn switched_chat() -> (Fixture, Requests, tokio::task::JoinHandle<()>) {
        let fixture = Fixture::new().await;
        let gateway = &fixture.gateway;
        let mut control = FakeControl::attach(gateway, 64).await.requests;
        *gateway.control_init_result.lock().await = Some(json!({}));
        let requests = Requests::default();
        let responder = {
            let (gateway, requests) = (Arc::clone(gateway), Arc::clone(&requests));
            tokio::spawn(async move {
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    let method = request["method"].as_str().unwrap().to_owned();
                    let params = request["params"].clone();
                    let result = match method.as_str() {
                        "thread/fork" if params["threadId"] == BROKEN => {
                            Err(json!({"code":-32603,"message":"the rollout is unreadable"}))
                        }
                        "thread/fork" => Ok(json!({"thread":{"id":CODEX_COPY}})),
                        "thread/turns/list" => Ok(
                            json!({"data":[{"id":"t2","status":"completed","items":[]}],"nextCursor":null}),
                        ),
                        "thread/items/list" => Ok(json!({"data":[],"nextCursor":null})),
                        "thread/read" => Ok(
                            json!({"thread":{"id":params["threadId"],"cwd":"/work","modelProvider":"openai"}}),
                        ),
                        _ => Ok(json!({})),
                    };
                    requests.lock().unwrap().push((method, params));
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(result);
                    }
                }
            })
        };
        let store = &gateway.chats.store;
        store
            .save_selection(SaveRequest {
                chat: SOURCE_THREAD.into(),
                cwd: "/work".into(),
                origin: Harness::Claude,
                origin_model_provider: Some("claude:claude".into()),
                request_id: "save".into(),
                fingerprint: "save".into(),
                expected_revision: 0,
                selection: selection(Harness::Codex, "gpt-a"),
                target: Some("codex:openai".into()),
                switched: true,
            })
            .await
            .unwrap();
        add(gateway, CODEX, "codex:openai").await;
        store.update_input(&started("i2", "t2")).await.unwrap();
        store
            .observe_turn(SOURCE_THREAD, SOURCE_THREAD, "claude-turn-b")
            .await
            .unwrap();
        (fixture, requests, responder)
    }

    async fn add(gateway: &Gateway, native: &str, provider: &str) {
        gateway
            .chats
            .store
            .add_member(Member {
                native: native.into(),
                chat: SOURCE_THREAD.into(),
                harness: Harness::Codex,
                model_provider: Some(provider.into()),
                state: MemberState::Resumable,
                coverage: 0,
            })
            .await
            .unwrap();
    }

    fn sent(requests: &Requests, method: &str) -> Vec<Value> {
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|(sent, _)| sent == method)
            .map(|(_, params)| params.clone())
            .collect()
    }

    async fn history(gateway: &Gateway, chat: &str) -> Value {
        gateway
            .chat_history_rpc(
                chat,
                "thread/turns/list",
                &json!({"threadId":chat,"limit":10,"sortDirection":"asc","itemsView":"notLoaded"}),
            )
            .await
            .unwrap()["data"]
            .take()
    }

    async fn turns(gateway: &Gateway, chat: &str) -> Vec<Value> {
        history(gateway, chat)
            .await
            .as_array()
            .unwrap()
            .iter()
            .map(|turn| turn["id"].clone())
            .collect()
    }

    #[tokio::test]
    async fn an_older_reply_forks_every_harness_up_to_it_and_continues_with_its_author() {
        let (fixture, requests, responder) = switched_chat().await;
        let gateway = &fixture.gateway;
        assert_eq!(
            turns(gateway, SOURCE_THREAD).await,
            ["claude-turn-a", "t2", "claude-turn-b"]
        );
        let switched = history(gateway, SOURCE_THREAD).await;
        assert_eq!(
            switched[1]["rcSwitch"],
            selection(Harness::Codex, "gpt-a")
                .marker(1, Coverage::Complete)
                .unwrap()
        );
        assert!(switched[2].get("rcSwitch").is_none());

        let fork = gateway
            .fork_chat(SOURCE_THREAD, json!({"lastTurnId": "t2"}))
            .await
            .unwrap();
        let id = fork["thread"]["id"].as_str().unwrap();
        assert!(id.starts_with("claude_") && id != SOURCE_THREAD);
        let header = &fork["thread"]["rcConversation"];
        assert_eq!(header["switched"], true);
        assert_eq!(
            header["selection"],
            json!(selection(Harness::Codex, "gpt-a"))
        );
        let copied = sent(&requests, "thread/fork");
        assert_eq!(copied.len(), 1);
        assert_eq!(copied[0]["threadId"], CODEX);
        assert_eq!(copied[0]["lastTurnId"], "t2");
        assert_eq!(turns(gateway, id).await, ["claude-turn-a", "t2"]);
        assert_eq!(
            turns(gateway, SOURCE_THREAD).await,
            ["claude-turn-a", "t2", "claude-turn-b"]
        );

        let store = &gateway.chats.store;
        let rows = async || {
            store
                .timeline(id, None, None, usize::MAX >> 1, false)
                .await
                .unwrap()
        };
        let kept = rows().await;
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].member, CODEX_COPY);
        let note = async |native| {
            gateway
                .starting_fork_note(id, Some(native), &rows().await)
                .await
                .unwrap()
        };
        assert!(
            note(CODEX_COPY)
                .await
                .is_some_and(|note| note.contains("a fork of \"Fork source\""))
        );
        store.observe_turn(id, CODEX_COPY, "t9").await.unwrap();
        assert_eq!(note(CODEX_COPY).await, None);
        assert!(note(id).await.is_some());
        let links = gateway.conversation_links(CODEX_COPY).await.unwrap();
        assert!(links.ends_with(&format!("&thread={id}")), "{links}");
        responder.abort();
    }

    #[tokio::test]
    async fn the_latest_reply_keeps_the_chosen_model_and_the_first_claude_turn_keeps_its_own() {
        let (fixture, requests, responder) = switched_chat().await;
        let gateway = &fixture.gateway;
        let latest = gateway.fork_chat(SOURCE_THREAD, json!({})).await.unwrap();
        assert_eq!(
            latest["thread"]["rcConversation"]["selection"]["model"],
            "gpt-a"
        );
        assert_eq!(
            turns(gateway, latest["thread"]["id"].as_str().unwrap()).await,
            ["claude-turn-a", "t2", "claude-turn-b"]
        );

        let forks = sent(&requests, "thread/fork").len();
        let before_the_switch = gateway
            .fork_chat(SOURCE_THREAD, json!({"lastTurnId": "claude-turn-a"}))
            .await
            .unwrap();
        let selected = &before_the_switch["thread"]["rcConversation"]["selection"];
        assert_eq!(selected["provider"], "claude");
        assert_eq!(selected["model"], "opus");
        assert_eq!(sent(&requests, "thread/fork").len(), forks);
        assert_eq!(
            turns(gateway, before_the_switch["thread"]["id"].as_str().unwrap()).await,
            ["claude-turn-a"]
        );
        responder.abort();
    }

    #[tokio::test]
    async fn a_message_inside_the_latest_reply_continues_with_its_author() {
        let (fixture, _, responder) = switched_chat().await;
        let gateway = &fixture.gateway;
        let items = gateway
            .chat_history_rpc(
                SOURCE_THREAD,
                "thread/items/list",
                &json!({"threadId":SOURCE_THREAD,"turnId":"claude-turn-b","limit":10,"sortDirection":"asc"}),
            )
            .await
            .unwrap();
        let message = items["data"]
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["item"]["type"] == "agentMessage")
            .unwrap();
        let inside = gateway
            .fork_chat(
                SOURCE_THREAD,
                json!({"lastTurnId": "claude-turn-b", "lastItemId": message["item"]["id"]}),
            )
            .await
            .unwrap();
        assert_eq!(
            inside["thread"]["rcConversation"]["selection"]["model"],
            "opus"
        );
        responder.abort();
    }

    #[tokio::test]
    async fn a_claude_turn_names_its_model_before_its_history_was_read() {
        let fixture = Fixture::new().await;
        let selection = fixture
            .gateway
            .claude_history
            .turn_selection(SOURCE_THREAD, "claude-turn-a")
            .await
            .unwrap();
        assert_eq!(selection.map(|(model, _)| model), Some("opus".into()));
    }

    #[tokio::test]
    async fn a_copy_that_fails_removes_the_copies_already_made() {
        let (fixture, requests, responder) = switched_chat().await;
        let gateway = &fixture.gateway;
        add(gateway, BROKEN, "codex:other").await;
        gateway
            .chats
            .store
            .observe_turn(SOURCE_THREAD, BROKEN, "t4")
            .await
            .unwrap();
        let error = gateway
            .fork_chat(SOURCE_THREAD, json!({}))
            .await
            .unwrap_err();
        assert!(format!("{error:?}").contains("the rollout is unreadable"));
        assert_eq!(
            sent(&requests, "thread/delete"),
            [json!({"threadId": CODEX_COPY})]
        );
        assert!(gateway.switched_chat(CODEX_COPY).is_none());
        responder.abort();
    }

    #[tokio::test]
    async fn a_native_copy_is_never_announced_as_its_own_conversation() {
        let (fixture, _, responder) = switched_chat().await;
        let started = |source: &str| json!({"method":"thread/started","params":{"thread":{"id":CODEX_COPY,"forkedFromId":source}}});
        assert!(matches!(
            fixture.gateway.chat_view(&started(CODEX)).await,
            ChatView::Drop
        ));
        assert!(matches!(
            fixture.gateway.chat_view(&started("plain")).await,
            ChatView::Native
        ));
        responder.abort();
    }
}
