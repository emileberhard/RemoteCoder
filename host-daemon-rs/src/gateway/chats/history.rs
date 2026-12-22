use std::collections::{BTreeMap, HashMap, HashSet};

use futures_util::{FutureExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{invalid, single};
use crate::chats::TimelineTurn;
use crate::gateway::Gateway;
use crate::rpc::{RpcError, RpcResult};

const MAX_PAGE: usize = 100;
const DEFAULT_PAGE: usize = 25;
const READ_TURNS: usize = 64;
const SCAN_PAGES: usize = 8;
const MEMBER_READS: usize = 8;

#[derive(Clone, Copy, Debug, PartialEq)]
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

    fn descending(self) -> bool {
        self == Self::Desc
    }

    fn beyond(self, bound: Option<u64>) -> (Option<u64>, Option<u64>) {
        match self {
            Self::Desc => (bound, None),
            Self::Asc => (None, bound),
        }
    }

    fn through(self, position: u64) -> (Option<u64>, Option<u64>) {
        match self {
            Self::Desc => (Some(position.saturating_add(1)), None),
            Self::Asc => (None, position.checked_sub(1)),
        }
    }

    fn after_timeline(self) -> Option<Cursor> {
        match self {
            Self::Desc => Some(Cursor::Origin {
                inner: None,
                skip: 0,
                boundary: Boundary::Unknown,
            }),
            Self::Asc => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
enum Scan {
    At { cursor: Option<String>, skip: usize },
    End,
}

const START: Scan = Scan::At {
    cursor: None,
    skip: 0,
};

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Boundary {
    #[default]
    Unknown,
    Ahead,
    Found(Scan),
}

fn is_zero(value: &usize) -> bool {
    *value == 0
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "phase", rename_all = "camelCase", deny_unknown_fields)]
enum Cursor {
    Timeline {
        bound: Option<u64>,
        #[serde(default)]
        open: Option<(u64, String)>,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        scans: BTreeMap<String, Scan>,
    },
    Origin {
        inner: Option<String>,
        #[serde(default, skip_serializing_if = "is_zero")]
        skip: usize,
        #[serde(default)]
        boundary: Boundary,
    },
}

impl Cursor {
    fn start(direction: Direction) -> Self {
        match direction {
            Direction::Desc => Self::Timeline {
                bound: None,
                open: None,
                scans: BTreeMap::new(),
            },
            Direction::Asc => Self::Origin {
                inner: None,
                skip: 0,
                boundary: Boundary::Ahead,
            },
        }
    }

    fn parse(params: &Value, direction: Direction) -> Self {
        match params.get("cursor").and_then(Value::as_str) {
            None => Self::start(direction),
            Some(cursor) => {
                serde_json::from_str(cursor).unwrap_or_else(|_| Self::native(cursor.to_owned()))
            }
        }
    }

    fn native(cursor: String) -> Self {
        Self::Origin {
            inner: Some(cursor),
            skip: 0,
            boundary: Boundary::Ahead,
        }
    }

    fn at_row(position: u64, inner: Option<String>) -> Self {
        Self::Timeline {
            bound: Some(position),
            open: inner.map(|inner| (position, inner)),
            scans: BTreeMap::new(),
        }
    }

    fn encode(&self) -> Value {
        json!(serde_json::to_string(self).unwrap_or_default())
    }

    fn origin_scan(&self, chat: &str, direction: Direction) -> Option<Scan> {
        match self {
            Self::Timeline {
                open: Some((_, inner)),
                ..
            } => Some(Scan::At {
                cursor: Some(inner.clone()),
                skip: 0,
            }),
            Self::Timeline {
                bound: None, scans, ..
            } if scans.is_empty() => direction.descending().then_some(START),
            Self::Timeline { scans, .. } => scans.get(chat).cloned(),
            Self::Origin {
                inner,
                skip,
                boundary,
            } => (direction.descending() || *boundary == Boundary::Ahead).then(|| Scan::At {
                cursor: inner.clone(),
                skip: *skip,
            }),
        }
    }

    fn reached(&self) -> Option<u64> {
        match self {
            Self::Timeline {
                open: Some((position, _)),
                ..
            } => Some(*position),
            Self::Timeline { bound, .. } => *bound,
            Self::Origin { .. } => None,
        }
    }
}

#[derive(Clone, Copy)]
enum Listing<'a> {
    Turns(&'a str),
    Items,
}

impl Listing<'_> {
    fn turn_key(self) -> &'static str {
        match self {
            Self::Turns(_) => "id",
            Self::Items => "turnId",
        }
    }
}

struct Placement {
    rows: HashMap<String, TimelineTurn>,
    reached: Option<u64>,
    remaining: bool,
}

struct MemberScan {
    member: String,
    remaining: HashSet<String>,
    found: HashMap<String, Value>,
    at: Scan,
    resume: Scan,
    pages: usize,
    wide: bool,
}

impl MemberScan {
    fn new(member: String, start: Scan) -> Self {
        Self {
            member,
            remaining: HashSet::new(),
            found: HashMap::new(),
            at: start.clone(),
            resume: start,
            pages: 0,
            wide: false,
        }
    }

    fn request(&self) -> Option<(Option<String>, usize, usize)> {
        if self.remaining.is_empty() || self.pages == SCAN_PAGES {
            return None;
        }
        let Scan::At { cursor, skip } = &self.at else {
            return None;
        };
        let limit = if self.wide {
            MAX_PAGE
        } else {
            skip.saturating_add(self.remaining.len()).min(MAX_PAGE)
        };
        Some((cursor.clone(), *skip, limit))
    }

    fn absorb(&mut self, cursor: Option<String>, skip: usize, mut page: Value) {
        self.pages += 1;
        let next = page["nextCursor"].as_str().map(str::to_owned);
        let turns = take_entries(&mut page);
        let count = turns.len();
        let mut matched = false;
        for (index, turn) in turns.into_iter().enumerate().skip(skip) {
            let Some(id) = turn["id"].as_str().map(str::to_owned) else {
                continue;
            };
            if self.remaining.remove(&id) {
                matched = true;
                self.resume = match &next {
                    Some(next) if index + 1 == count => Scan::At {
                        cursor: Some(next.clone()),
                        skip: 0,
                    },
                    _ => Scan::At {
                        cursor: cursor.clone(),
                        skip: index + 1,
                    },
                };
                self.found.insert(id, turn);
            }
        }
        self.wide = !matched;
        self.at = next.map_or(Scan::End, |next| Scan::At {
            cursor: Some(next),
            skip: 0,
        });
    }
}

fn limit(params: &Value) -> usize {
    params
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(DEFAULT_PAGE, |limit| (limit as usize).clamp(1, MAX_PAGE))
}

fn backwards_cursor(page: &Value) -> Option<String> {
    page["backwardsCursor"].as_str().map(str::to_owned)
}

fn take_entries(page: &mut Value) -> Vec<Value> {
    match page.get_mut("data").map(Value::take) {
        Some(Value::Array(entries)) => entries,
        _ => Vec::new(),
    }
}

fn turn_ids(entries: &[Value], key: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    entries
        .iter()
        .filter_map(|entry| entry[key].as_str())
        .filter(|turn| seen.insert(*turn))
        .map(str::to_owned)
        .collect()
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
                if key != "item" && key != "items" {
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

fn mark_switches(turns: &mut [Value], rows: &HashMap<String, TimelineTurn>) {
    for turn in turns {
        let marker = turn["id"]
            .as_str()
            .and_then(|id| rows.get(id))
            .and_then(|row| row.switch.clone());
        if let Some(marker) = marker {
            turn["rcSwitch"] = marker;
        }
    }
}

fn origin_next(
    chat: &str,
    direction: Direction,
    cursor: &Cursor,
    next: Option<String>,
    last: Option<u64>,
    placement: &Placement,
    open: bool,
) -> Option<Cursor> {
    let next = next?;
    let ahead = matches!(
        cursor,
        Cursor::Origin {
            boundary: Boundary::Ahead,
            ..
        }
    ) && placement.rows.is_empty();
    Some(match (direction, last) {
        (_, Some(position)) if open => Cursor::Timeline {
            bound: Some(position),
            open: Some((position, next)),
            scans: BTreeMap::new(),
        },
        (Direction::Desc, None) if !placement.remaining => Cursor::Origin {
            inner: Some(next),
            skip: 0,
            boundary: Boundary::Unknown,
        },
        (Direction::Asc, _) if ahead => Cursor::Origin {
            inner: Some(next),
            skip: 0,
            boundary: Boundary::Ahead,
        },
        _ => Cursor::Timeline {
            bound: placement.reached,
            open: None,
            scans: BTreeMap::from([(
                chat.to_owned(),
                Scan::At {
                    cursor: Some(next),
                    skip: 0,
                },
            )]),
        },
    })
}

#[allow(clippy::too_many_arguments)]
fn walk_origin(
    chat: &str,
    direction: Direction,
    inner: Option<String>,
    skip: usize,
    mut boundary: Boundary,
    mut page: Value,
    key: &str,
    indexed: &HashSet<String>,
    left: usize,
) -> (Vec<Value>, Option<Cursor>) {
    let next = page["nextCursor"].as_str().map(str::to_owned);
    let entries = take_entries(&mut page);
    let count = entries.len();
    let mut delivered = Vec::new();
    for (index, entry) in entries.into_iter().enumerate().skip(skip) {
        if entry[key]
            .as_str()
            .is_some_and(|turn| indexed.contains(turn))
        {
            if boundary == Boundary::Ahead {
                boundary = Boundary::Found(Scan::At {
                    cursor: inner.clone(),
                    skip: index,
                });
            }
            continue;
        }
        if delivered.len() == left {
            return (
                delivered,
                Some(Cursor::Origin {
                    inner,
                    skip: index,
                    boundary,
                }),
            );
        }
        delivered.push(entry);
    }
    let cursor = match (next, direction) {
        (Some(next), _) => Some(Cursor::Origin {
            inner: Some(next),
            skip: 0,
            boundary,
        }),
        (None, Direction::Asc) => {
            let scans = match boundary {
                Boundary::Found(scan) => BTreeMap::from([(chat.to_owned(), scan)]),
                Boundary::Ahead => BTreeMap::from([(
                    chat.to_owned(),
                    Scan::At {
                        cursor: inner,
                        skip: count,
                    },
                )]),
                Boundary::Unknown => BTreeMap::new(),
            };
            Some(Cursor::Timeline {
                bound: None,
                open: None,
                scans,
            })
        }
        (None, Direction::Desc) => None,
    };
    (delivered, cursor)
}

#[derive(Default)]
struct HistoryPage {
    data: Vec<Value>,
    backwards: Option<Cursor>,
    unavailable: Vec<Value>,
}

impl HistoryPage {
    fn len(&self) -> usize {
        self.data.len() + self.unavailable.len()
    }
}

fn merge_rows(
    rows: &[TimelineTurn],
    members: Vec<MemberScan>,
    scans: &mut BTreeMap<String, Scan>,
    page: &mut HistoryPage,
) -> Result<(), RpcError> {
    let mut found = HashMap::new();
    for member in members {
        if !member.remaining.is_empty() && member.at != Scan::End {
            return Err(RpcError::new(
                crate::rpc::error::RpcCode::Unavailable,
                "This history page exceeded the provider read limit.",
            ));
        }
        for (turn, value) in member.found {
            found.insert((member.member.clone(), turn), value);
        }
        scans.insert(member.member, member.resume);
    }
    for row in rows {
        if let Some(mut turn) = found.remove(&(row.member.clone(), row.turn.clone())) {
            if let Some(marker) = &row.switch {
                turn["rcSwitch"] = marker.clone();
            }
            page.data.push(turn);
        } else {
            page.unavailable
                .push(json!({"id":row.turn,"position":row.position,"rcSwitch":row.switch}));
        }
    }
    Ok(())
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
        self.name_public_source(thread);
        if include_turns {
            let mut page = self
                .chat_turns_page(
                    chat,
                    &json!({"sortDirection":"desc","limit":READ_TURNS,"itemsView":"full"}),
                )
                .await?;
            let mut turns = take_entries(&mut page);
            turns.reverse();
            response["thread"]["turns"] = Value::Array(turns);
            if let Some(gaps) = page.get_mut("rcUnavailableTurns") {
                response["thread"]["rcUnavailableTurns"] = gaps.take();
            }
        } else if let Some(thread) = response["thread"].as_object_mut() {
            thread.remove("turns");
        }
        Ok(response)
    }

    async fn chat_turns_page(&self, chat: &str, params: &Value) -> RpcResult {
        let direction = Direction::parse(params)?;
        let view = params
            .get("itemsView")
            .and_then(Value::as_str)
            .unwrap_or("summary");
        self.chat_page(
            chat,
            Listing::Turns(view),
            Cursor::parse(params, direction),
            direction,
            limit(params),
        )
        .await
    }

    pub(in crate::gateway) async fn chat_items_page(
        &self,
        chat: &str,
        params: &Value,
    ) -> RpcResult {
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
        self.chat_page(
            chat,
            Listing::Items,
            Cursor::parse(params, direction),
            direction,
            limit,
        )
        .await
    }

    async fn chat_page(
        &self,
        chat: &str,
        listing: Listing<'_>,
        cursor: Cursor,
        direction: Direction,
        limit: usize,
    ) -> RpcResult {
        let members = self.chat_members(chat).await.map_err(RpcError::from)?;
        if let [member] = members.as_slice()
            && member.native == chat
            && let Some(scan) = cursor.origin_scan(chat, direction)
        {
            return self
                .origin_page(chat, listing, &cursor, scan, direction, limit)
                .await;
        }
        let indexed = self
            .chats
            .store
            .indexed_turns(chat, chat)
            .await
            .map_err(RpcError::from)?;
        Box::pin(self.mixed_page(chat, listing, cursor, direction, limit, &indexed)).await
    }

    async fn member_page(
        &self,
        member: &str,
        listing: Listing<'_>,
        cursor: Option<String>,
        limit: usize,
        direction: Direction,
    ) -> Result<Value, RpcError> {
        match listing {
            Listing::Turns(view) => {
                self.member_turns(member, cursor, limit, direction, view)
                    .await
            }
            Listing::Items => self
                .chat_items(member, None, direction.as_str(), cursor, limit as u32)
                .await
                .map_err(RpcError::from),
        }
    }

    async fn member_turns(
        &self,
        member: &str,
        cursor: Option<String>,
        limit: usize,
        direction: Direction,
        view: &str,
    ) -> Result<Value, RpcError> {
        let mut page = self
            .cluster_history_page(
                "thread/turns/list",
                json!({"threadId":member,"cursor":cursor,"limit":limit,"sortDirection":direction.as_str(),"itemsView":view}),
            )
            .await
            .map_err(RpcError::from)?;
        if !page["data"].is_array()
            || !matches!(page.get("nextCursor"), Some(Value::Null | Value::String(_)))
        {
            return Err(RpcError::new(
                crate::rpc::error::RpcCode::Unavailable,
                "The provider returned an incomplete turn page.",
            ));
        }
        self.project_inputs(member, &mut page).await;
        Ok(page)
    }

    async fn origin_page(
        &self,
        chat: &str,
        listing: Listing<'_>,
        cursor: &Cursor,
        scan: Scan,
        direction: Direction,
        limit: usize,
    ) -> RpcResult {
        let Scan::At {
            cursor: inner,
            skip,
        } = scan
        else {
            return Ok(json!({"data": [], "nextCursor": null}));
        };
        let mut page = self
            .member_page(
                chat,
                listing,
                inner,
                skip.saturating_add(limit).min(MAX_PAGE),
                direction,
            )
            .await?;
        let next = page["nextCursor"].as_str().map(str::to_owned);
        let backwards = backwards_cursor(&page).filter(|_| skip == 0);
        let mut entries = take_entries(&mut page);
        entries.drain(..skip.min(entries.len()));
        let key = listing.turn_key();
        let placement = self
            .place(chat, cursor, direction, turn_ids(&entries, key))
            .await?;
        if let Listing::Turns(_) = listing {
            mark_switches(&mut entries, &placement.rows);
        }
        let position = |entry: Option<&Value>| {
            entry
                .and_then(|entry| entry[key].as_str())
                .and_then(|turn| placement.rows.get(turn))
                .map(|row| row.position)
        };
        let last = position(entries.last());
        let backwards = match listing {
            Listing::Turns(_) => None,
            Listing::Items => backwards.map(|inner| match position(entries.first()) {
                Some(position) => Cursor::at_row(position, Some(inner)),
                None => Cursor::native(inner),
            }),
        };
        let next = origin_next(
            chat,
            direction,
            cursor,
            next,
            last,
            &placement,
            matches!(listing, Listing::Items),
        );
        let mut data = Value::Array(entries);
        if let Listing::Items = listing {
            without_ordinals(&mut data);
        }
        Ok(json!({
            "data": data,
            "nextCursor": next.map(|cursor| cursor.encode()),
            "backwardsCursor": backwards.map(|cursor| cursor.encode()),
        }))
    }

    async fn place(
        &self,
        chat: &str,
        cursor: &Cursor,
        direction: Direction,
        turns: Vec<String>,
    ) -> Result<Placement, RpcError> {
        let rows = self.chats.store.origin_turns(chat, turns).await?;
        let reached = rows
            .values()
            .map(|row| row.position)
            .reduce(|left, right| {
                if direction.descending() {
                    left.min(right)
                } else {
                    left.max(right)
                }
            })
            .or(cursor.reached());
        let remaining = direction.descending()
            && !matches!(cursor, Cursor::Origin { .. })
            && !self
                .chats
                .store
                .timeline(chat, reached, None, 1, true)
                .await?
                .is_empty();
        Ok(Placement {
            rows,
            reached,
            remaining,
        })
    }

    async fn mixed_page(
        &self,
        chat: &str,
        listing: Listing<'_>,
        cursor: Cursor,
        direction: Direction,
        limit: usize,
        indexed: &HashSet<String>,
    ) -> RpcResult {
        let mut cursor = Some(cursor);
        let mut result = HistoryPage::default();
        let mut reads = 0;
        let mut wide = false;
        while result.len() < limit {
            let Some(current) = cursor.take() else {
                break;
            };
            let left = limit - result.len();
            match current {
                Cursor::Timeline { bound, open, scans } => {
                    let (before, after) = match (&listing, &open) {
                        (Listing::Items, Some((position, _))) => direction.through(*position),
                        _ => direction.beyond(bound),
                    };
                    let rows = self
                        .chats
                        .store
                        .timeline(chat, before, after, left, direction.descending())
                        .await?;
                    let start = result.len();
                    cursor = match listing {
                        Listing::Turns(view) => {
                            self.timeline_turns(&rows, scans, direction, left, view, &mut result)
                                .await?
                        }
                        Listing::Items => {
                            self.timeline_items(chat, &rows, open, direction, left, &mut result)
                                .await?
                        }
                    };
                    if result.len() == start && matches!(cursor, Some(Cursor::Timeline { .. })) {
                        break;
                    }
                }
                Cursor::Origin {
                    inner,
                    skip,
                    boundary,
                } => {
                    if reads == SCAN_PAGES {
                        cursor = Some(Cursor::Origin {
                            inner,
                            skip,
                            boundary,
                        });
                        break;
                    }
                    reads += 1;
                    let width = if wide {
                        MAX_PAGE
                    } else {
                        skip.saturating_add(left).min(MAX_PAGE)
                    };
                    let page = self
                        .member_page(chat, listing, inner.clone(), width, direction)
                        .await?;
                    let backwards = match listing {
                        Listing::Items if skip == 0 => backwards_cursor(&page),
                        _ => None,
                    };
                    let (delivered, next) = walk_origin(
                        chat,
                        direction,
                        inner,
                        skip,
                        boundary,
                        page,
                        listing.turn_key(),
                        indexed,
                        left,
                    );
                    wide = delivered.is_empty();
                    if result.data.is_empty() {
                        result.backwards = backwards.map(Cursor::native);
                    }
                    result.data.extend(delivered);
                    cursor = next;
                }
            }
        }
        let mut data = Value::Array(result.data);
        if let Listing::Items = listing {
            without_ordinals(&mut data);
        }
        rewrite_thread(&mut data, chat);
        let mut page = json!({
            "data": data,
            "nextCursor": cursor.map(|cursor| cursor.encode()),
            "backwardsCursor": result.backwards.map(|cursor| cursor.encode()),
        });
        if !result.unavailable.is_empty() {
            page["rcUnavailableTurns"] = Value::Array(result.unavailable);
        }
        Ok(page)
    }

    async fn timeline_turns(
        &self,
        rows: &[TimelineTurn],
        mut scans: BTreeMap<String, Scan>,
        direction: Direction,
        left: usize,
        view: &str,
        page: &mut HistoryPage,
    ) -> Result<Option<Cursor>, RpcError> {
        let mut members = BTreeMap::new();
        for row in rows {
            let member = members.entry(&row.member).or_insert_with(|| {
                let start = scans.remove(&row.member).unwrap_or(START);
                MemberScan::new(row.member.clone(), start)
            });
            member.remaining.insert(row.turn.clone());
        }
        let members = futures_util::stream::iter(
            members
                .into_values()
                .map(|scan| self.read_member(scan, direction, view).boxed()),
        )
        .buffered(MEMBER_READS)
        .collect::<Vec<_>>()
        .await
        .into_iter()
        .collect::<Result<Vec<_>, _>>()?;
        merge_rows(rows, members, &mut scans, page)?;
        Ok(match rows.last() {
            Some(last) if rows.len() == left => Some(Cursor::Timeline {
                bound: Some(last.position),
                open: None,
                scans,
            }),
            _ => direction.after_timeline(),
        })
    }

    async fn read_member(
        &self,
        mut scan: MemberScan,
        direction: Direction,
        view: &str,
    ) -> Result<MemberScan, RpcError> {
        while let Some((cursor, skip, limit)) = scan.request() {
            let page = self
                .member_turns(&scan.member, cursor.clone(), limit, direction, view)
                .await?;
            scan.absorb(cursor, skip, page);
        }
        Ok(scan)
    }

    async fn timeline_items(
        &self,
        chat: &str,
        rows: &[TimelineTurn],
        open: Option<(u64, String)>,
        direction: Direction,
        left: usize,
        result: &mut HistoryPage,
    ) -> Result<Option<Cursor>, RpcError> {
        let mut inner = open
            .filter(|(position, _)| rows.first().is_some_and(|row| row.position == *position))
            .map(|(_, inner)| inner);
        let start = result.data.len();
        for row in rows {
            let wanted = left - (result.data.len() - start);
            let continuing = inner.is_some();
            let mut page = self
                .chat_items(
                    &row.member,
                    Some(&row.turn),
                    direction.as_str(),
                    inner.take(),
                    wanted as u32,
                )
                .await
                .map_err(RpcError::from)?;
            if result.data.is_empty() {
                result.backwards = Some(Cursor::at_row(row.position, backwards_cursor(&page)));
            }
            if !continuing
                && page["data"].as_array().is_some_and(Vec::is_empty)
                && page.get("nextCursor") == Some(&Value::Null)
                && self.chat_running_turn(chat).await.as_deref() != Some(row.turn.as_str())
            {
                result.data.push(json!({"turnId":row.turn,"isComplete":true,
                    "item":{"type":"rcHistoryUnavailable","id":format!("history-gap-{}",row.turn)}}));
            }
            result.data.extend(take_entries(&mut page));
            if let Some(next) = page["nextCursor"].as_str() {
                return Ok(Some(Cursor::Timeline {
                    bound: Some(row.position),
                    open: Some((row.position, next.to_owned())),
                    scans: BTreeMap::new(),
                }));
            }
            if result.data.len() - start >= left {
                return Ok(Some(Cursor::Timeline {
                    bound: Some(row.position),
                    open: None,
                    scans: BTreeMap::new(),
                }));
            }
        }
        Ok(match rows.last() {
            Some(last) if rows.len() == left => Some(Cursor::Timeline {
                bound: Some(last.position),
                open: None,
                scans: BTreeMap::new(),
            }),
            _ => direction.after_timeline(),
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::test_support::{FakeControl, TestGateway};

    const CHAT: &str = "chat";

    fn row(position: u64, member: &str, turn: &str, switch: Option<Value>) -> TimelineTurn {
        TimelineTurn {
            position,
            member: member.into(),
            turn: turn.into(),
            switch,
        }
    }

    fn at(cursor: Option<&str>, skip: usize) -> Scan {
        Scan::At {
            cursor: cursor.map(str::to_owned),
            skip,
        }
    }

    fn placement(rows: &[TimelineTurn], reached: Option<u64>, remaining: bool) -> Placement {
        Placement {
            rows: rows
                .iter()
                .map(|row| (row.turn.clone(), row.clone()))
                .collect(),
            reached,
            remaining,
        }
    }

    fn page(ids: &[&str], next: Option<&str>) -> Value {
        json!({
            "data": ids.iter().map(|id| json!({"id": id, "status": "completed"})).collect::<Vec<_>>(),
            "nextCursor": next,
        })
    }

    fn scanning(member: &str, start: Scan, turns: &[&str]) -> MemberScan {
        let mut scan = MemberScan::new(member.into(), start);
        scan.remaining
            .extend(turns.iter().map(|turn| (*turn).to_owned()));
        scan
    }

    #[test]
    fn cursors_round_trip_and_accept_legacy_and_native_shapes() {
        let cursor = Cursor::Timeline {
            bound: Some(4),
            open: None,
            scans: BTreeMap::from([("member".into(), at(Some("native"), 2))]),
        };
        assert_eq!(
            Cursor::parse(&json!({"cursor": cursor.encode()}), Direction::Desc),
            cursor
        );
        let origin = Cursor::Origin {
            inner: Some("native".into()),
            skip: 3,
            boundary: Boundary::Found(at(None, 7)),
        };
        assert_eq!(
            Cursor::parse(&json!({"cursor": origin.encode()}), Direction::Asc),
            origin
        );
        assert_eq!(
            Cursor::parse(
                &json!({"cursor": r#"{"phase":"timeline","bound":4,"open":[5,"member-cursor"]}"#}),
                Direction::Desc
            ),
            Cursor::Timeline {
                bound: Some(4),
                open: Some((5, "member-cursor".into())),
                scans: BTreeMap::new(),
            }
        );
        assert_eq!(
            Cursor::parse(
                &json!({"cursor": r#"{"phase":"origin","inner":"x"}"#}),
                Direction::Asc
            ),
            Cursor::Origin {
                inner: Some("x".into()),
                skip: 0,
                boundary: Boundary::Unknown,
            }
        );
        assert_eq!(
            Cursor::parse(&json!({"cursor": "12"}), Direction::Desc),
            Cursor::Origin {
                inner: Some("12".into()),
                skip: 0,
                boundary: Boundary::Ahead,
            }
        );
        assert_eq!(
            Cursor::parse(&json!({}), Direction::Asc),
            Cursor::Origin {
                inner: None,
                skip: 0,
                boundary: Boundary::Ahead,
            }
        );
    }

    #[test]
    fn origin_only_paging_continues_natively_only_where_no_indexed_row_is_skipped() {
        let desc = Direction::Desc;
        let asc = Direction::Asc;
        assert_eq!(Cursor::start(desc).origin_scan(CHAT, desc), Some(START));
        assert_eq!(Cursor::start(asc).origin_scan(CHAT, asc), Some(START));
        let legacy_asc = Cursor::Origin {
            inner: Some("n".into()),
            skip: 0,
            boundary: Boundary::Unknown,
        };
        assert_eq!(legacy_asc.origin_scan(CHAT, asc), None);
        assert_eq!(legacy_asc.origin_scan(CHAT, desc), Some(at(Some("n"), 0)));
        let legacy_timeline = Cursor::Timeline {
            bound: Some(3),
            open: None,
            scans: BTreeMap::new(),
        };
        assert_eq!(legacy_timeline.origin_scan(CHAT, desc), None);
        assert_eq!(
            Cursor::Timeline {
                bound: None,
                open: None,
                scans: BTreeMap::new(),
            }
            .origin_scan(CHAT, asc),
            None
        );
        let scanned = Cursor::Timeline {
            bound: Some(3),
            open: None,
            scans: BTreeMap::from([(CHAT.into(), at(Some("n"), 1))]),
        };
        assert_eq!(scanned.origin_scan(CHAT, asc), Some(at(Some("n"), 1)));
        let open = Cursor::Timeline {
            bound: Some(3),
            open: Some((3, "items".into())),
            scans: BTreeMap::new(),
        };
        assert_eq!(open.origin_scan(CHAT, desc), Some(at(Some("items"), 0)));
    }

    #[test]
    fn origin_only_cursors_leave_the_native_walk_only_when_indexed_rows_remain() {
        let desc = Direction::Desc;
        let start = Cursor::start(desc);
        let indexed = [row(9, CHAT, "t9", None)];
        let timeline = |bound| Cursor::Timeline {
            bound,
            open: None,
            scans: BTreeMap::from([(CHAT.into(), at(Some("n"), 0))]),
        };
        assert_eq!(
            origin_next(
                CHAT,
                desc,
                &start,
                Some("n".into()),
                Some(9),
                &placement(&indexed, Some(9), true),
                false
            ),
            Some(timeline(Some(9)))
        );
        assert_eq!(
            origin_next(
                CHAT,
                desc,
                &start,
                Some("n".into()),
                None,
                &placement(&indexed, Some(9), false),
                false
            ),
            Some(Cursor::Origin {
                inner: Some("n".into()),
                skip: 0,
                boundary: Boundary::Unknown,
            })
        );
        assert_eq!(
            origin_next(
                CHAT,
                desc,
                &start,
                Some("n".into()),
                None,
                &placement(&[], None, true),
                false
            ),
            Some(timeline(None))
        );
        assert_eq!(
            origin_next(
                CHAT,
                desc,
                &start,
                None,
                Some(9),
                &placement(&indexed, Some(9), true),
                false
            ),
            None
        );
        let asc = Direction::Asc;
        let ahead = Cursor::start(asc);
        assert_eq!(
            origin_next(
                CHAT,
                asc,
                &ahead,
                Some("n".into()),
                None,
                &placement(&[], None, false),
                false
            ),
            Some(Cursor::Origin {
                inner: Some("n".into()),
                skip: 0,
                boundary: Boundary::Ahead,
            })
        );
        assert_eq!(
            origin_next(
                CHAT,
                asc,
                &ahead,
                Some("n".into()),
                None,
                &placement(&indexed, Some(9), false),
                false
            ),
            Some(timeline(Some(9)))
        );
        assert_eq!(
            origin_next(
                CHAT,
                asc,
                &ahead,
                Some("n".into()),
                Some(9),
                &placement(&indexed, Some(9), false),
                true
            ),
            Some(Cursor::Timeline {
                bound: Some(9),
                open: Some((9, "n".into())),
                scans: BTreeMap::new(),
            })
        );
    }

    #[test]
    fn a_member_scan_finds_its_rows_with_one_read_and_resumes_exactly_after_them() {
        let mut scan = scanning("m", START, &["a", "b"]);
        assert_eq!(scan.request(), Some((None, 0, 2)));
        scan.absorb(None, 0, page(&["x", "a", "b"], Some("n2")));
        assert_eq!(scan.request(), None);
        assert_eq!(scan.found.len(), 2);
        assert_eq!(scan.resume, at(Some("n2"), 0));

        let mut scan = scanning("m", START, &["a"]);
        scan.absorb(None, 0, page(&["a", "b", "c"], Some("n2")));
        assert_eq!(scan.resume, at(None, 1));

        let mut scan = scanning("m", at(Some("c1"), 1), &["d"]);
        assert_eq!(scan.request(), Some((Some("c1".into()), 1, 2)));
        scan.absorb(Some("c1".into()), 1, page(&["d", "e"], None));
        assert!(scan.remaining.contains("d"));
        assert_eq!(scan.at, Scan::End);

        let mut scan = scanning("m", at(Some("c1"), 1), &["e"]);
        scan.absorb(Some("c1".into()), 1, page(&["d", "e"], None));
        assert_eq!(scan.resume, at(Some("c1"), 2));
    }

    #[test]
    fn a_member_scan_widens_after_a_miss_and_reports_its_bound() {
        let mut scan = scanning("m", START, &["z"]);
        let mut requests = 0;
        while let Some((cursor, skip, limit)) = scan.request() {
            assert_eq!(limit, if requests == 0 { 1 } else { MAX_PAGE });
            requests += 1;
            scan.absorb(
                cursor,
                skip,
                page(&["a"], Some(format!("n{requests}").as_str())),
            );
        }
        assert_eq!(requests, SCAN_PAGES);
        assert_ne!(scan.at, Scan::End);
        assert_eq!(scan.resume, START);
    }

    #[test]
    fn merged_rows_keep_public_order_markers_and_report_missing_turns() {
        let marker = json!({"provider":"claude"});
        let rows = [
            row(3, "a", "t3", None),
            row(2, "b", "t2", Some(marker.clone())),
            row(1, "a", "t1", None),
        ];
        let mut first = scanning("a", START, &["t3", "t1"]);
        first.absorb(None, 0, page(&["t3"], None));
        let mut second = scanning("b", START, &["t2"]);
        second.absorb(None, 0, page(&["t2"], Some("n")));
        let mut result = HistoryPage::default();
        let mut scans = BTreeMap::new();
        let limited = scanning("a", START, &["t1"]);
        assert!(merge_rows(&rows, vec![limited], &mut scans, &mut result).is_err());
        assert_eq!(result.len(), 0);
        merge_rows(&rows, vec![first, second], &mut scans, &mut result).unwrap();
        assert_eq!(result.len(), 3);
        assert_eq!(result.data[0]["id"], "t3");
        assert_eq!(result.data[0]["status"], "completed");
        assert_eq!(result.data[1]["id"], "t2");
        assert_eq!(result.data[1]["rcSwitch"], marker);
        assert_eq!(
            result.unavailable,
            [json!({"id":"t1","position":1,"rcSwitch":null})]
        );
        assert_eq!(scans["a"], at(None, 1));
        assert_eq!(scans["b"], at(Some("n"), 0));
    }

    #[test]
    fn the_origin_walk_filters_indexed_turns_and_resumes_inside_a_page() {
        let indexed = HashSet::from(["i1".to_owned(), "i2".to_owned()]);
        let (delivered, next) = walk_origin(
            CHAT,
            Direction::Desc,
            Some("c".into()),
            0,
            Boundary::Unknown,
            page(&["i2", "u3", "i1", "u2", "u1"], Some("n")),
            "id",
            &indexed,
            2,
        );
        assert_eq!(
            delivered
                .iter()
                .map(|turn| turn["id"].clone())
                .collect::<Vec<_>>(),
            [json!("u3"), json!("u2")]
        );
        assert_eq!(
            next,
            Some(Cursor::Origin {
                inner: Some("c".into()),
                skip: 4,
                boundary: Boundary::Unknown,
            })
        );

        let (delivered, next) = walk_origin(
            CHAT,
            Direction::Asc,
            Some("c".into()),
            1,
            Boundary::Ahead,
            page(&["u0", "u1", "i1", "i2"], None),
            "id",
            &indexed,
            5,
        );
        assert_eq!(delivered.len(), 1);
        assert_eq!(
            next,
            Some(Cursor::Timeline {
                bound: None,
                open: None,
                scans: BTreeMap::from([(CHAT.into(), at(Some("c"), 2))]),
            })
        );

        let (_, next) = walk_origin(
            CHAT,
            Direction::Asc,
            None,
            0,
            Boundary::Ahead,
            page(&["u0"], None),
            "id",
            &indexed,
            5,
        );
        assert_eq!(
            next,
            Some(Cursor::Timeline {
                bound: None,
                open: None,
                scans: BTreeMap::from([(CHAT.into(), at(None, 1))]),
            })
        );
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

    #[tokio::test]
    async fn an_origin_only_chat_reads_one_native_page_with_the_requested_view() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = TestGateway::with_native_runtime(directory.path());
        let chat = "4f1d3c52-8a6b-4e0f-9d1c-2b7a5e6f8a90";
        let native = json!({
            "data": [
                {"id":"t2","items":[],"itemsView":"full","status":"failed","error":{"message":"boom"},"startedAt":20,"completedAt":21,"durationMs":1000},
                {"id":"t1","items":[],"itemsView":"full","status":"interrupted","error":null,"startedAt":10,"completedAt":null,"durationMs":null},
            ],
            "nextCursor": "native-2",
        });
        let mut control = FakeControl::attach(&gateway, 16).await.requests;
        let responder = {
            let gateway = Arc::clone(&gateway);
            let native = native.clone();
            tokio::spawn(async move {
                let mut seen = Vec::new();
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    let result = match request["method"].as_str() {
                        Some("thread/turns/list") => {
                            seen.push(request["params"].clone());
                            native.clone()
                        }
                        _ => json!({}),
                    };
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(Ok(result));
                    }
                    if seen.len() == 2 {
                        return seen;
                    }
                }
                seen
            })
        };
        let first = gateway
            .chat_turns_page(
                chat,
                &json!({"sortDirection":"desc","limit":2,"itemsView":"full"}),
            )
            .await
            .unwrap();
        assert_eq!(first["data"], native["data"]);
        let next = first["nextCursor"].as_str().unwrap();
        assert_eq!(
            Cursor::parse(&json!({"cursor": next}), Direction::Desc),
            Cursor::Origin {
                inner: Some("native-2".into()),
                skip: 0,
                boundary: Boundary::Unknown,
            }
        );
        gateway
            .chat_turns_page(
                chat,
                &json!({"sortDirection":"desc","limit":2,"itemsView":"notLoaded","cursor":next}),
            )
            .await
            .unwrap();
        let seen = responder.await.unwrap();
        assert_eq!(seen.len(), 2);
        assert_eq!(seen[0]["threadId"], chat);
        assert_eq!(seen[0]["itemsView"], "full");
        assert_eq!(seen[0]["limit"], 2);
        assert_eq!(seen[0]["cursor"], Value::Null);
        assert_eq!(seen[1]["itemsView"], "notLoaded");
        assert_eq!(seen[1]["cursor"], "native-2");
    }

    fn native_items(items: &[(&str, &str)], params: &Value) -> Value {
        let descending = params["sortDirection"] == "desc";
        let mut listed = items
            .iter()
            .filter(|(turn, _)| params["turnId"].is_null() || params["turnId"] == **turn)
            .collect::<Vec<_>>();
        if descending {
            listed.reverse();
        }
        if let Some(cursor) = params["cursor"].as_str() {
            let (id, inclusive) = cursor
                .strip_suffix('!')
                .map_or((cursor, false), |id| (id, true));
            let anchor = listed.iter().position(|(_, item)| *item == id).unwrap();
            listed.drain(..anchor + usize::from(!inclusive));
        }
        let more = listed.len() > params["limit"].as_u64().unwrap() as usize;
        listed.truncate(params["limit"].as_u64().unwrap() as usize);
        json!({
            "data": listed.iter().map(|(turn, item)| json!({"turnId": turn, "item": {"id": item}})).collect::<Vec<_>>(),
            "nextCursor": listed.last().filter(|_| more).map(|(_, item)| item),
            "backwardsCursor": listed.first().map(|(_, item)| format!("{item}!")),
        })
    }

    #[tokio::test]
    async fn a_page_of_a_switched_chat_can_be_read_onwards_in_both_directions() {
        use crate::chats::{Harness, Member, MemberState};

        const ORIGIN: &str = "11111111-2222-4333-8444-555555555555";
        const OTHER: &str = "22222222-2222-4333-8444-555555555555";
        let origin = [
            ("before", "a"),
            ("before", "b"),
            ("before", "c"),
            ("t1", "d"),
            ("t1", "e"),
            ("t3", "h"),
        ];
        let other = [("t2", "f"), ("t2", "g"), ("t4", "i"), ("t4", "j")];
        let directory = tempfile::tempdir().unwrap();
        let gateway = TestGateway::with_native_runtime(directory.path());
        let mut control = FakeControl::attach(&gateway, 16).await.requests;
        let responder = {
            let gateway = Arc::clone(&gateway);
            tokio::spawn(async move {
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    let params = &request["params"];
                    let result = match request["method"].as_str() {
                        Some("thread/items/list") if params["threadId"] == ORIGIN => {
                            native_items(&origin, params)
                        }
                        Some("thread/items/list") => native_items(&other, params),
                        _ => json!({}),
                    };
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(Ok(result));
                    }
                }
            })
        };
        let store = &gateway.chats.store;
        store
            .save_selection(crate::chats::store::SaveRequest {
                chat: ORIGIN.into(),
                cwd: "/work".into(),
                origin: Harness::Codex,
                origin_model_provider: Some("codex:openai".into()),
                request_id: "save".into(),
                fingerprint: "f".into(),
                expected_revision: 0,
                selection: crate::chats::Selection {
                    provider: Harness::Codex,
                    model: "model".into(),
                    effort: None,
                    route: None,
                    service_tier: None,
                    summary: None,
                },
                target: None,
                switched: true,
            })
            .await
            .unwrap();
        store
            .add_member(Member {
                native: OTHER.into(),
                chat: ORIGIN.into(),
                harness: Harness::Codex,
                model_provider: Some("codex:other".into()),
                state: MemberState::Resumable,
                coverage: 0,
            })
            .await
            .unwrap();
        for (member, turn) in [(ORIGIN, "t1"), (OTHER, "t2"), (ORIGIN, "t3"), (OTHER, "t4")] {
            store.observe_turn(ORIGIN, member, turn).await.unwrap();
        }

        let everything = "abcdefghij";
        let page = async |direction: &str, cursor: Option<&str>, limit: usize| {
            let page = gateway
                .chat_items_page(
                    ORIGIN,
                    &json!({"sortDirection": direction, "cursor": cursor, "limit": limit}),
                )
                .await
                .unwrap();
            let ids = page["data"]
                .as_array()
                .unwrap()
                .iter()
                .map(|entry| entry["item"]["id"].as_str().unwrap())
                .collect::<String>();
            let cursor = |key: &str| page[key].as_str().map(str::to_owned);
            (ids, cursor("nextCursor"), cursor("backwardsCursor"))
        };
        let walk = async |direction: &str, mut cursor: Option<String>| {
            let mut all = String::new();
            while let Some(current) = cursor {
                let (ids, next, _) = page(direction, Some(&current), 3).await;
                all += &ids;
                cursor = next;
            }
            all
        };
        for limit in 1..=4 {
            let mut cursor = None;
            let mut pages = 0;
            loop {
                let within_native_page = cursor.as_deref().is_some_and(|cursor: &str| {
                    matches!(serde_json::from_str(cursor), Ok(Cursor::Origin { skip, .. }) if skip > 0)
                });
                let (ids, next, backwards) = page("desc", cursor.as_deref(), limit).await;
                assert_eq!(
                    backwards.is_none(),
                    within_native_page,
                    "limit {limit}, page {ids}"
                );
                if let Some(newest) = ids.chars().next()
                    && !within_native_page
                {
                    let position = everything.find(newest).unwrap();
                    let onwards = walk("asc", backwards.clone()).await;
                    assert!(
                        [&everything[position..], &everything[position + 1..]]
                            .contains(&onwards.as_str()),
                        "limit {limit}, page {ids}, onwards {onwards}"
                    );
                    let (newer, _, back) = page("asc", backwards.as_deref(), limit).await;
                    let turned = everything.find(newer.chars().next().unwrap()).unwrap();
                    let earlier = walk("desc", back).await.chars().rev().collect::<String>();
                    assert!(
                        [&everything[..=turned], &everything[..turned]].contains(&earlier.as_str()),
                        "limit {limit}, page {newer}, earlier {earlier}"
                    );
                }
                pages += 1;
                match next {
                    Some(next) => cursor = Some(next),
                    None => break,
                }
            }
            assert!(pages >= everything.len() / limit);
        }
        responder.abort();
    }
}
