use std::collections::HashMap;
use std::path::Path;

use anyhow::Result;
use futures_util::future::join_all;
use serde_json::{Value, json};

use super::submit::Target;
use crate::chats::handoff::{
    Author, CARRIED_BYTES, Carried, Entry, Meter, Part, Place, SESSION_CONTEXT_BYTES, Takeover,
    opening, part, select,
};
use crate::chats::{Chat, Coverage, Harness, Member, TimelineTurn};
use crate::gateway::Gateway;
use crate::gateway::fork_note::developer_message;
use crate::storage::tool_media::MediaBatch;

const PAGE: u32 = 100;
const RUNNING_AGENTS: u32 = 50;

pub(super) enum Delivery {
    Items(Vec<Value>),
    Note(String),
    SessionContext { history: String, note: String },
}

pub(super) struct Handoff {
    pub coverage: Coverage,
    pub delivery: Delivery,
}

struct Range<'a> {
    chat: &'a str,
    positions: HashMap<(&'a str, &'a str), u64>,
    authors: HashMap<(&'a str, &'a str), Author>,
    origin: Author,
    covered: u64,
    origin_history: bool,
    own: Option<&'a str>,
    budget: usize,
}

impl Range<'_> {
    fn author(&self, member: &str, turn: &str) -> Author {
        self.authors
            .get(&(member, turn))
            .unwrap_or(&self.origin)
            .clone()
    }
}

struct Read {
    turn: String,
    position: u64,
    entry: Entry,
}

struct MemberHistory {
    newest_first: Vec<Read>,
    readable: bool,
}

impl Gateway {
    pub(super) async fn gather_handoff(
        &self,
        chat: &Chat,
        target: &Target,
    ) -> Result<(u64, Option<Handoff>)> {
        let members = self.chat_members(&chat.id).await?;
        if target.harness != Harness::Claude
            && let Some(agent) = self.claude_agent()
            && members
                .iter()
                .any(|member| member.harness == Harness::Claude)
        {
            agent.wait_for_notification_ingress().await?;
        }
        let native = target.member.as_ref().map(|member| member.native.as_str());
        let covered = match &target.member {
            Some(member) if member.harness == Harness::Claude => {
                self.proven_claude_coverage(member, None).await?
            }
            Some(member) => member.coverage,
            None => 0,
        };
        let rows = self
            .chats
            .store
            .timeline(&chat.id, None, None, i64::MAX as usize, false)
            .await?;
        let through = rows.last().map_or(0, |row| row.position);
        let fork = self.starting_fork_note(&chat.id, native, &rows).await?;
        let is_origin = native == Some(chat.id.as_str());
        let origin_missed = covered == 0 && !is_origin;
        let missed =
            |row: &&TimelineTurn| row.position > covered && Some(row.member.as_str()) != native;
        let nothing_missed = |fork: Option<String>| {
            fork.map(|note| Handoff {
                coverage: Coverage::Native,
                delivery: match target.harness {
                    Harness::Codex => Delivery::Items(vec![developer_message(&note)]),
                    Harness::Claude | Harness::Antigravity => Delivery::Note(note),
                },
            })
        };
        if !origin_missed && !rows.iter().any(|row| missed(&row)) {
            return Ok((through, nothing_missed(fork)));
        }
        let whole = target.harness == Harness::Antigravity;
        let mut wanted: Vec<&str> = Vec::new();
        if whole || origin_missed {
            wanted.push(&chat.id);
        }
        for row in rows.iter().filter(|row| whole || missed(row)) {
            if !wanted.contains(&row.member.as_str()) {
                wanted.push(&row.member);
            }
        }
        let model = target
            .selection
            .as_ref()
            .map(|selection| selection.native_model().to_owned());
        let window = match &model {
            Some(model) => self.model_context_window(target.harness, model).await,
            None => None,
        };
        let limit = if whole {
            SESSION_CONTEXT_BYTES
        } else {
            CARRIED_BYTES
        };
        let origin = self.origin_author(&chat.id, &rows).await;
        let range = Range {
            chat: &chat.id,
            positions: rows
                .iter()
                .map(|row| ((row.member.as_str(), row.turn.as_str()), row.position))
                .collect(),
            authors: authors(&rows, &chat.id, &origin),
            origin,
            covered: if whole { 0 } else { covered },
            origin_history: whole || origin_missed,
            own: native.filter(|_| whole),
            budget: window.map_or(limit, |window| limit.min(window)),
        };
        let histories = join_all(
            wanted
                .iter()
                .map(|member| self.member_history(member, &range)),
        )
        .await;
        let unreadable = histories.iter().any(|history| !history.readable);
        let mut reads: Vec<Read> = histories
            .into_iter()
            .flat_map(|history| history.newest_first)
            .collect();
        reads.sort_by_key(|read| std::cmp::Reverse(read.position));
        if reads.is_empty() && !unreadable {
            return Ok((through, nothing_missed(fork)));
        }
        let budget = range.budget;
        let (carried, branch) = tokio::task::spawn_blocking(move || {
            let paths = crate::config::HostPaths::from_env();
            let entries = reads.into_iter().map(|read| read.entry).collect();
            let carried = select(entries, budget, &|digest| {
                crate::storage::visual_text::read(paths.as_ref().ok()?, digest)
            });
            let branch = carried
                .last_cwd()
                .and_then(|cwd| git_branch(Path::new(cwd)));
            (carried, branch)
        })
        .await?;
        let model = Author {
            model,
            harness: target.harness,
        };
        let mut earlier: Vec<Author> = Vec::new();
        for row in rows
            .iter()
            .filter(|row| Some(row.member.as_str()) == native)
        {
            let author = range.author(&row.member, &row.turn);
            if author.model.is_some() && author != model && !earlier.contains(&author) {
                earlier.push(author);
            }
        }
        let takeover = Takeover {
            chat: &chat.id,
            model,
            earlier,
            returning: is_origin
                || covered > 0
                || (whole && rows.iter().any(|row| Some(row.member.as_str()) == native)),
            now: crate::time::unix_millis(),
            cwd: &chat.cwd,
            unreadable,
            running: self.running_agents(&members).await,
        };
        Ok((
            through,
            Some(Handoff {
                coverage: carried.coverage(unreadable),
                delivery: deliver(&carried, &takeover, branch.as_deref(), fork),
            }),
        ))
    }

    pub(in crate::gateway) async fn carried_history(
        &self,
        chat: &str,
        native: &str,
    ) -> Option<String> {
        self.chats
            .store
            .carried_text(native)
            .await
            .unwrap_or_else(|error| {
                tracing::warn!(%error, %native, "a switched chat's carried history could not be loaded");
                Some(format!(
                    "# The conversation before you\n\nThis chat's earlier conversation could not be loaded just now. Read it with `agent items {chat}` before you continue."
                ))
            })
    }

    async fn origin_author(&self, chat: &str, rows: &[TimelineTurn]) -> Author {
        let harness = Harness::for_thread(chat);
        let model = if rows.iter().any(|row| row.member == chat) {
            None
        } else {
            self.native_selection(harness, chat)
                .await
                .map(|selection| selection.native_model().to_owned())
        };
        Author { model, harness }
    }

    pub(super) async fn proven_claude_coverage(
        &self,
        member: &Member,
        through: Option<u64>,
    ) -> Result<u64> {
        let seen = self
            .chats
            .store
            .seen(&member.chat, &member.native, through)
            .await?;
        let coverage = through.map_or(member.coverage, |_| seen.through.min(member.coverage));
        let carried = seen.carrying;
        if carried.is_empty() {
            return Ok(coverage);
        }
        let ids = carried.iter().map(|turn| turn.client_id.clone()).collect();
        let recorded = match self
            .claude_history
            .recorded_inputs(&member.native, ids)
            .await
        {
            Ok(recorded) => recorded,
            Err(error) => {
                tracing::warn!(%error, native = %member.native, "a Claude transcript could not prove what was carried into it");
                return Ok(coverage);
            }
        };
        Ok(carried
            .iter()
            .take_while(|turn| !recorded.contains(&turn.client_id))
            .last()
            .map_or(coverage, |turn| turn.previous_position))
    }

    async fn member_history(&self, native: &str, range: &Range<'_>) -> MemberHistory {
        let own = range.own == Some(native);
        let (mut history, stopped, summary) = tokio::join!(
            self.member_entries(native, range),
            self.stopped_turns(native),
            async {
                if own || Harness::for_thread(native) != Harness::Claude {
                    return None;
                }
                self.claude_history
                    .compaction_summary(native)
                    .await
                    .inspect_err(|error| {
                        tracing::warn!(?error, %native, "a Claude compaction summary could not be read");
                    })
                    .ok()
                    .flatten()
            }
        );
        let reads = &mut history.newest_first;
        if let Some((at, text)) = summary
            && let Some(index) = reads
                .iter()
                .position(|read| read.entry.at.is_some_and(|entry| entry <= at))
        {
            let read = &reads[index];
            let summary = Read {
                turn: read.turn.clone(),
                position: read.position,
                entry: Entry {
                    at: Some(at),
                    author: read.entry.author.clone(),
                    id: String::new(),
                    part: Part::Summary(text),
                },
            };
            reads.insert(index, summary);
        }
        for turn in stopped.iter().filter(|_| !own) {
            if let Some(index) = reads.iter().position(|read| read.turn == *turn) {
                let read = &reads[index];
                let stopped = Read {
                    turn: turn.clone(),
                    position: read.position,
                    entry: Entry {
                        at: read.entry.at,
                        author: read.entry.author.clone(),
                        id: String::new(),
                        part: Part::Stopped,
                    },
                };
                reads.insert(index, stopped);
            }
        }
        history
    }

    async fn stopped_turns(&self, native: &str) -> Vec<String> {
        let page = self
            .cluster_history_page(
                "thread/turns/list",
                json!({"threadId":native,"limit":PAGE,"sortDirection":"desc","itemsView":"notLoaded","cursor":null}),
            )
            .await
            .unwrap_or_default();
        page["data"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|turn| turn["status"] == "interrupted")
            .filter_map(|turn| turn["id"].as_str().map(str::to_owned))
            .collect()
    }

    async fn member_entries(&self, native: &str, range: &Range<'_>) -> MemberHistory {
        let mut meter = Meter::new(range.budget);
        let mut history = MemberHistory {
            newest_first: Vec::new(),
            readable: true,
        };
        let mut cursor = None;
        loop {
            let mut page = match self.chat_items(native, None, "desc", cursor, PAGE).await {
                Ok(page) if page["data"].is_array() => page,
                outcome => {
                    tracing::warn!(error = ?outcome.err(), %native, "a switched chat's history could not be read");
                    history.readable = false;
                    return history;
                }
            };
            self.keep_images(&mut page).await;
            for item in page["data"].as_array().into_iter().flatten() {
                let turn = item["turnId"].as_str().unwrap_or_default();
                let position = match range.positions.get(&(native, turn)) {
                    Some(position) if *position <= range.covered => return history,
                    Some(position) => *position,
                    None if native != range.chat => continue,
                    None if !range.origin_history => return history,
                    None => 0,
                };
                let Some(mut part) = part(&item["item"]) else {
                    continue;
                };
                if range.own == Some(native) {
                    let Part::User { text, .. } = &part else {
                        continue;
                    };
                    part = Part::Own {
                        opening: opening(text),
                    };
                }
                let mut entry = Entry {
                    at: item["startedAtMs"]
                        .as_i64()
                        .or_else(|| item["completedAtMs"].as_i64()),
                    author: range.author(native, turn),
                    id: item["item"]["id"].as_str().unwrap_or_default().to_owned(),
                    part,
                };
                let full = !meter.admit(&mut entry);
                history.newest_first.push(Read {
                    turn: turn.to_owned(),
                    position,
                    entry,
                });
                if full {
                    return history;
                }
            }
            cursor = page["nextCursor"].as_str().map(str::to_owned);
            if cursor.is_none() {
                return history;
            }
        }
    }

    async fn keep_images(&self, page: &mut Value) {
        let Some(store) = &self.tool_media else {
            return;
        };
        if let Err(error) = crate::wire::tool_media::compact_tool_media(page, Some(store)).await {
            tracing::warn!(?error, "tool images were not kept for a switched chat");
        }
        let mut batch = MediaBatch::default();
        for image in page["data"]
            .as_array_mut()
            .into_iter()
            .flatten()
            .filter(|entry| entry["item"]["type"] == "userMessage")
            .filter_map(|entry| entry["item"]["content"].as_array_mut())
            .flatten()
            .filter(|part| part["type"] == "image")
        {
            let path = image["url"]
                .as_str()
                .and_then(|url| url.strip_prefix("data:"))
                .and_then(|url| url.split_once(";base64,"))
                .and_then(|(mime, data)| store.stage(&mut batch, mime, data));
            image["path"] = json!(path);
        }
        if let Err(error) = store.admit(batch).await {
            tracing::warn!(%error, "attached images were not kept for a switched chat");
        }
    }

    async fn running_agents(&self, members: &[Member]) -> Vec<(String, String)> {
        let mut running = Vec::new();
        for member in members {
            let Ok(parent) = self.agent_conversation(&member.native) else {
                continue;
            };
            match self.jobs.children(&parent, RUNNING_AGENTS, None).await {
                Ok(page) => running.extend(
                    page.jobs
                        .into_iter()
                        .filter(|job| job.state.is_running())
                        .map(|job| {
                            (
                                job.job_id.as_str().to_owned(),
                                job.title.unwrap_or_else(|| "untitled agent".to_owned()),
                            )
                        }),
                ),
                Err(error) => {
                    tracing::warn!(%error, native = %member.native, "running agents were not read for a switched chat");
                }
            }
        }
        running
    }

    async fn model_context_window(&self, harness: Harness, model: &str) -> Option<usize> {
        if let Some(providers) = &self.external_providers
            && providers.owner(model).is_some()
        {
            return providers.context_window(model).await;
        }
        match (harness, self.claude_agent()) {
            (Harness::Claude, Some(agent)) => agent.model_context_window(model).await,
            _ => None,
        }
    }
}

fn deliver(
    carried: &Carried,
    takeover: &Takeover<'_>,
    branch: Option<&str>,
    fork: Option<String>,
) -> Delivery {
    let harness = takeover.model.harness;
    let note = if carried.is_empty() {
        takeover.without_history()
    } else {
        let place = match harness {
            Harness::Codex => Place::Above,
            Harness::Claude => Place::Below,
            Harness::Antigravity => Place::SessionContext,
        };
        carried.note(takeover, place, branch)
    };
    let note = match fork {
        Some(fork) => format!("{fork}\n\n{note}"),
        None => note,
    };
    match harness {
        Harness::Codex => {
            Delivery::Items(carried.codex_items(&crate::ids::random_identifier(9), &note))
        }
        _ if carried.is_empty() => Delivery::Note(note),
        Harness::Claude => Delivery::Note(format!("{note}\n\n{}", carried.quoted())),
        Harness::Antigravity => Delivery::SessionContext {
            history: carried.session_context(takeover.chat),
            note,
        },
    }
}

fn authors<'a>(
    rows: &'a [TimelineTurn],
    chat: &'a str,
    origin: &Author,
) -> HashMap<(&'a str, &'a str), Author> {
    let mut models = HashMap::from([(chat, origin.model.clone())]);
    rows.iter()
        .map(|row| {
            let harness = Harness::for_thread(&row.member);
            let model = models.entry(&row.member).or_default();
            if let Some(switch) = &row.switch {
                *model = switch["model"]
                    .as_str()
                    .map(|model| harness.native_model(model).to_owned());
            }
            let author = Author {
                model: model.clone(),
                harness,
            };
            ((row.member.as_str(), row.turn.as_str()), author)
        })
        .collect()
}

fn git_branch(directory: &Path) -> Option<String> {
    let git = directory
        .ancestors()
        .map(|directory| directory.join(".git"))
        .find(|git| git.exists())?;
    let git = if git.is_file() {
        let link = std::fs::read_to_string(&git).ok()?;
        git.parent()?.join(link.strip_prefix("gitdir:")?.trim())
    } else {
        git
    };
    let head = std::fs::read_to_string(git.join("HEAD")).ok()?;
    Some(head.trim().strip_prefix("ref: refs/heads/")?.to_owned())
}
