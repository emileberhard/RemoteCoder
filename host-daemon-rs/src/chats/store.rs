use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

use anyhow::{Context, Result, bail, ensure};
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior, params};
use serde_json::Value;

use super::{
    Chat, Disposition, Harness, InputMode, InputRecord, Member, MemberState, Selection,
    TimelineTurn,
};
use crate::storage::private_state::ensure_private_directory;

pub(crate) const MAX_OUTSTANDING_PER_CHAT: i64 = 64;
pub(crate) const MAX_OUTSTANDING: i64 = 4096;
pub(crate) const MAX_MEMBERS_PER_CHAT: i64 = 16;
pub(crate) const MAX_SWITCHED_CHATS: i64 = 8192;
const MAX_INPUT_RECORDS: i64 = 200_000;
const TERMINAL_RETENTION_SECONDS: i64 = 30 * 24 * 60 * 60;
const MINIMUM_TERMINAL_RETENTION_SECONDS: i64 = 7 * 24 * 60 * 60;
const SETTINGS_REQUESTS_PER_CHAT: i64 = 64;
const MAX_PAGE_COUNT: i64 = 65_536;
pub(crate) const INACTIVE_UNKNOWN: &str = "inactiveUnknown";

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
    switched: HashSet<String>,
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
            let mut switched = db.prepare("SELECT id FROM chats WHERE switched=1")?;
            for id in switched.query_map([], |row| row.get::<_, String>(0))? {
                let id = id?;
                if diverged(db, &id)? {
                    loaded.diverged.insert(id.clone());
                }
                loaded.switched.insert(id);
            }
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
        let index = self.index.read().expect("chat index poisoned");
        index
            .members
            .get(thread)
            .cloned()
            .or_else(|| index.switched.contains(thread).then(|| thread.to_owned()))
    }

    pub(crate) fn bound_to_origin(&self, chat: &str) -> bool {
        let index = self.index.read().expect("chat index poisoned");
        !index.diverged.contains(chat)
            && !index
                .members
                .iter()
                .any(|(native, owner)| owner == chat && native != chat)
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
            if switched && !current.as_ref().is_some_and(|chat| chat.switched) {
                let count: i64 =
                    tx.query_row("SELECT count(*) FROM chats WHERE switched=1", [], |row| {
                        row.get(0)
                    })?;
                if count >= MAX_SWITCHED_CHATS {
                    return Err(StoreCapacity("switched conversations").into());
                }
            }
            let now = now();
            let selection = serde_json::to_string(&request.selection)?;
            tx.execute(
                "INSERT INTO chats(id,cwd,revision,selection,target,switched,position,accepted_revision,created_at,updated_at)
                 VALUES(?1,?2,?3,?4,?7,?5,0,0,?6,?6)
                 ON CONFLICT(id) DO UPDATE SET revision=?3,selection=?4,target=coalesce(?7,target),switched=?5,updated_at=?6",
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
                index.switched.insert(request.chat.clone());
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
                index
                    .write()
                    .expect("chat index poisoned")
                    .members
                    .insert(member.native, member.chat);
            }
            Ok(())
        })
        .await
    }

    pub(crate) async fn update_member(
        &self,
        native: &str,
        state: MemberState,
        model_provider: Option<String>,
    ) -> Result<()> {
        let native = native.to_owned();
        self.run(move |db| {
            db.execute(
                "UPDATE members SET state=?2,model_provider=coalesce(?3,model_provider) WHERE native=?1",
                params![native, state.as_str(), model_provider],
            )?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn advance_coverage(&self, native: &str, position: u64) -> Result<()> {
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
                "SELECT coalesce(sum(chat=?1),0),count(*) FROM inputs WHERE disposition IN ('claimed','sending','unknown')",
                [&record.chat],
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
        self.run(move |db| write_input(db, &record)).await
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

    pub(crate) async fn unresolved_inputs(&self) -> Result<Vec<InputRecord>> {
        self.run(|db| {
            let mut statement = db.prepare(&format!(
                "SELECT {INPUT_COLUMNS} FROM inputs WHERE disposition IN ('claimed','sending','unknown') ORDER BY created_at,rowid"
            ))?;
            let rows = statement
                .query_map([], input_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows.into_iter().collect()
        })
        .await
    }

    pub(crate) async fn index_turn(
        &self,
        chat: &str,
        member: &str,
        turn: &str,
        status: Option<&str>,
        started_at: Option<i64>,
    ) -> Result<u64> {
        let (chat, member, turn, status) = (
            chat.to_owned(),
            member.to_owned(),
            turn.to_owned(),
            status.map(str::to_owned),
        );
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if let Some(position) = tx
                .query_row(
                    "SELECT position FROM timeline WHERE member=? AND turn=?",
                    params![member, turn],
                    |row| row.get::<_, i64>(0),
                )
                .optional()?
            {
                return Ok(position as u64);
            }
            let position: i64 = tx
                .query_row(
                    "UPDATE chats SET position=position+1 WHERE id=? RETURNING position",
                    [&chat],
                    |row| row.get(0),
                )
                .optional()?
                .context("the conversation is not recorded")?;
            tx.execute(
                "INSERT INTO timeline(chat,position,member,turn,status,started_at) VALUES(?,?,?,?,?,?)",
                params![chat, position, member, turn, status, started_at],
            )?;
            tx.commit()?;
            Ok(position as u64)
        })
        .await
    }

    pub(crate) async fn mark_switch(
        &self,
        chat: &str,
        member: &str,
        turn: &str,
        revision: u64,
        marker: Value,
    ) -> Result<bool> {
        let (chat, member, turn) = (chat.to_owned(), member.to_owned(), turn.to_owned());
        self.run(move |db| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let accepted: i64 = tx.query_row(
                "SELECT accepted_revision FROM chats WHERE id=?",
                [&chat],
                |row| row.get(0),
            )?;
            if accepted as u64 >= revision {
                return Ok(false);
            }
            tx.execute(
                "UPDATE chats SET accepted_revision=? WHERE id=?",
                params![revision as i64, chat],
            )?;
            tx.execute(
                "UPDATE timeline SET switch=? WHERE member=? AND turn=?",
                params![marker.to_string(), member, turn],
            )?;
            tx.commit()?;
            Ok(true)
        })
        .await
    }

    pub(crate) async fn set_turn_status(
        &self,
        member: &str,
        turn: &str,
        status: &str,
        completed_at: Option<i64>,
    ) -> Result<()> {
        let (member, turn, status) = (member.to_owned(), turn.to_owned(), status.to_owned());
        self.run(move |db| {
            db.execute(
                "UPDATE timeline SET status=?3,completed_at=coalesce(?4,completed_at) WHERE member=?1 AND turn=?2",
                params![member, turn, status, completed_at],
            )?;
            Ok(())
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
                "SELECT position,member,turn,status,started_at,completed_at,switch FROM timeline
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
                "SELECT position,member,turn,status,started_at,completed_at,switch FROM timeline WHERE chat=? AND turn=?",
            )?;
            let rows = statement
                .query_map(params![chat, turn], timeline_row)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows.into_iter().collect()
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
            ] {
                tx.execute(&format!("DELETE FROM {table} WHERE chat=?"), [&chat])?;
            }
            tx.execute("DELETE FROM members WHERE chat=?", [&chat])?;
            tx.execute("DELETE FROM chats WHERE id=?", [&chat])?;
            tx.commit()?;
            let mut index = index.write().expect("chat index poisoned");
            index.switched.remove(&chat);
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
           retryable INTEGER NOT NULL DEFAULT 0, access TEXT, account TEXT, selection TEXT,
           created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
           PRIMARY KEY(chat,producer,input));
         CREATE INDEX IF NOT EXISTS inputs_unresolved ON inputs(disposition,chat);
         CREATE INDEX IF NOT EXISTS inputs_turn ON inputs(chat,turn);
         CREATE TABLE IF NOT EXISTS timeline(
           chat TEXT NOT NULL, position INTEGER NOT NULL, member TEXT NOT NULL, turn TEXT NOT NULL,
           status TEXT, started_at INTEGER, completed_at INTEGER, switch TEXT,
           PRIMARY KEY(chat,position), UNIQUE(member,turn));
         CREATE INDEX IF NOT EXISTS timeline_turn ON timeline(chat,turn);
         CREATE TABLE IF NOT EXISTS access_overrides(
           native TEXT PRIMARY KEY, chat TEXT NOT NULL, restore TEXT NOT NULL, at INTEGER NOT NULL);"
    ))?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let has_selection: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('inputs') WHERE name='selection')",
        [],
        |row| row.get(0),
    )?;
    if !has_selection {
        tx.execute("ALTER TABLE inputs ADD COLUMN selection TEXT", [])?;
    }
    tx.commit()?;
    Ok(db)
}

fn diverged(db: &Connection, chat: &str) -> Result<bool> {
    let pair = db
        .query_row(
            "SELECT chats.target,members.model_provider FROM chats LEFT JOIN members ON members.native=chats.id WHERE chats.id=?",
            [chat],
            |row| Ok((row.get::<_, Option<String>>(0)?, row.get::<_, Option<String>>(1)?)),
        )
        .optional()?;
    Ok(match pair {
        Some((Some(target), origin)) => origin.as_deref() != Some(target.as_str()),
        _ => false,
    })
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
    let (position, member, turn, status, started_at, completed_at, switch) = (
        row.get::<_, i64>(0)?,
        row.get::<_, String>(1)?,
        row.get::<_, String>(2)?,
        row.get::<_, Option<String>>(3)?,
        row.get::<_, Option<i64>>(4)?,
        row.get::<_, Option<i64>>(5)?,
        row.get::<_, Option<String>>(6)?,
    );
    Ok((|| {
        Ok(TimelineTurn {
            position: position as u64,
            member,
            turn,
            status,
            started_at,
            completed_at,
            switch: switch
                .map(|switch| serde_json::from_str(&switch))
                .transpose()
                .context("stored switch marker is unreadable")?,
        })
    })())
}

const INPUT_COLUMNS: &str = "chat,producer,input,fingerprint,disposition,attempt,revision,member,provider,mode,turn,reason,request,retryable,access,account,selection";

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
        request,
        retryable,
        access,
        account,
        selection,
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
            request: request
                .map(|request| serde_json::from_str(&request))
                .transpose()
                .context("stored input request is unreadable")?,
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
    let request = if record.disposition.holds_order() {
        record
            .request
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?
    } else {
        None
    };
    let selection = record
        .selection
        .as_ref()
        .map(serde_json::to_string)
        .transpose()?;
    let now = now();
    db.execute(
        "INSERT INTO inputs(chat,producer,input,fingerprint,disposition,attempt,revision,member,provider,mode,turn,reason,request,retryable,access,account,selection,created_at,updated_at)
         VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?15,?16,?17,?18,?14,?14)
         ON CONFLICT(chat,producer,input) DO UPDATE SET fingerprint=?4,disposition=?5,attempt=?6,revision=?7,member=?8,
           provider=?9,mode=?10,turn=?11,reason=?12,request=?13,retryable=?15,access=?16,account=?17,selection=?18,updated_at=?14",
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
            request,
            now,
            record.retryable,
            record.access,
            record.account,
            selection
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
            request: Some(json!({"input":[]})),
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
    async fn a_native_identity_belongs_to_one_chat_and_aliases_resolve_after_restart() {
        let directory = tempfile::tempdir().unwrap();
        let store = ChatStore::new(Some(directory.path()));
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        let member = Member {
            native: "claude_x".into(),
            chat: "c".into(),
            harness: Harness::Claude,
            model_provider: None,
            state: MemberState::Minted,
            coverage: 0,
        };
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
    async fn reopening_an_earlier_claim_keeps_its_identity_and_unknown_selection() {
        let directory = tempfile::tempdir().unwrap();
        {
            let path = directory.path().join("chats");
            let db = open(Some(&path)).unwrap();
            write_input(&db, &record("chat", "run", Disposition::Sending)).unwrap();
            db.execute("ALTER TABLE inputs DROP COLUMN selection", [])
                .unwrap();
        }
        let store = ChatStore::new(Some(directory.path()));
        let claims = store.unresolved_inputs().await.unwrap();
        assert_eq!(claims.len(), 1);
        assert_eq!(claims[0].input_id, "run");
        assert_eq!(claims[0].disposition, Disposition::Sending);
        assert_eq!(claims[0].selection, None);
    }

    #[tokio::test]
    async fn claims_are_idempotent_bounded_and_survive_reopen_without_payload_once_final() {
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
        assert_eq!(read.request, None);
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
    async fn the_timeline_orders_turns_once_and_marks_only_the_first_turn_after_a_change() {
        let store = ChatStore::new(None);
        store.save_selection(save("c", "r", 0, true)).await.unwrap();
        let first = store
            .index_turn("c", "c", "t1", Some("inProgress"), Some(1))
            .await
            .unwrap();
        assert_eq!(
            store.index_turn("c", "c", "t1", None, None).await.unwrap(),
            first
        );
        let second = store
            .index_turn("c", "claude_x", "t2", None, None)
            .await
            .unwrap();
        assert_eq!((first, second), (1, 2));
        assert!(
            store
                .mark_switch("c", "claude_x", "t2", 1, json!({"revision":1}))
                .await
                .unwrap()
        );
        assert!(
            !store
                .mark_switch("c", "c", "t1", 1, json!({"revision":1}))
                .await
                .unwrap()
        );
        store
            .set_turn_status("c", "t1", "completed", Some(9))
            .await
            .unwrap();
        let newest = store.timeline("c", None, None, 10, true).await.unwrap();
        assert_eq!(
            newest
                .iter()
                .map(|turn| turn.turn.as_str())
                .collect::<Vec<_>>(),
            ["t2", "t1"]
        );
        assert_eq!(newest[0].switch, Some(json!({"revision":1})));
        assert_eq!(newest[1].status.as_deref(), Some("completed"));
        assert_eq!(
            store
                .timeline("c", Some(2), None, 10, true)
                .await
                .unwrap()
                .len(),
            1
        );
        assert_eq!(store.turn("c", "t2").await.unwrap()[0].member, "claude_x");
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
    async fn claims_keep_their_frozen_selection_and_read_only_restores_stay_first() {
        let store = ChatStore::new(None);
        let mut claim = record("c", "i1", Disposition::Accepted);
        claim.member = Some("c".into());
        claim.mode = Some(InputMode::Start);
        claim.turn_id = Some("t1".into());
        claim.access = Some("read-only".into());
        claim.request = None;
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
