use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

use anyhow::{Context, Result, bail, ensure};
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior, params};
use serde_json::Value;

use super::{
    Chat, Disposition, Fork, Harness, InputMode, InputRecord, Member, MemberState, Selection,
    TimelineTurn,
};
use crate::storage::private_state::ensure_private_directory;

pub(crate) const MAX_OUTSTANDING_PER_CHAT: i64 = 64;
pub(crate) const MAX_OUTSTANDING: i64 = 4096;
pub(crate) const MAX_MEMBERS_PER_CHAT: i64 = 16;
const MAX_MIXED_CHATS: i64 = 8192;
const MAX_INPUT_RECORDS: i64 = 200_000;
const TERMINAL_RETENTION_SECONDS: i64 = 30 * 24 * 60 * 60;
const MINIMUM_TERMINAL_RETENTION_SECONDS: i64 = 7 * 24 * 60 * 60;
const SETTINGS_REQUESTS_PER_CHAT: i64 = 64;
const MAX_PAGE_COUNT: i64 = 65_536;
const MAX_CARRIED_BYTES: i64 = 64 * 1024 * 1024;
pub(crate) const INACTIVE_UNKNOWN: &str = "inactiveUnknown";
pub(crate) const EVIDENCE_UNAVAILABLE: &str = "evidenceUnavailable";

#[derive(Debug)]
pub(crate) struct StoreCapacity(pub(crate) &'static str);

impl std::fmt::Display for StoreCapacity {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.0)
    }
}

impl std::error::Error for StoreCapacity {}

#[derive(Default)]
struct Index {
    members: HashMap<String, String>,
    diverged: HashSet<String>,
}

#[derive(Clone)]
pub(crate) struct ChatStore {
    directory: Option<PathBuf>,
    connection: Arc<Mutex<Option<Connection>>>,
    index: Arc<RwLock<Index>>,
}

pub(crate) struct SaveRequest {
    pub chat: String,
    pub cwd: String,
    pub origin: Harness,
    pub origin_model_provider: Option<String>,
    pub request_id: String,
    pub fingerprint: String,
    pub expected_revision: u64,
    pub selection: Selection,
    pub target: Option<String>,
    pub switched: bool,
}

#[derive(Debug, PartialEq)]
pub(crate) enum SaveOutcome {
    Saved(Chat),
    Replayed(Chat),
    Superseded(Chat),
    Conflict(Option<Chat>),
    RequestReused,
}

pub(crate) struct ForkRequest {
    pub source: String,
    pub id: String,
    pub cwd: String,
    pub selection: Selection,
    pub target: Option<String>,
    pub revision: Option<u64>,
    pub members: Vec<ForkedMember>,
    pub fork: Fork,
}

pub(crate) struct ForkedMember {
    pub source: String,
    pub native: String,
    pub harness: Harness,
    pub model_provider: Option<String>,
    pub coverage: u64,
}

#[derive(Debug, PartialEq)]
pub(crate) struct Seen {
    pub through: u64,
    pub carrying: Vec<CarryingTurn>,
}

#[derive(Debug, PartialEq)]
pub(crate) struct CarryingTurn {
    pub client_id: String,
    pub previous_position: u64,
}

pub(crate) enum ClaimOutcome {
    Claimed(InputRecord),
    Existing(InputRecord),
}

impl ChatStore {
    pub(crate) fn new(directory: Option<&Path>) -> Self {
        Self {
            directory: directory.map(|directory| directory.join("chats")),
            connection: Arc::default(),
            index: Arc::default(),
        }
    }

    pub(crate) async fn load(&self) -> Result<()> {
        let index = Arc::clone(&self.index);
        self.run(move |db| {
            let mut loaded = Index::default();
            let mut diverged = db.prepare(
                "SELECT c.id FROM chats c JOIN members m ON m.chat=c.id
                 WHERE c.switched=1 AND (m.native<>c.id OR (c.target IS NOT NULL AND m.model_provider IS NOT c.target))",
            )?;
            loaded.diverged = diverged.query_map([], |row| row.get(0))?.collect::<rusqlite::Result<_>>()?;
            let mut members = db.prepare(
                "SELECT members.native,members.chat FROM members JOIN chats ON chats.id=members.chat WHERE chats.switched=1",
            )?;
            for pair in members.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })? {
                let (native, chat) = pair?;
                loaded.members.insert(native, chat);
            }
            *index.write().expect("chat index poisoned") = loaded;
            Ok(())
        })
        .await
    }

    pub(crate) fn switched_chat(&self, thread: &str) -> Option<String> {
        self.index
            .read()
            .expect("chat index poisoned")
            .members
            .get(thread)
            .cloned()
    }

    pub(crate) fn bound_to_origin(&self, chat: &str) -> bool {
        !self
            .index
            .read()
            .expect("chat index poisoned")
            .diverged
            .contains(chat)
    }

    pub(crate) async fn replayed_save(
        &self,
        chat: &str,
        request: &str,
        fingerprint: &str,
    ) -> Result<Option<SaveOutcome>> {
        let (chat, request, fingerprint) =
            (chat.to_owned(), request.to_owned(), fingerprint.to_owned());
        self.run(move |db| replayed_save(db, &chat, &request, &fingerprint))
            .await
    }

    pub(crate) fn is_secondary_member(&self, thread: &str) -> bool {
        self.index
            .read()
            .expect("chat index poisoned")
            .members
            .get(thread)
            .is_some_and(|chat| chat != thread)
    }

    async fn run<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let connection = Arc::clone(&self.connection);
        let directory = self.directory.clone();
        tokio::task::spawn_blocking(move || {
            let mut cached = connection.lock().expect("chat store connection poisoned");
            if cached.is_none() {
                *cached = Some(open(directory.as_deref())?);
            }
            work(cached.as_mut().expect("initialized chat store"))
        })
        .await
        .context("chat store worker failed")?
    }

    pub(crate) async fn chat(&self, id: &str) -> Result<Option<Chat>> {
        let id = id.to_owned();
        self.run(move |db| read_chat(db, &id)).await
    }

    pub(crate) async fn members(&self, chat: &str) -> Result<Vec<Member>> {
        let chat = chat.to_owned();
        self.run(move |db| {
            let mut statement = db.prepare(
                "SELECT native,chat,harness,model_provider,state,coverage FROM members WHERE chat=? ORDER BY created_at,rowid",
            )?;
            let members = statement
                .query_map([&chat], member_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            members.into_iter().collect()
        })
        .await
    }

    pub(crate) async fn save_selection(&self, request: SaveRequest) -> Result<SaveOutcome> {
        let index = Arc::clone(&self.index);
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if let Some(replay) = replayed_save(&tx, &request.chat, &request.request_id, &request.fingerprint)? {
                return Ok(replay);
            }
            let current = read_chat(&tx, &request.chat)?;
            let revision = current.as_ref().map_or(0, |chat| chat.revision);
            if revision != request.expected_revision {
                return Ok(SaveOutcome::Conflict(current));
            }
            let switched = request.switched || current.as_ref().is_some_and(|chat| chat.switched);
            let now = now();
            let selection = switched.then(|| serde_json::to_string(&request.selection)).transpose()?;
            tx.execute(
                "INSERT INTO chats(id,cwd,revision,selection,target,switched,position,accepted_revision,created_at,updated_at)
                 VALUES(?1,?2,?3,?4,?7,?5,0,0,?6,?6)
                 ON CONFLICT(id) DO UPDATE SET cwd=?2,revision=?3,selection=?4,target=coalesce(?7,target),switched=?5,updated_at=?6",
                params![request.chat, request.cwd, (revision + 1) as i64, selection, switched, now, request.target],
            )?;
            tx.execute(
                "INSERT OR IGNORE INTO members(native,chat,harness,model_provider,state,coverage,created_at)
                 VALUES(?1,?1,?2,?3,'resumable',0,?4)",
                params![
                    request.chat,
                    request.origin.as_str(),
                    request.origin_model_provider,
                    now
                ],
            )?;
            tx.execute(
                "INSERT INTO settings_requests(chat,request,fingerprint,revision,at) VALUES(?,?,?,?,?)",
                params![request.chat, request.request_id, request.fingerprint, (revision + 1) as i64, now],
            )?;
            tx.execute(
                "DELETE FROM settings_requests WHERE chat=?1 AND rowid NOT IN (
                   SELECT rowid FROM settings_requests WHERE chat=?1 ORDER BY at DESC,rowid DESC LIMIT ?2)",
                params![request.chat, SETTINGS_REQUESTS_PER_CHAT],
            )?;
            let saved = read_chat(&tx, &request.chat)?.context("saved chat disappeared")?;
            let left_origin = diverged(&tx, &request.chat)?;
            let members = if switched {
                member_ids(&tx, &request.chat)?
            } else {
                Vec::new()
            };
            tx.commit()?;
            if switched {
                let mut index = index.write().expect("chat index poisoned");
                if left_origin {
                    index.diverged.insert(request.chat.clone());
                } else {
                    index.diverged.remove(&request.chat);
                }
                for member in members {
                    index.members.insert(member, request.chat.clone());
                }
            }
            Ok(SaveOutcome::Saved(saved))
        })
        .await
    }

    pub(crate) async fn add_member(&self, member: Member) -> Result<()> {
        let index = Arc::clone(&self.index);
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let owner = tx
                .query_row(
                    "SELECT chat FROM members WHERE native=?",
                    [&member.native],
                    |row| row.get::<_, String>(0),
                )
                .optional()?;
            match owner {
                Some(owner) if owner == member.chat => {}
                Some(_) => bail!("the native conversation already belongs to another chat"),
                None => {
                    let count: i64 = tx.query_row(
                        "SELECT count(*) FROM members WHERE chat=?",
                        [&member.chat],
                        |row| row.get(0),
                    )?;
                    if count == 1 {
                        admit_mixed(&tx)?;
                    }
                    if count >= MAX_MEMBERS_PER_CHAT {
                        return Err(StoreCapacity("conversation execution members").into());
                    }
                    tx.execute(
                        "INSERT INTO members(native,chat,harness,model_provider,state,coverage,created_at) VALUES(?,?,?,?,?,?,?)",
                        params![
                            member.native,
                            member.chat,
                            member.harness.as_str(),
                            member.model_provider,
                            member.state.as_str(),
                            member.coverage as i64,
                            now()
                        ],
                    )?;
                }
            }
            let switched: bool = tx
                .query_row("SELECT switched FROM chats WHERE id=?", [&member.chat], |row| {
                    row.get(0)
                })
                .optional()?
                .unwrap_or(false);
            tx.commit()?;
            if switched {
                let mut index = index.write().expect("chat index poisoned");
                if member.native != member.chat { index.diverged.insert(member.chat.clone()); }
                index.members.insert(member.native, member.chat);
            }
            Ok(())
        })
        .await
    }

    pub(crate) async fn set_route(&self, chat: &str, route: Option<String>) -> Result<()> {
        let chat = chat.to_owned();
        self.run(move |db| {
            let changed = db.execute(
                "UPDATE chats SET selection=json_set(selection,'$.route',?2),updated_at=?3
                 WHERE id=?1 AND selection IS NOT NULL",
                params![chat, route, now()],
            )?;
            anyhow::ensure!(changed == 1, "the conversation has no saved selection");
            Ok(())
        })
        .await
    }

    pub(crate) async fn routes(&self) -> Result<Vec<(String, Option<String>)>> {
        self.run(|db| {
            let mut statement = db.prepare(
                "SELECT id,json_extract(selection,'$.route') FROM chats WHERE switched=1 AND selection IS NOT NULL",
            )?;
            Ok(statement
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<rusqlite::Result<_>>()?)
        })
        .await
    }

    pub(crate) async fn native_settings_changed(&self, chat: &str) -> Result<bool> {
        let chat = chat.to_owned();
        self.run(move |db| Ok(db.execute(
            "UPDATE chats SET revision=revision+1,selection=NULL,updated_at=?2 WHERE id=?1 AND switched=0",
            params![chat,now()],
        )? != 0)).await
    }

    pub(crate) async fn unused_codex_members(&self) -> Result<Vec<(String, String)>> {
        self.run(|db| {
            let mut statement = db.prepare("SELECT chat,native FROM members WHERE harness='codex' AND state='minted' AND native<>chat")?;
            Ok(statement.query_map([], |r| Ok((r.get(0)?,r.get(1)?)))?.collect::<rusqlite::Result<_>>()?)
        }).await
    }

    pub(crate) async fn discard_unstarted(&self, chat: &str, native: &str) -> Result<bool> {
        let (chat, native, index) = (chat.to_owned(), native.to_owned(), Arc::clone(&self.index));
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let removed = tx.execute(
                "DELETE FROM members WHERE chat=?1 AND native=?2 AND native<>chat AND harness='codex' AND state='minted' AND coverage=0
                 AND NOT EXISTS(SELECT 1 FROM timeline WHERE member=?2)
                 AND NOT EXISTS(SELECT 1 FROM inputs WHERE chat=?1 AND member=?2 AND
                  (turn IS NOT NULL OR disposition IN ('claimed','sending','accepted','recovering','delivered')
                   OR (disposition='unknown' AND coalesce(reason,'')<>?3)))",
                params![chat, native, INACTIVE_UNKNOWN],
            )?;
            if removed == 0 { return Ok(false); }
            tx.execute("DELETE FROM access_overrides WHERE native=?", [&native])?;
            let away = diverged(&tx, &chat)?;
            tx.commit()?;
            let mut index = index.write().expect("chat index poisoned");
            index.members.remove(&native);
            if !away { index.diverged.remove(&chat); }
            Ok(true)
        }).await
    }

    pub(crate) async fn input(
        &self,
        chat: &str,
        producer: &str,
        input_id: &str,
    ) -> Result<Option<InputRecord>> {
        let (chat, producer, input_id) =
            (chat.to_owned(), producer.to_owned(), input_id.to_owned());
        self.run(move |db| read_input(db, &chat, &producer, &input_id))
            .await
    }

    pub(crate) async fn input_blocks_queueing(&self, chat: &str, input_id: &str) -> Result<bool> {
        let (chat, input_id) = (chat.to_owned(), input_id.to_owned());
        self.run(move |db| {
            Ok(db.query_row(
                "SELECT EXISTS(SELECT 1 FROM inputs WHERE chat=?1 AND input=?2 AND disposition<>?3)",
                params![chat, input_id, Disposition::NotStarted.as_str()],
                |row| row.get(0),
            )?)
        })
        .await
    }

    pub(crate) async fn claim(&self, record: InputRecord) -> Result<ClaimOutcome> {
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if let Some(existing) =
                read_input(&tx, &record.chat, &record.producer, &record.input_id)?
                && existing.attempt >= record.attempt
            {
                return Ok(ClaimOutcome::Existing(existing));
            }
            let (chat_outstanding, outstanding): (i64, i64) = tx.query_row(
                "SELECT coalesce(sum(chat=?1),0),count(*) FROM inputs WHERE disposition IN ('claimed','sending') OR (disposition='unknown' AND coalesce(reason,'')<>?2)",
                params![record.chat, INACTIVE_UNKNOWN],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            if chat_outstanding >= MAX_OUTSTANDING_PER_CHAT || outstanding >= MAX_OUTSTANDING {
                return Err(StoreCapacity("outstanding conversation inputs").into());
            }
            prune_inputs(&tx)?;
            write_input(&tx, &record)?;
            tx.commit()?;
            Ok(ClaimOutcome::Claimed(record))
        })
        .await
    }

    pub(crate) async fn update_input(&self, record: &InputRecord) -> Result<()> {
        let record = record.clone();
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            write_input(&tx, &record)?;
            if matches!(
                record.disposition,
                Disposition::Accepted | Disposition::Recovering
            ) && record.mode == Some(InputMode::Start)
                && let (Some(member), Some(turn)) = (&record.member, &record.turn_id)
                && tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM chats WHERE id=? AND switched=1)",
                    [&record.chat],
                    |row| row.get::<_, bool>(0),
                )?
            {
                bind_turn(&tx, &record.chat, member, turn, Some(&record))?;
            }
            tx.commit()?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn holds_order(
        &self,
        chat: &str,
        except: Option<(&str, &str)>,
    ) -> Result<bool> {
        let chat = chat.to_owned();
        let except = except.map(|(producer, input)| (producer.to_owned(), input.to_owned()));
        self.run(move |db| {
            let (producer, input) = except.unwrap_or_default();
            Ok(db
                .query_row(
                    "SELECT 1 FROM inputs WHERE chat=?1 AND (disposition IN ('claimed','sending')
                       OR (disposition='unknown' AND coalesce(reason,'')<>?4))
                     AND NOT (producer=?2 AND input=?3) LIMIT 1",
                    params![chat, producer, input, INACTIVE_UNKNOWN],
                    |_| Ok(()),
                )
                .optional()?
                .is_some())
        })
        .await
    }

    pub(crate) async fn can_resume_turn(&self, turn: &crate::turns::TurnKey) -> Result<bool> {
        let turn = turn.clone();
        self.run(move |db| {
            Ok(db.query_row(
                "SELECT EXISTS(SELECT 1 FROM timeline t JOIN chats c ON c.id=t.chat
                   JOIN members m ON m.native=t.member
                 WHERE t.member=?1 AND t.turn=?2 AND t.position=c.position
                   AND c.revision=c.accepted_revision AND c.target=m.model_provider)",
                params![turn.thread_id(), turn.turn_id()],
                |row| row.get(0),
            )?)
        })
        .await
    }

    pub(crate) async fn turn_input(&self, chat: &str, turn: &str) -> Result<Option<InputRecord>> {
        let (chat, turn) = (chat.to_owned(), turn.to_owned());
        self.run(move |db| {
            db.query_row(
                &format!(
                    "SELECT {INPUT_COLUMNS} FROM inputs WHERE chat=? AND turn=? AND mode='start' ORDER BY updated_at DESC LIMIT 1"
                ),
                params![chat, turn],
                input_row,
            )
            .optional()?
            .transpose()
        })
        .await
    }

    pub(crate) async fn delivered_steers(
        &self,
        chat: &str,
        member: &str,
        client_ids: Vec<String>,
    ) -> Result<Vec<InputRecord>> {
        let (chat, member) = (chat.to_owned(), member.to_owned());
        self.run(move |db| {
            let mut statement = db.prepare(&format!(
                "SELECT {INPUT_COLUMNS} FROM inputs WHERE chat=? AND member=? AND mode='steer' AND disposition='delivered'"
            ))?;
            let records = statement
                .query_map([&chat, &member], input_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .into_iter()
                .collect::<Result<Vec<_>>>()?;
            Ok(records
                .into_iter()
                .filter(|record| client_ids.contains(&record.native_client_id()))
                .collect())
        })
        .await
    }

    pub(crate) async fn unresolved_inputs(&self) -> Result<Vec<InputRecord>> {
        self.run(|db| {
            let mut statement = db.prepare(&format!(
                "SELECT {INPUT_COLUMNS} FROM inputs WHERE disposition IN ('claimed','sending') OR (disposition='unknown' AND coalesce(reason,'') NOT IN (?1,?2)) ORDER BY created_at,rowid"
            ))?;
            let rows = statement
                .query_map(params![INACTIVE_UNKNOWN, EVIDENCE_UNAVAILABLE], input_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows.into_iter().collect()
        })
        .await
    }

    pub(crate) async fn observe_turn(
        &self,
        chat: &str,
        member: &str,
        turn: &str,
    ) -> Result<Option<Value>> {
        let (chat, member, turn) = (chat.to_owned(), member.to_owned(), turn.to_owned());
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let marker = bind_turn(&tx, &chat, &member, &turn, None)?;
            tx.commit()?;
            Ok(marker)
        })
        .await
    }

    pub(crate) async fn input_hold(&self, chat: &str) -> Result<Option<InputRecord>> {
        let chat = chat.to_owned();
        self.run(move |db| {
            let sql = format!(
                "SELECT {INPUT_COLUMNS} FROM inputs
                 WHERE chat=?1 AND disposition='unknown' AND reason=?2 LIMIT 1"
            );
            db.query_row(&sql, params![chat, EVIDENCE_UNAVAILABLE], input_row)
                .optional()?
                .transpose()
        })
        .await
    }

    pub(crate) async fn timeline(
        &self,
        chat: &str,
        before: Option<u64>,
        after: Option<u64>,
        limit: usize,
        descending: bool,
    ) -> Result<Vec<TimelineTurn>> {
        let chat = chat.to_owned();
        self.run(move |db| {
            let order = if descending { "DESC" } else { "ASC" };
            let mut statement = db.prepare(&format!(
                "SELECT position,member,turn,switch FROM timeline
                 WHERE chat=?1 AND (?2 IS NULL OR position<?2) AND (?3 IS NULL OR position>?3)
                 ORDER BY position {order} LIMIT ?4"
            ))?;
            let rows = statement
                .query_map(
                    params![
                        chat,
                        before.map(|value| value as i64),
                        after.map(|value| value as i64),
                        limit as i64
                    ],
                    timeline_row,
                )?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows.into_iter().collect()
        })
        .await
    }

    pub(crate) async fn turn(&self, chat: &str, turn: &str) -> Result<Vec<TimelineTurn>> {
        let (chat, turn) = (chat.to_owned(), turn.to_owned());
        self.run(move |db| {
            let mut statement = db.prepare(
                "SELECT position,member,turn,switch FROM timeline WHERE chat=? AND turn=?",
            )?;
            let rows = statement
                .query_map(params![chat, turn], timeline_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows.into_iter().collect()
        })
        .await
    }

    pub(crate) async fn origin_turns(
        &self,
        chat: &str,
        turns: Vec<String>,
    ) -> Result<HashMap<String, TimelineTurn>> {
        if turns.is_empty() {
            return Ok(HashMap::new());
        }
        let chat = chat.to_owned();
        self.run(move |db| {
            let slots = vec!["?"; turns.len()].join(",");
            let sql = format!(
                "SELECT position,member,turn,switch FROM timeline
                 WHERE member=? AND turn IN ({slots})"
            );
            let mut statement = db.prepare(&sql)?;
            let args = rusqlite::params_from_iter(std::iter::once(chat).chain(turns));
            let mut result = HashMap::new();
            for row in statement.query_map(args, timeline_row)? {
                let row = row??;
                result.insert(row.turn.clone(), row);
            }
            Ok(result)
        })
        .await
    }

    pub(crate) async fn indexed_turns(&self, chat: &str, member: &str) -> Result<HashSet<String>> {
        let (chat, member) = (chat.to_owned(), member.to_owned());
        self.run(move |db| {
            let mut statement =
                db.prepare("SELECT turn FROM timeline WHERE chat=? AND member=?")?;
            let turns = statement
                .query_map(params![chat, member], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<HashSet<_>>>()?;
            Ok(turns)
        })
        .await
    }

    pub(crate) async fn read_only_member(&self, chat: &str, member: &str) -> Result<bool> {
        let (chat, member) = (chat.to_owned(), member.to_owned());
        self.run(move |db| {
            Ok(db
                .query_row(
                    "SELECT 1 FROM inputs WHERE chat=? AND member=? AND access='read-only' AND mode='start' LIMIT 1",
                    params![chat, member],
                    |_| Ok(()),
                )
                .optional()?
                .is_some())
        })
        .await
    }

    pub(crate) async fn access_override(&self, native: &str) -> Result<Option<Value>> {
        let native = native.to_owned();
        self.run(move |db| {
            db.query_row(
                "SELECT restore FROM access_overrides WHERE native=?",
                [&native],
                |row| row.get::<_, String>(0),
            )
            .optional()?
            .map(|restore| serde_json::from_str(&restore))
            .transpose()
            .context("stored access restore policy is unreadable")
        })
        .await
    }

    pub(crate) async fn keep_access_override(
        &self,
        chat: &str,
        native: &str,
        restore: &Value,
    ) -> Result<()> {
        let (chat, native, restore) = (chat.to_owned(), native.to_owned(), restore.to_string());
        self.run(move |db| {
            db.execute(
                "INSERT OR IGNORE INTO access_overrides(native,chat,restore,at) VALUES(?,?,?,?)",
                params![native, chat, restore, now()],
            )?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn clear_access_override(&self, native: &str) -> Result<()> {
        let native = native.to_owned();
        self.run(move |db| {
            db.execute("DELETE FROM access_overrides WHERE native=?", [&native])?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn carry(&self, chat: &str, native: &str, text: String) -> Result<()> {
        let (chat, native) = (chat.to_owned(), native.to_owned());
        self.run(move |db| carry(db, &chat, &native, &text, MAX_CARRIED_BYTES))
            .await
    }

    pub(crate) async fn carried_text(&self, native: &str) -> Result<Option<String>> {
        let native = native.to_owned();
        self.run(move |db| {
            Ok(db
                .query_row(
                    "UPDATE carried SET at=?2 WHERE native=?1 RETURNING text",
                    params![native, now()],
                    |row| row.get(0),
                )
                .optional()?)
        })
        .await
    }

    pub(crate) async fn cover(&self, native: &str, position: u64) -> Result<()> {
        let native = native.to_owned();
        self.run(move |db| {
            db.execute(
                "UPDATE members SET coverage=max(coverage,?2) WHERE native=?1",
                params![native, position as i64],
            )?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn seen(
        &self,
        chat: &str,
        native: &str,
        through: Option<u64>,
    ) -> Result<Seen> {
        let (chat, native) = (chat.to_owned(), native.to_owned());
        self.run(move |db| {
            let mut statement = db.prepare(
                "SELECT t.position,t.member=?2,i.input,i.attempt,i.coverage<>'\"native\"',t.switch IS NOT NULL,i.through FROM timeline t
                 LEFT JOIN inputs i ON i.chat=t.chat AND i.turn=t.turn AND i.member=t.member
                   AND i.mode='start'
                 WHERE t.chat=?1 AND (?3 IS NULL OR t.position<=?3) ORDER BY t.position",
            )?;
            let mut rows =
                statement.query(params![chat, native, through.map(|value| value as i64)])?;
            let mut carrying: Vec<CarryingTurn> = Vec::new();
            let mut covered = 0;
            let mut missed = 0;
            while let Some(row) = rows.next()? {
                let position = row.get::<_, i64>(0)? as u64;
                if !row.get::<_, bool>(1)? {
                    missed = position;
                    continue;
                }
                let input = row.get::<_, Option<String>>(2)?;
                let started = input.is_some() || row.get::<_, bool>(5)?;
                match input {
                    Some(input) if row.get::<_, Option<bool>>(4)? == Some(true) => {
                        let attempt = u32::try_from(row.get::<_, i64>(3)?)
                            .context("stored attempt is invalid")?;
                        carrying.push(CarryingTurn {
                            client_id: super::native_client_id(&input, attempt),
                            previous_position: covered,
                        });
                    }
                    _ if started => carrying.clear(),
                    _ => {}
                }
                if started {
                    covered = covered.max(row.get::<_, Option<i64>>(6)?.map_or(position, |read| read as u64));
                }
                if missed <= covered {
                    covered = position;
                }
            }
            carrying.reverse();
            Ok(Seen {
                through: covered,
                carrying,
            })
        })
        .await
    }

    pub(crate) async fn fork(&self, request: ForkRequest) -> Result<()> {
        let index = Arc::clone(&self.index);
        self.run(move |db| {
            let ForkRequest { source, id, cwd, selection, target, revision, members, fork } =
                request;
            let position = fork.position as i64;
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if members.iter().any(|member| member.native != id) {
                admit_mixed(&tx)?;
            }
            let accepted: i64 = tx.query_row(
                "SELECT coalesce(max(json_extract(switch,'$.revision')),0) FROM timeline WHERE chat=? AND position<=?",
                params![source, position],
                |row| row.get(0),
            )?;
            let revision = revision.map_or(accepted, |revision| revision as i64);
            tx.execute(
                "INSERT INTO chats(id,cwd,revision,selection,target,switched,position,accepted_revision,created_at,updated_at)
                 VALUES(?,?,?,?,?,1,?,?,?,?)",
                params![id, cwd, revision, serde_json::to_string(&selection)?, target, position, accepted, now(), now()],
            )?;
            tx.execute(
                "INSERT INTO forks(chat,position,note,inside_turn) VALUES(?,?,?,?)",
                params![id, position, fork.note, fork.inside_turn],
            )?;
            for member in &members {
                tx.execute(
                    "INSERT INTO members(native,chat,harness,model_provider,state,coverage,created_at) VALUES(?,?,?,?,?,?,?)",
                    params![
                        member.native,
                        id,
                        member.harness.as_str(),
                        member.model_provider,
                        MemberState::Resumable.as_str(),
                        member.coverage as i64,
                        now()
                    ],
                )?;
                tx.execute(
                    "INSERT INTO timeline(chat,position,member,turn,switch)
                     SELECT ?1,position,?2,turn,switch FROM timeline WHERE chat=?3 AND member=?4 AND position<=?5",
                    params![id, member.native, source, member.source, position],
                )?;
                tx.execute(
                    "INSERT INTO access_overrides(native,chat,restore,at)
                     SELECT ?1,?2,restore,at FROM access_overrides WHERE native=?3",
                    params![member.native, id, member.source],
                )?;
            }
            let away = diverged(&tx, &id)?;
            tx.commit()?;
            let mut index = index.write().expect("chat index poisoned");
            if away {
                index.diverged.insert(id.clone());
            }
            for member in members {
                index.members.insert(member.native, id.clone());
            }
            Ok(())
        })
        .await
    }

    pub(crate) async fn forked(&self, chat: &str) -> Result<Option<Fork>> {
        let chat = chat.to_owned();
        self.run(move |db| {
            Ok(db
                .query_row(
                    "SELECT position,note,inside_turn FROM forks WHERE chat=?",
                    [&chat],
                    |row| {
                        Ok(Fork {
                            position: row.get::<_, i64>(0)? as u64,
                            note: row.get(1)?,
                            inside_turn: row.get(2)?,
                        })
                    },
                )
                .optional()?)
        })
        .await
    }

    pub(crate) async fn forget(&self, chat: &str) -> Result<()> {
        let chat = chat.to_owned();
        let index = Arc::clone(&self.index);
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            for table in [
                "timeline",
                "settings_requests",
                "inputs",
                "access_overrides",
                "carried",
                "forks",
            ] {
                tx.execute(&format!("DELETE FROM {table} WHERE chat=?"), [&chat])?;
            }
            tx.execute("DELETE FROM members WHERE chat=?", [&chat])?;
            tx.execute("DELETE FROM chats WHERE id=?", [&chat])?;
            tx.commit()?;
            let mut index = index.write().expect("chat index poisoned");
            index.diverged.remove(&chat);
            index.members.retain(|_, owner| *owner != chat);
            Ok(())
        })
        .await
    }
}

fn open(directory: Option<&Path>) -> Result<Connection> {
    let mut db = match directory {
        Some(directory) => {
            ensure_private_directory(directory)?;
            Connection::open(directory.join("chats.sqlite3"))?
        }
        None => Connection::open_in_memory()?,
    };
    db.busy_timeout(std::time::Duration::from_secs(5))?;
    db.execute_batch(&format!(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=FULL;
         PRAGMA max_page_count={MAX_PAGE_COUNT};
         CREATE TABLE IF NOT EXISTS chats(
           id TEXT PRIMARY KEY, cwd TEXT NOT NULL, revision INTEGER NOT NULL, selection TEXT, target TEXT,
           switched INTEGER NOT NULL, position INTEGER NOT NULL, accepted_revision INTEGER NOT NULL,
           created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS members(
           native TEXT PRIMARY KEY, chat TEXT NOT NULL, harness TEXT NOT NULL, model_provider TEXT,
           state TEXT NOT NULL, coverage INTEGER NOT NULL, created_at INTEGER NOT NULL);
         CREATE INDEX IF NOT EXISTS members_chat ON members(chat);
         CREATE TABLE IF NOT EXISTS settings_requests(
           chat TEXT NOT NULL, request TEXT NOT NULL, fingerprint TEXT NOT NULL, revision INTEGER NOT NULL,
           at INTEGER NOT NULL, PRIMARY KEY(chat,request));
         CREATE TABLE IF NOT EXISTS inputs(
           chat TEXT NOT NULL, producer TEXT NOT NULL, input TEXT NOT NULL, fingerprint TEXT NOT NULL,
           disposition TEXT NOT NULL, attempt INTEGER NOT NULL, revision INTEGER, member TEXT,
           provider TEXT, mode TEXT, turn TEXT, reason TEXT, request TEXT,
           retryable INTEGER NOT NULL DEFAULT 0, access TEXT, account TEXT, selection TEXT, coverage TEXT, through INTEGER,
           created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
           PRIMARY KEY(chat,producer,input));
         CREATE INDEX IF NOT EXISTS inputs_unresolved ON inputs(disposition,chat);
         CREATE INDEX IF NOT EXISTS inputs_turn ON inputs(chat,turn);
         CREATE TABLE IF NOT EXISTS timeline(
           chat TEXT NOT NULL, position INTEGER NOT NULL, member TEXT NOT NULL, turn TEXT NOT NULL,
           switch TEXT,
           PRIMARY KEY(chat,position), UNIQUE(member,turn));
         CREATE INDEX IF NOT EXISTS timeline_turn ON timeline(chat,turn);
         CREATE TABLE IF NOT EXISTS access_overrides(
           native TEXT PRIMARY KEY, chat TEXT NOT NULL, restore TEXT NOT NULL, at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS carried(
           native TEXT PRIMARY KEY, chat TEXT NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS forks(
           chat TEXT PRIMARY KEY, position INTEGER NOT NULL, note TEXT NOT NULL, inside_turn INTEGER NOT NULL);"
    ))?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    for (column, kind) in [("coverage", "TEXT"), ("through", "INTEGER")] {
        let exists: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('inputs') WHERE name=?)",
            [column],
            |row| row.get(0),
        )?;
        if !exists {
            tx.execute(
                &format!("ALTER TABLE inputs ADD COLUMN {column} {kind}"),
                [],
            )?;
        }
    }
    tx.commit()?;
    Ok(db)
}

fn carry(db: &mut Connection, chat: &str, native: &str, text: &str, limit: i64) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute(
        "INSERT INTO carried(native,chat,text,at) VALUES(?1,?2,?3,?4)
         ON CONFLICT(native) DO UPDATE SET text=?3,at=?4",
        params![native, chat, text, now()],
    )?;
    let evicted = {
        let mut statement = tx.prepare(
            "SELECT native FROM (
               SELECT native,sum(octet_length(text)) OVER (ORDER BY native=?1 DESC,at DESC,native) AS total FROM carried)
             WHERE total>?2 AND native<>?1",
        )?;
        statement
            .query_map(params![native, limit], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    };
    for native in evicted {
        tx.execute("DELETE FROM carried WHERE native=?", [&native])?;
        tx.execute("UPDATE members SET coverage=0 WHERE native=?", [&native])?;
    }
    tx.commit()?;
    Ok(())
}

fn admit_mixed(db: &Connection) -> Result<()> {
    let mixed: i64 = db.query_row(
        "SELECT count(DISTINCT chat) FROM members WHERE native<>chat",
        [],
        |row| row.get(0),
    )?;
    if mixed >= MAX_MIXED_CHATS {
        return Err(StoreCapacity("multi-member conversations").into());
    }
    Ok(())
}

fn diverged(db: &Connection, chat: &str) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM chats c JOIN members m ON m.chat=c.id
         WHERE c.id=?1 AND (m.native<>c.id OR (c.target IS NOT NULL AND m.model_provider IS NOT c.target)))",
        [chat], |row| row.get(0),
    )?)
}

fn bind_turn(
    db: &Connection,
    chat: &str,
    member: &str,
    turn: &str,
    accepted: Option<&InputRecord>,
) -> Result<Option<Value>> {
    let existing = db
        .query_row(
            "SELECT position,switch FROM timeline WHERE chat=? AND member=? AND turn=?",
            params![chat, member, turn],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Option<String>>(1)?)),
        )
        .optional()?;
    if let Some((_, Some(marker))) = &existing {
        return Ok(Some(serde_json::from_str(marker)?));
    }
    if existing.is_some() && accepted.is_none() {
        return Ok(None);
    }
    let sending = if accepted.is_none() {
        let sql = format!(
            "SELECT {INPUT_COLUMNS} FROM inputs
             WHERE chat=? AND member=? AND mode='start' AND disposition='sending'"
        );
        db.query_row(&sql, params![chat, member], input_row)
            .optional()?
            .transpose()?
    } else {
        None
    };
    let claim = accepted.or(sending.as_ref());
    let position = match existing {
        Some((position, _)) => position,
        None => {
            let position = db.query_row(
                "UPDATE chats SET position=position+1 WHERE id=? RETURNING position",
                [chat],
                |r| r.get(0),
            )?;
            db.execute(
                "INSERT INTO timeline(chat,position,member,turn) VALUES(?,?,?,?)",
                params![chat, position, member, turn],
            )?;
            position
        }
    };
    let count = db.execute(
        "UPDATE members SET state='resumable',coverage=max(coverage,CASE
           WHEN EXISTS(SELECT 1 FROM timeline t WHERE t.chat=?1 AND t.member<>?2
             AND t.position>max(members.coverage,?4) AND t.position<?3)
           THEN ?4 ELSE ?3 END)
         WHERE chat=?1 AND native=?2",
        params![
            chat,
            member,
            position,
            claim.and_then(|claim| claim.through).unwrap_or(0) as i64
        ],
    )?;
    ensure!(count == 1, "the conversation member is absent");
    let Some(claim) = claim else {
        return Ok(None);
    };
    let (Some(selection), Some(revision)) = (&claim.selection, claim.revision) else {
        return Ok(None);
    };
    let revision = i64::try_from(revision)?;
    let marker = selection.marker(
        revision,
        claim.coverage.unwrap_or(super::Coverage::Unavailable),
    )?;
    if accepted.is_none() {
        let fresh: bool = db.query_row(
            "SELECT accepted_revision<?2 FROM chats WHERE id=?1",
            params![chat, revision],
            |r| r.get(0),
        )?;
        return Ok(fresh.then_some(marker));
    }
    if db.execute(
        "UPDATE chats SET accepted_revision=?2 WHERE id=?1 AND accepted_revision<?2",
        params![chat, revision],
    )? == 0
    {
        return Ok(None);
    }
    db.execute(
        "UPDATE timeline SET switch=? WHERE member=? AND turn=?",
        params![marker.to_string(), member, turn],
    )?;
    Ok(Some(marker))
}

fn replayed_save(
    db: &Connection,
    chat: &str,
    request: &str,
    fingerprint: &str,
) -> Result<Option<SaveOutcome>> {
    let Some((recorded, revision)) = db
        .query_row(
            "SELECT fingerprint,revision FROM settings_requests WHERE chat=? AND request=?",
            params![chat, request],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
        )
        .optional()?
    else {
        return Ok(None);
    };
    let current = read_chat(db, chat)?.context("a recorded save has no conversation")?;
    Ok(Some(if recorded != fingerprint {
        SaveOutcome::RequestReused
    } else if current.revision == revision as u64 {
        SaveOutcome::Replayed(current)
    } else {
        SaveOutcome::Superseded(current)
    }))
}

fn now() -> i64 {
    crate::time::unix_seconds() as i64
}

fn read_chat(db: &Connection, id: &str) -> Result<Option<Chat>> {
    db.query_row(
        "SELECT id,cwd,revision,selection,switched,position,target FROM chats WHERE id=?",
        [id],
        |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, Option<String>>(3)?,
                row.get::<_, bool>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, Option<String>>(6)?,
            ))
        },
    )
    .optional()?
    .map(
        |(id, cwd, revision, selection, switched, position, target)| {
            Ok(Chat {
                id,
                cwd,
                revision: revision as u64,
                selection: selection
                    .filter(|_| switched)
                    .map(|selection| serde_json::from_str(&selection))
                    .transpose()
                    .context("stored chat selection is unreadable")?,
                switched,
                position: position as u64,
                target,
            })
        },
    )
    .transpose()
}

fn member_ids(db: &Connection, chat: &str) -> Result<Vec<String>> {
    let mut statement = db.prepare("SELECT native FROM members WHERE chat=?")?;
    let ids = statement
        .query_map([chat], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(ids)
}

fn harness(value: &str) -> Result<Harness> {
    Ok(match value {
        "codex" => Harness::Codex,
        "claude" => Harness::Claude,
        "antigravity" => Harness::Antigravity,
        other => bail!("unknown stored harness {other}"),
    })
}

fn member_row(row: &Row<'_>) -> rusqlite::Result<Result<Member>> {
    let (native, chat, stored_harness, model_provider, state, coverage) = (
        row.get::<_, String>(0)?,
        row.get::<_, String>(1)?,
        row.get::<_, String>(2)?,
        row.get::<_, Option<String>>(3)?,
        row.get::<_, String>(4)?,
        row.get::<_, i64>(5)?,
    );
    Ok((|| {
        Ok(Member {
            native,
            chat,
            harness: harness(&stored_harness)?,
            model_provider,
            state: match state.as_str() {
                "minted" => MemberState::Minted,
                "resumable" => MemberState::Resumable,
                other => bail!("unknown stored member state {other}"),
            },
            coverage: coverage as u64,
        })
    })())
}

fn timeline_row(row: &Row<'_>) -> rusqlite::Result<Result<TimelineTurn>> {
    let switch = row.get::<_, Option<String>>(3)?;
    let position = row.get::<_, i64>(0)? as u64;
    let member = row.get(1)?;
    let turn = row.get(2)?;
    Ok(switch
        .map(|raw| serde_json::from_str(&raw))
        .transpose()
        .context("stored switch marker is unreadable")
        .map(|switch| TimelineTurn {
            position,
            member,
            turn,
            switch,
        }))
}

const INPUT_COLUMNS: &str = "chat,producer,input,fingerprint,disposition,attempt,revision,member,provider,mode,turn,reason,coverage,retryable,access,account,selection,through";

fn input_row(row: &Row<'_>) -> rusqlite::Result<Result<InputRecord>> {
    let columns = (
        row.get::<_, String>(0)?,
        row.get::<_, String>(1)?,
        row.get::<_, String>(2)?,
        row.get::<_, String>(3)?,
        row.get::<_, String>(4)?,
        row.get::<_, i64>(5)?,
        row.get::<_, Option<i64>>(6)?,
        row.get::<_, Option<String>>(7)?,
        row.get::<_, Option<String>>(8)?,
        row.get::<_, Option<String>>(9)?,
        row.get::<_, Option<String>>(10)?,
        row.get::<_, Option<String>>(11)?,
        row.get::<_, Option<String>>(12)?,
        row.get::<_, bool>(13)?,
        row.get::<_, Option<String>>(14)?,
        row.get::<_, Option<String>>(15)?,
        row.get::<_, Option<String>>(16)?,
        row.get::<_, Option<i64>>(17)?,
    );
    let (
        chat,
        producer,
        input_id,
        fingerprint,
        disposition,
        attempt,
        revision,
        member,
        provider,
        mode,
        turn_id,
        reason,
        coverage,
        retryable,
        access,
        account,
        selection,
        through,
    ) = columns;
    Ok((|| {
        Ok(InputRecord {
            chat,
            producer,
            input_id,
            fingerprint,
            disposition: Disposition::parse(&disposition)?,
            attempt: u32::try_from(attempt).context("stored attempt is invalid")?,
            revision: revision.map(|revision| revision as u64),
            member,
            provider: provider.as_deref().map(harness).transpose()?,
            mode: match mode.as_deref() {
                None => None,
                Some("start") => Some(InputMode::Start),
                Some("steer") => Some(InputMode::Steer),
                Some(other) => bail!("unknown stored input mode {other}"),
            },
            turn_id,
            reason,
            coverage: coverage
                .map(|coverage| serde_json::from_str(&coverage))
                .transpose()
                .context("stored handoff coverage is unreadable")?,
            through: through.map(|through| through as u64),
            retryable,
            access,
            account,
            selection: selection
                .map(|selection| serde_json::from_str(&selection))
                .transpose()
                .context("stored claim selection is unreadable")?,
        })
    })())
}

fn read_input(
    db: &Connection,
    chat: &str,
    producer: &str,
    input: &str,
) -> Result<Option<InputRecord>> {
    db.query_row(
        &format!("SELECT {INPUT_COLUMNS} FROM inputs WHERE chat=? AND producer=? AND input=?"),
        params![chat, producer, input],
        input_row,
    )
    .optional()?
    .transpose()
}

fn write_input(db: &Connection, record: &InputRecord) -> Result<()> {
    ensure!(record.attempt >= 1, "input attempts start at one");
    let coverage = record
        .coverage
        .map(|value| serde_json::to_string(&value))
        .transpose()?;
    let selection = record
        .selection
        .as_ref()
        .map(serde_json::to_string)
        .transpose()?;
    let now = now();
    db.execute(
        "INSERT INTO inputs(chat,producer,input,fingerprint,disposition,attempt,revision,member,provider,mode,turn,reason,coverage,retryable,access,account,selection,through,created_at,updated_at)
         VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?15,?16,?17,?18,?19,?14,?14)
         ON CONFLICT(chat,producer,input) DO UPDATE SET fingerprint=?4,disposition=?5,attempt=?6,revision=?7,member=?8,
           provider=?9,mode=?10,turn=?11,reason=?12,coverage=?13,request=NULL,retryable=?15,access=?16,account=?17,selection=?18,through=?19,updated_at=?14",
        params![
            record.chat,
            record.producer,
            record.input_id,
            record.fingerprint,
            record.disposition.as_str(),
            i64::from(record.attempt),
            record.revision.map(|revision| revision as i64),
            record.member,
            record.provider.map(Harness::as_str),
            record.mode.map(InputMode::as_str),
            record.turn_id,
            record.reason,
            coverage,
            now,
            record.retryable,
            record.access,
            record.account,
            selection,
            record.through.map(|through| through as i64)
        ],
    )?;
    Ok(())
}

fn prune_inputs(db: &Connection) -> Result<()> {
    let now = now();
    db.execute(
        "DELETE FROM inputs WHERE disposition NOT IN ('claimed','sending','unknown') AND updated_at<?",
        [now - TERMINAL_RETENTION_SECONDS],
    )?;
    let total: i64 = db.query_row("SELECT count(*) FROM inputs", [], |row| row.get(0))?;
    if total >= MAX_INPUT_RECORDS {
        db.execute(
            "DELETE FROM inputs WHERE rowid IN (SELECT rowid FROM inputs
               WHERE disposition NOT IN ('claimed','sending','unknown') AND updated_at<?1
               ORDER BY updated_at LIMIT ?2)",
            params![
                now - MINIMUM_TERMINAL_RETENTION_SECONDS,
                total - MAX_INPUT_RECORDS + 1
            ],
        )?;
        let remaining: i64 = db.query_row("SELECT count(*) FROM inputs", [], |row| row.get(0))?;
        if remaining >= MAX_INPUT_RECORDS {
            return Err(StoreCapacity("retained conversation input receipts").into());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn selection(provider: Harness, model: &str) -> Selection {
        Selection {
            provider,
            model: model.into(),
            effort: None,
            route: None,
            service_tier: None,
            summary: None,
        }
    }

    fn save(chat: &str, request: &str, expected: u64, switched: bool) -> SaveRequest {
        let selection = selection(Harness::Claude, "opus");
        SaveRequest {
            chat: chat.into(),
            cwd: "/work".into(),
            origin: Harness::Codex,
            origin_model_provider: Some("openai".into()),
            request_id: request.into(),
            fingerprint: super::super::fingerprint(&json!({"e":expected,"s":selection})),
            expected_revision: expected,
            selection,
            target: Some("claude:claude".into()),
            switched,
        }
    }

    fn member(chat: &str, native: &str, harness: Harness) -> Member {
        Member {
            native: native.into(),
            chat: chat.into(),
            harness,
            model_provider: None,
            state: MemberState::Minted,
            coverage: 0,
        }
    }

    async fn coverage(store: &ChatStore, chat: &str, native: &str) -> u64 {
        let members = store.members(chat).await.unwrap();
        members
            .iter()
            .find(|member| member.native == native)
            .unwrap()
            .coverage
    }

    fn record(chat: &str, input: &str, disposition: Disposition) -> InputRecord {
        InputRecord {
            chat: chat.into(),
            producer: "operator".into(),
            input_id: input.into(),
            fingerprint: "f".into(),
            disposition,
            attempt: 1,
            revision: Some(1),
            member: None,
            provider: None,
            mode: None,
            turn_id: None,
            reason: None,
            coverage: None,
            through: None,
            retryable: false,
            access: None,
            account: None,
            selection: None,
        }
    }

    #[tokio::test]
    async fn saves_commit_once_replay_lost_acknowledgements_and_refuse_stale_revisions() {
        let directory = tempfile::tempdir().unwrap();
        let store = ChatStore::new(Some(directory.path()));
        let SaveOutcome::Saved(saved) = store
            .save_selection(save("c", "r1", 0, true))
            .await
            .unwrap()
        else {
            panic!("first save")
        };
        assert_eq!(saved.revision, 1);
        assert!(saved.switched);
        assert_eq!(store.switched_chat("c").as_deref(), Some("c"));
        assert!(
            !store.bound_to_origin("c"),
            "a target on another harness leaves the origin"
        );
        assert!(matches!(
            store.save_selection(save("c", "r1", 0, true)).await.unwrap(),
            SaveOutcome::Replayed(chat) if chat.revision == 1
        ));
        assert_eq!(
            store
                .save_selection(save("c", "r1", 5, true))
                .await
                .unwrap(),
            SaveOutcome::RequestReused
        );
        assert!(matches!(
            store.save_selection(save("c", "r2", 0, false)).await.unwrap(),
            SaveOutcome::Conflict(Some(chat)) if chat.revision == 1
        ));
        let SaveOutcome::Saved(second) = store
            .save_selection(save("c", "r2", 1, false))
            .await
            .unwrap()
        else {
            panic!("second save")
        };
        assert_eq!(second.revision, 2);
        assert!(second.switched, "a switched chat stays switched");
        assert!(matches!(
            store.save_selection(save("c", "r1", 0, true)).await.unwrap(),
            SaveOutcome::Superseded(chat) if chat.revision == 2
        ));
        assert!(matches!(
            store.replayed_save("c", "r2", &save("c", "r2", 1, false).fingerprint).await.unwrap(),
            Some(SaveOutcome::Replayed(chat)) if chat.revision == 2
        ));

        let reopened = ChatStore::new(Some(directory.path()));
        reopened.load().await.unwrap();
        assert_eq!(reopened.switched_chat("c").as_deref(), Some("c"));
        assert!(!reopened.bound_to_origin("c"));
        assert_eq!(reopened.chat("c").await.unwrap(), Some(second));
    }

    #[tokio::test]
    async fn an_unchanged_choice_never_masks_native_settings() {
        let store = ChatStore::new(None);
        store
            .save_selection(save("c", "no-op", 0, false))
            .await
            .unwrap();
        assert_eq!(store.chat("c").await.unwrap().unwrap().selection, None);
        assert!(store.native_settings_changed("c").await.unwrap());
        assert!(
            matches!(store.save_selection(save("c","later",1,true)).await.unwrap(), SaveOutcome::Conflict(Some(chat)) if chat.revision==2 && !chat.switched)
        );
    }

    #[tokio::test]
    async fn a_native_identity_belongs_to_one_chat_and_aliases_resolve_after_restart() {
        let directory = tempfile::tempdir().unwrap();
        let store = ChatStore::new(Some(directory.path()));
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        let member = member("c", "claude_x", Harness::Claude);
        store.add_member(member.clone()).await.unwrap();
        store.add_member(member.clone()).await.unwrap();
        store.save_selection(save("d", "r", 0, true)).await.unwrap();
        assert!(
            store
                .add_member(Member {
                    chat: "d".into(),
                    ..member
                })
                .await
                .is_err()
        );
        assert_eq!(store.switched_chat("claude_x").as_deref(), Some("c"));
        assert!(store.is_secondary_member("claude_x"));
        assert!(!store.is_secondary_member("c"));
        let reopened = ChatStore::new(Some(directory.path()));
        reopened.load().await.unwrap();
        assert_eq!(reopened.switched_chat("claude_x").as_deref(), Some("c"));
        assert_eq!(reopened.members("c").await.unwrap().len(), 2);
    }

    #[tokio::test]
    async fn reopening_an_earlier_claim_keeps_its_identity_and_unknown_coverage() {
        let directory = tempfile::tempdir().unwrap();
        {
            let path = directory.path().join("chats");
            let db = open(Some(&path)).unwrap();
            write_input(&db, &record("chat", "run", Disposition::Sending)).unwrap();
            db.execute("ALTER TABLE inputs DROP COLUMN coverage", [])
                .unwrap();
        }
        let store = ChatStore::new(Some(directory.path()));
        let claims = store.unresolved_inputs().await.unwrap();
        assert_eq!(claims.len(), 1);
        assert_eq!(claims[0].input_id, "run");
        assert_eq!(claims[0].disposition, Disposition::Sending);
        assert_eq!(claims[0].coverage, None);
    }

    #[tokio::test]
    async fn claims_are_idempotent_bounded_and_survive_reopen() {
        let directory = tempfile::tempdir().unwrap();
        let store = ChatStore::new(Some(directory.path()));
        let ClaimOutcome::Claimed(mut claimed) = store
            .claim(record("c", "run-1", Disposition::Claimed))
            .await
            .unwrap()
        else {
            panic!("claim")
        };
        assert!(matches!(
            store.claim(record("c", "run-1", Disposition::Claimed)).await.unwrap(),
            ClaimOutcome::Existing(existing) if existing.disposition == Disposition::Claimed
        ));
        assert!(store.holds_order("c", None).await.unwrap());
        assert!(
            !store
                .holds_order("c", Some(("operator", "run-1")))
                .await
                .unwrap()
        );
        assert_eq!(store.unresolved_inputs().await.unwrap().len(), 1);
        claimed.disposition = Disposition::Accepted;
        claimed.turn_id = Some("turn".into());
        store.update_input(&claimed).await.unwrap();
        let reopened = ChatStore::new(Some(directory.path()));
        let read = reopened
            .input("c", "operator", "run-1")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(read.disposition, Disposition::Accepted);
        assert_eq!(read.turn_id.as_deref(), Some("turn"));
        assert!(reopened.unresolved_inputs().await.unwrap().is_empty());
        for index in 0..MAX_OUTSTANDING_PER_CHAT {
            store
                .claim(record("busy", &format!("i{index}"), Disposition::Claimed))
                .await
                .unwrap();
        }
        let overflow = store
            .claim(record("busy", "overflow", Disposition::Claimed))
            .await
            .err()
            .unwrap();
        assert!(overflow.downcast_ref::<StoreCapacity>().is_some());
    }

    #[tokio::test]
    async fn carried_history_is_capped_and_an_evicted_member_starts_over() {
        let store = ChatStore::new(None);
        for (chat, native) in [("a", "gemini-a"), ("b", "gemini-b")] {
            store
                .save_selection(save(chat, "r", 0, true))
                .await
                .unwrap();
            store
                .add_member(Member {
                    state: MemberState::Resumable,
                    coverage: 3,
                    ..member(chat, native, Harness::Antigravity)
                })
                .await
                .unwrap();
            store.carry(chat, native, chat.repeat(10)).await.unwrap();
        }
        assert_eq!(
            store.carried_text("gemini-a").await.unwrap().as_deref(),
            Some("aaaaaaaaaa")
        );
        store
            .run(|db| carry(db, "b", "gemini-b", &"b".repeat(30), 20))
            .await
            .unwrap();
        assert_eq!(store.carried_text("gemini-a").await.unwrap(), None);
        assert_eq!(
            store.carried_text("gemini-b").await.unwrap(),
            Some("b".repeat(30))
        );
        let coverage = async |chat| store.members(chat).await.unwrap().last().unwrap().coverage;
        assert_eq!((coverage("a").await, coverage("b").await), (0, 3));
        store.cover("gemini-a", 5).await.unwrap();
        store.cover("gemini-a", 2).await.unwrap();
        assert_eq!(coverage("a").await, 5);
        store.forget("b").await.unwrap();
        assert_eq!(store.carried_text("gemini-b").await.unwrap(), None);
    }

    #[tokio::test]
    async fn carrying_turns_stop_at_the_newest_turn_that_carried_nothing() {
        use super::super::Coverage;
        let store = ChatStore::new(None);
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        for (turn, coverage, attempt) in [
            ("t1", Coverage::Complete, 1),
            ("t2", Coverage::Native, 1),
            ("t3", Coverage::Partial, 2),
            ("t4", Coverage::Complete, 1),
        ] {
            let mut start = record("c", turn, Disposition::Accepted);
            start.member = Some("c".into());
            start.mode = Some(InputMode::Start);
            start.turn_id = Some(turn.into());
            start.coverage = Some(coverage);
            start.attempt = attempt;
            store.update_input(&start).await.unwrap();
        }
        assert_eq!(
            store.seen("c", "c", None).await.unwrap().carrying,
            [("t4", 3), ("t3#2", 2)].map(|(client_id, previous_position)| CarryingTurn {
                client_id: client_id.into(),
                previous_position,
            })
        );
        assert_eq!(store.seen("c", "c", Some(2)).await.unwrap().through, 2);
        assert_eq!(
            store.seen("c", "other", None).await.unwrap(),
            Seen {
                through: 0,
                carrying: Vec::new()
            }
        );
    }

    #[tokio::test]
    async fn a_turn_a_model_starts_itself_never_covers_what_it_missed() {
        use super::super::Coverage;
        let store = ChatStore::new(None);
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        store
            .add_member(member("c", "other", Harness::Claude))
            .await
            .unwrap();
        let coverage = || coverage(&store, "c", "c");
        store.observe_turn("c", "c", "t1").await.unwrap();
        store.observe_turn("c", "c", "wake1").await.unwrap();
        assert_eq!(coverage().await, 2);
        store.observe_turn("c", "other", "t3").await.unwrap();
        store.observe_turn("c", "c", "wake2").await.unwrap();
        assert_eq!(coverage().await, 2);
        store.observe_turn("c", "c", "t5").await.unwrap();
        assert_eq!(coverage().await, 2);
        let mut start = record("c", "i5", Disposition::Accepted);
        start.member = Some("c".into());
        start.mode = Some(InputMode::Start);
        start.turn_id = Some("t5".into());
        start.coverage = Some(Coverage::Complete);
        start.through = Some(4);
        store.update_input(&start).await.unwrap();
        assert_eq!(coverage().await, 5);
        store.observe_turn("c", "c", "wake3").await.unwrap();
        assert_eq!(coverage().await, 6);
        assert_eq!(
            store.seen("c", "c", None).await.unwrap().carrying,
            [CarryingTurn {
                client_id: "i5".into(),
                previous_position: 2,
            }]
        );
    }

    #[tokio::test]
    async fn a_turn_that_lands_after_the_handoff_was_read_is_never_covered() {
        use super::super::Coverage;
        let store = ChatStore::new(None);
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        store
            .add_member(member("c", "other", Harness::Codex))
            .await
            .unwrap();
        let coverage = || coverage(&store, "c", "other");
        let start = |input: &str, through| {
            let mut start = record("c", input, Disposition::Accepted);
            start.member = Some("other".into());
            start.mode = Some(InputMode::Start);
            start.turn_id = Some(format!("turn-{input}"));
            start.coverage = Some(Coverage::Complete);
            start.through = Some(through);
            start
        };
        store.observe_turn("c", "c", "t1").await.unwrap();
        store.observe_turn("c", "c", "late").await.unwrap();
        store.update_input(&start("i3", 1)).await.unwrap();
        assert_eq!(coverage().await, 1);
        assert_eq!(store.seen("c", "other", None).await.unwrap().through, 1);
        store.update_input(&start("i4", 3)).await.unwrap();
        assert_eq!(coverage().await, 4);
        assert_eq!(store.seen("c", "other", None).await.unwrap().through, 4);
    }

    #[tokio::test]
    async fn the_timeline_orders_turns_once_and_marks_only_the_first_turn_after_a_change() {
        let directory = tempfile::tempdir().unwrap();
        let store = ChatStore::new(Some(directory.path()));
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        let mut start = record("c", "i", Disposition::Sending);
        start.member = Some("c".into());
        start.mode = Some(InputMode::Start);
        start.selection = Some(selection(Harness::Codex, "model"));
        start.coverage = Some(super::super::Coverage::Complete);
        store.claim(start.clone()).await.unwrap();
        drop(store);
        let store = ChatStore::new(Some(directory.path()));
        store.load().await.unwrap();
        let mut start = store.unresolved_inputs().await.unwrap().pop().unwrap();
        let marker = store.observe_turn("c", "c", "t1").await.unwrap().unwrap();
        assert_eq!(marker["coverage"], "complete");
        assert!(store.observe_turn("c", "c", "t1").await.unwrap().is_none());
        start.turn_id = Some("t1".into());
        start.disposition = Disposition::Accepted;
        store.update_input(&start).await.unwrap();
        assert_eq!(
            store.observe_turn("c", "c", "t1").await.unwrap(),
            Some(marker.clone())
        );
        start.input_id = "second".into();
        start.turn_id = Some("t2".into());
        store.update_input(&start).await.unwrap();
        let newest = store.timeline("c", None, None, 10, true).await.unwrap();
        assert_eq!(
            newest
                .iter()
                .map(|turn| turn.turn.as_str())
                .collect::<Vec<_>>(),
            ["t2", "t1"]
        );
        assert_eq!(newest[0].switch, None);
        assert_eq!(newest[1].switch, Some(marker));
        assert_eq!(
            store
                .timeline("c", Some(2), None, 10, true)
                .await
                .unwrap()
                .len(),
            1
        );
        assert_eq!(store.turn("c", "t2").await.unwrap()[0].member, "c");
        store.forget("c").await.unwrap();
        assert!(store.switched_chat("c").is_none());
        assert!(
            store
                .timeline("c", None, None, 10, true)
                .await
                .unwrap()
                .is_empty()
        );
    }

    #[tokio::test]
    async fn a_fork_marks_only_a_model_its_kept_turns_did_not_use() {
        let store = ChatStore::new(None);
        store
            .save_selection(save("c", "r1", 0, true))
            .await
            .unwrap();
        let start = |chat: &str, input: &str, turn: &str, revision| InputRecord {
            member: Some(chat.into()),
            mode: Some(InputMode::Start),
            turn_id: Some(turn.into()),
            revision: Some(revision),
            coverage: Some(super::super::Coverage::Complete),
            selection: Some(selection(Harness::Claude, "opus")),
            ..record(chat, input, Disposition::Accepted)
        };
        store
            .update_input(&start("c", "i1", "t1", 1))
            .await
            .unwrap();
        store
            .update_input(&start("c", "i2", "t2", 1))
            .await
            .unwrap();
        store
            .save_selection(save("c", "r2", 1, true))
            .await
            .unwrap();
        let fork = |source: &str, id: &str, position, revision| ForkRequest {
            source: source.into(),
            id: id.into(),
            cwd: "/work".into(),
            selection: selection(Harness::Claude, "opus"),
            target: Some("claude:claude".into()),
            revision,
            members: vec![ForkedMember {
                source: source.into(),
                native: id.into(),
                harness: Harness::Codex,
                model_provider: Some("openai".into()),
                coverage: position,
            }],
            fork: Fork {
                position,
                note: format!("a fork of {source}"),
                inside_turn: false,
            },
        };
        store.fork(fork("c", "older", 1, None)).await.unwrap();
        store.fork(fork("c", "latest", 2, Some(2))).await.unwrap();
        store.fork(fork("older", "again", 1, None)).await.unwrap();
        store
            .update_input(&start("c", "i3", "t3", 2))
            .await
            .unwrap();
        store.fork(fork("c", "during", 2, Some(2))).await.unwrap();
        store.forget("older").await.unwrap();
        assert_eq!(store.forked("older").await.unwrap(), None);
        for (chat, revision, kept, marked) in [
            ("again", 1, 1, false),
            ("latest", 2, 2, true),
            ("during", 2, 2, true),
        ] {
            assert_eq!(store.chat(chat).await.unwrap().unwrap().revision, revision);
            store
                .update_input(&start(chat, "next", "t9", revision))
                .await
                .unwrap();
            let rows = store.timeline(chat, None, None, 10, false).await.unwrap();
            assert_eq!(rows.len(), kept + 1);
            assert!(rows.iter().all(|row| row.member == chat));
            assert!(rows[0].switch.is_some());
            assert_eq!(rows[kept].switch.is_some(), marked, "{chat}");
        }
        assert_eq!(
            store
                .timeline("c", None, None, 10, false)
                .await
                .unwrap()
                .len(),
            3
        );
    }

    #[tokio::test]
    async fn unused_members_are_discardable_only_before_the_first_turn_and_without_a_live_claim() {
        let store = ChatStore::new(None);
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        for native in ["rejected", "uncertain", "accepted"] {
            store
                .add_member(Member {
                    native: native.into(),
                    chat: "c".into(),
                    harness: Harness::Codex,
                    model_provider: Some("codex:other".into()),
                    state: MemberState::Minted,
                    coverage: 0,
                })
                .await
                .unwrap();
            let mut input = record("c", native, Disposition::Sending);
            input.member = Some(native.into());
            input.mode = Some(InputMode::Start);
            store.claim(input.clone()).await.unwrap();
            assert!(!store.discard_unstarted("c", native).await.unwrap());
            match native {
                "accepted" => {
                    input.disposition = Disposition::Accepted;
                    input.turn_id = Some("t".into());
                }
                "uncertain" => {
                    input.disposition = Disposition::Unknown;
                    input.reason = Some(EVIDENCE_UNAVAILABLE.into());
                }
                _ => input.disposition = Disposition::NotStarted,
            }
            store.update_input(&input).await.unwrap();
        }
        store
            .keep_access_override("c", "rejected", &json!({}))
            .await
            .unwrap();
        assert!(store.discard_unstarted("c", "rejected").await.unwrap());
        assert_eq!(store.switched_chat("rejected"), None);
        assert!(store.access_override("rejected").await.unwrap().is_none());
        assert!(!store.discard_unstarted("c", "uncertain").await.unwrap());
        assert_eq!(
            store.input_hold("c").await.unwrap().unwrap().input_id,
            "uncertain"
        );
        store
            .run(|db| {
                db.execute("DELETE FROM inputs WHERE disposition='accepted'", [])?;
                Ok(())
            })
            .await
            .unwrap();
        assert!(!store.discard_unstarted("c", "accepted").await.unwrap());
        assert!(!store.discard_unstarted("c", "c").await.unwrap());
        assert_eq!(
            store.unused_codex_members().await.unwrap(),
            vec![("c".into(), "uncertain".into())]
        );
    }

    #[tokio::test]
    async fn claims_keep_their_frozen_selection_and_read_only_restores_stay_first() {
        let store = ChatStore::new(None);
        let mut claim = record("c", "i1", Disposition::Accepted);
        claim.member = Some("c".into());
        claim.mode = Some(InputMode::Start);
        claim.turn_id = Some("t1".into());
        claim.access = Some("read-only".into());
        claim.coverage = Some(super::super::Coverage::Complete);
        claim.selection = Some(Selection {
            effort: Some("high".into()),
            ..selection(Harness::Codex, "gpt-a")
        });
        store.claim(claim.clone()).await.unwrap();
        assert_eq!(store.turn_input("c", "t1").await.unwrap(), Some(claim));
        assert!(store.read_only_member("c", "c").await.unwrap());
        assert!(!store.read_only_member("c", "other").await.unwrap());

        let original =
            json!({"approvalPolicy":"on-request","sandboxPolicy":{"type":"workspaceWrite"}});
        store
            .keep_access_override("c", "c", &original)
            .await
            .unwrap();
        store
            .keep_access_override("c", "c", &json!({"approvalPolicy":"never"}))
            .await
            .unwrap();
        assert_eq!(store.access_override("c").await.unwrap(), Some(original));
        store.clear_access_override("c").await.unwrap();
        assert_eq!(store.access_override("c").await.unwrap(), None);
        store
            .keep_access_override("c", "c", &json!({}))
            .await
            .unwrap();
        store.forget("c").await.unwrap();
        assert_eq!(store.access_override("c").await.unwrap(), None);
        assert!(!store.read_only_member("c", "c").await.unwrap());
    }
}
