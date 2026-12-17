use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{invalid, single};
use crate::chats::TimelineTurn;
use crate::gateway::Gateway;
use crate::rpc::{RpcError, RpcResult};

const MAX_PAGE: usize = 100;
const DEFAULT_PAGE: usize = 25;
const TURN_ITEM_PAGE: u32 = 200;
const TURN_ITEM_PAGES: usize = 16;
const READ_TURNS: usize = 64;

#[derive(Clone, Copy, PartialEq)]
enum Direction {
    Asc,
    Desc,
}

impl Direction {
    fn parse(params: &Value) -> Result<Self, RpcError> {
        match params.get("sortDirection").and_then(Value::as_str) {
            None | Some("desc") => Ok(Self::Desc),
            Some("asc") => Ok(Self::Asc),
            Some(_) => Err(invalid("sortDirection must be asc or desc")),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Asc => "asc",
            Self::Desc => "desc",
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "phase", rename_all = "camelCase", deny_unknown_fields)]
enum Cursor {
    Timeline {
        bound: Option<u64>,
        #[serde(default)]
        open: Option<(u64, String)>,
    },
    Origin {
        inner: Option<String>,
    },
}

impl Cursor {
    fn start(direction: Direction) -> Self {
        match direction {
            Direction::Desc => Self::Timeline {
                bound: None,
                open: None,
            },
            Direction::Asc => Self::Origin { inner: None },
        }
    }

    fn parse(params: &Value, direction: Direction) -> Result<Self, RpcError> {
        match params.get("cursor").and_then(Value::as_str) {
            None => Ok(Self::start(direction)),
            Some(cursor) => serde_json::from_str(cursor)
                .map_err(|_| invalid("invalid conversation pagination cursor")),
        }
    }

    fn encode(&self) -> Value {
        json!(serde_json::to_string(self).unwrap_or_default())
    }
}

fn limit(params: &Value) -> usize {
    params
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(DEFAULT_PAGE, |limit| (limit as usize).clamp(1, MAX_PAGE))
}

fn summary_items(items: Vec<Value>) -> Vec<Value> {
    let first_user = items
        .iter()
        .find(|item| item["type"] == "userMessage")
        .cloned();
    let last_agent = items
        .iter()
        .rev()
        .find(|item| item["type"] == "agentMessage")
        .cloned();
    first_user.into_iter().chain(last_agent).collect()
}

fn without_ordinals(entries: &mut Value) {
    for entry in entries.as_array_mut().into_iter().flatten() {
        if let Some(entry) = entry.as_object_mut() {
            entry.remove("startedAtOrdinal");
        }
    }
}

fn rewrite_thread(value: &mut Value, chat: &str) {
    match value {
        Value::Object(object) => {
            if object.get("threadId").is_some_and(Value::is_string) {
                object.insert("threadId".into(), json!(chat));
            }
            for (key, child) in object.iter_mut() {
                if key != "item" {
                    rewrite_thread(child, chat);
                }
            }
        }
        Value::Array(values) => values
            .iter_mut()
            .for_each(|value| rewrite_thread(value, chat)),
        _ => {}
    }
}

impl Gateway {
    pub(super) async fn chat_history_rpc(
        &self,
        chat: &str,
        method: &str,
        params: &Value,
    ) -> RpcResult {
        match method {
            "thread/read" => {
                let include = params["includeTurns"] == true;
                self.read_switched_chat(chat, include).await
            }
            "thread/resume" => {
                self.observe_chat_members(chat).await;
                let include = params["excludeTurns"] != true;
                let mut response = self.read_switched_chat(chat, include).await?;
                let header = response["thread"]["rcConversation"].clone();
                response["model"] = header["selection"]["model"].clone();
                response["reasoningEffort"] = header["selection"]["effort"].clone();
                response["cwd"] = header["cwd"].clone();
                response["modelProvider"] = response["thread"]["modelProvider"].clone();
                Ok(response)
            }
            "thread/turns/list" => self.chat_turns_page(chat, params).await,
            "thread/items/list" => self.chat_items_page(chat, params).await,
            _ => Err(RpcError::upgrade_required(chat, method)),
        }
    }

    async fn read_switched_chat(&self, chat: &str, include_turns: bool) -> RpcResult {
        let mut response = self
            .review_header(chat)
            .await
            .map_err(|_| RpcError::conversation_unresolved(chat))?;
        let header = self.chat_header(chat).await?;
        let thread = &mut response["thread"];
        thread["id"] = json!(chat);
        if header.get("active").is_some() {
            thread["status"] = json!({"type":"active","activeFlags":[]});
        } else if thread.pointer("/status/type").and_then(Value::as_str) == Some("active") {
            thread["status"] = json!({"type":"idle"});
        }
        if let Some(model) = header["selection"]["model"].as_str() {
            thread["model"] = json!(model);
        }
        if let Ok(Some(stored)) = self.chats.store.chat(chat).await
            && let Some((_, provider)) = stored
                .target
                .as_deref()
                .and_then(|target| target.split_once(':'))
        {
            thread["modelProvider"] = json!(provider);
        }
        thread["rcConversation"] = header;
        if include_turns {
            let page = self
                .chat_turns_page(
                    chat,
                    &json!({"sortDirection":"desc","limit":READ_TURNS,"itemsView":"full"}),
                )
                .await?;
            let mut turns = page["data"].as_array().cloned().unwrap_or_default();
            turns.reverse();
            response["thread"]["turns"] = Value::Array(turns);
        } else if let Some(thread) = response["thread"].as_object_mut() {
            thread.remove("turns");
        }
        Ok(response)
    }

    async fn timeline_turn(&self, chat: &str, row: &TimelineTurn, view: &str) -> Value {
        let items = if view == "notLoaded" {
            Vec::new()
        } else {
            let mut items = Vec::new();
            let mut cursor = None;
            for _ in 0..TURN_ITEM_PAGES {
                let Ok(page) = self
                    .chat_items(
                        &row.member,
                        Some(&row.turn),
                        "asc",
                        cursor.clone(),
                        TURN_ITEM_PAGE,
                    )
                    .await
                else {
                    break;
                };
                items.extend(
                    page["data"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .map(|entry| entry["item"].clone()),
                );
                cursor = page["nextCursor"].as_str().map(str::to_owned);
                if cursor.is_none() {
                    break;
                }
            }
            if view == "summary" {
                summary_items(items)
            } else {
                items
            }
        };
        let duration = row
            .started_at
            .zip(row.completed_at)
            .map(|(started, completed)| (completed - started).max(0) * 1000);
        let mut turn = json!({
            "id": row.turn,
            "items": items,
            "itemsView": view,
            "status": row.status,
            "error": null,
            "startedAt": row.started_at,
            "completedAt": row.completed_at,
            "durationMs": duration,
        });
        if let Some(marker) = &row.switch {
            turn["rcSwitch"] = marker.clone();
        }
        rewrite_thread(&mut turn, chat);
        turn
    }

    async fn chat_turns_page(&self, chat: &str, params: &Value) -> RpcResult {
        let direction = Direction::parse(params)?;
        let limit = limit(params);
        let view = params
            .get("itemsView")
            .and_then(Value::as_str)
            .unwrap_or("summary")
            .to_owned();
        let indexed = self
            .chats
            .store
            .indexed_turns(chat, chat)
            .await
            .map_err(RpcError::from)?;
        let mut cursor = Some(Cursor::parse(params, direction)?);
        let mut data = Vec::new();
        while data.len() < limit {
            let Some(current) = cursor.take() else {
                break;
            };
            let left = limit - data.len();
            match current {
                Cursor::Timeline { bound, .. } => {
                    let (before, after) = match direction {
                        Direction::Desc => (bound, None),
                        Direction::Asc => (None, bound),
                    };
                    let rows = self
                        .chats
                        .store
                        .timeline(chat, before, after, left, direction == Direction::Desc)
                        .await
                        .map_err(RpcError::from)?;
                    let exhausted = rows.len() < left;
                    let last = rows.last().map(|row| row.position);
                    for row in &rows {
                        data.push(self.timeline_turn(chat, row, &view).await);
                    }
                    cursor = match (exhausted, direction) {
                        (true, Direction::Desc) => Some(Cursor::Origin { inner: None }),
                        (true, Direction::Asc) => None,
                        (false, _) => Some(Cursor::Timeline {
                            bound: last,
                            open: None,
                        }),
                    };
                }
                Cursor::Origin { inner } => {
                    let page = self
                        .cluster_history_page(
                            "thread/turns/list",
                            json!({"threadId":chat,"cursor":inner,"limit":left,"sortDirection":direction.as_str(),"itemsView":view}),
                        )
                        .await
                        .map_err(RpcError::from)?;
                    data.extend(
                        page["data"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|turn| {
                                turn["id"].as_str().is_none_or(|id| !indexed.contains(id))
                            })
                            .cloned(),
                    );
                    cursor = match (page["nextCursor"].as_str(), direction) {
                        (Some(next), _) => Some(Cursor::Origin {
                            inner: Some(next.to_owned()),
                        }),
                        (None, Direction::Asc) => Some(Cursor::Timeline {
                            bound: None,
                            open: None,
                        }),
                        (None, Direction::Desc) => None,
                    };
                }
            }
        }
        Ok(json!({"data": data, "nextCursor": cursor.map(|cursor| cursor.encode())}))
    }

    async fn chat_items_page(&self, chat: &str, params: &Value) -> RpcResult {
        let direction = Direction::parse(params)?;
        let limit = limit(params);
        if let Some(turn) = params.get("turnId").and_then(Value::as_str) {
            let member = single(
                self.chats
                    .store
                    .turn(chat, turn)
                    .await
                    .map_err(RpcError::from)?,
                chat,
                turn,
            )?
            .map_or_else(|| chat.to_owned(), |row| row.member);
            let mut page = self
                .chat_items(
                    &member,
                    Some(turn),
                    direction.as_str(),
                    params
                        .get("cursor")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                    limit as u32,
                )
                .await
                .map_err(RpcError::from)?;
            rewrite_thread(&mut page["data"], chat);
            without_ordinals(&mut page["data"]);
            return Ok(page);
        }
        let indexed = self
            .chats
            .store
            .indexed_turns(chat, chat)
            .await
            .map_err(RpcError::from)?;
        let mut cursor = Some(Cursor::parse(params, direction)?);
        let mut data = Vec::new();
        while data.len() < limit {
            let Some(current) = cursor.take() else {
                break;
            };
            let left = limit - data.len();
            match current {
                Cursor::Timeline { bound, open } => {
                    let (row, inner) = match open {
                        Some((position, inner)) => {
                            let (before, after) = match direction {
                                Direction::Desc => (Some(position + 1), None),
                                Direction::Asc => (None, Some(position.saturating_sub(1))),
                            };
                            let rows = self
                                .chats
                                .store
                                .timeline(chat, before, after, 1, direction == Direction::Desc)
                                .await
                                .map_err(RpcError::from)?;
                            (rows.into_iter().next(), Some(inner))
                        }
                        None => {
                            let (before, after) = match direction {
                                Direction::Desc => (bound, None),
                                Direction::Asc => (None, bound),
                            };
                            let rows = self
                                .chats
                                .store
                                .timeline(chat, before, after, 1, direction == Direction::Desc)
                                .await
                                .map_err(RpcError::from)?;
                            (rows.into_iter().next(), None)
                        }
                    };
                    let Some(row) = row else {
                        cursor = match direction {
                            Direction::Desc => Some(Cursor::Origin { inner: None }),
                            Direction::Asc => None,
                        };
                        continue;
                    };
                    let mut page = self
                        .chat_items(
                            &row.member,
                            Some(&row.turn),
                            direction.as_str(),
                            inner,
                            left as u32,
                        )
                        .await
                        .map_err(RpcError::from)?;
                    rewrite_thread(&mut page["data"], chat);
                    data.extend(page["data"].as_array().cloned().unwrap_or_default());
                    cursor = Some(match page["nextCursor"].as_str() {
                        Some(next) => Cursor::Timeline {
                            bound,
                            open: Some((row.position, next.to_owned())),
                        },
                        None => Cursor::Timeline {
                            bound: Some(row.position),
                            open: None,
                        },
                    });
                }
                Cursor::Origin { inner } => {
                    let mut page = self
                        .chat_items(chat, None, direction.as_str(), inner, left as u32)
                        .await
                        .map_err(RpcError::from)?;
                    let entries = page["data"].take();
                    data.extend(
                        entries
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|entry| {
                                entry["turnId"]
                                    .as_str()
                                    .is_none_or(|turn| !indexed.contains(turn))
                            })
                            .cloned(),
                    );
                    cursor = match (page["nextCursor"].as_str(), direction) {
                        (Some(next), _) => Some(Cursor::Origin {
                            inner: Some(next.to_owned()),
                        }),
                        (None, Direction::Asc) => Some(Cursor::Timeline {
                            bound: None,
                            open: None,
                        }),
                        (None, Direction::Desc) => None,
                    };
                }
            }
        }
        let mut data = Value::Array(data);
        without_ordinals(&mut data);
        Ok(json!({"data": data, "nextCursor": cursor.map(|cursor| cursor.encode())}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursors_round_trip_as_opaque_strings_and_reject_foreign_shapes() {
        let cursor = Cursor::Timeline {
            bound: Some(4),
            open: Some((5, "member-cursor".into())),
        };
        let encoded = cursor.encode();
        let decoded = Cursor::parse(&json!({"cursor": encoded}), Direction::Desc).unwrap();
        assert!(
            matches!(decoded, Cursor::Timeline { bound: Some(4), open: Some((5, ref inner)) } if inner == "member-cursor")
        );
        assert!(Cursor::parse(&json!({"cursor":"12"}), Direction::Desc).is_err());
        assert!(matches!(
            Cursor::parse(&json!({}), Direction::Asc).unwrap(),
            Cursor::Origin { inner: None }
        ));
    }

    #[test]
    fn rewrites_member_thread_ids_without_touching_item_bodies() {
        let mut page = json!([{"threadId":"member","turnId":"t","item":{"threadId":"quoted"}}]);
        rewrite_thread(&mut page, "chat");
        assert_eq!(page[0]["threadId"], "chat");
        assert_eq!(page[0]["item"]["threadId"], "quoted");
    }

    #[test]
    fn public_entries_drop_member_ordinals() {
        let mut page = json!([{"turnId":"t","startedAtOrdinal":0,"item":{"id":"a"}}]);
        without_ordinals(&mut page);
        assert_eq!(page, json!([{"turnId":"t","item":{"id":"a"}}]));
    }

    #[test]
    fn summaries_keep_the_request_and_the_final_answer() {
        let items = vec![
            json!({"type":"userMessage","id":"u"}),
            json!({"type":"agentMessage","id":"a1"}),
            json!({"type":"commandExecution","id":"c"}),
            json!({"type":"agentMessage","id":"a2"}),
        ];
        let summary = summary_items(items);
        assert_eq!(summary.len(), 2);
        assert_eq!(summary[0]["id"], "u");
        assert_eq!(summary[1]["id"], "a2");
    }
}
