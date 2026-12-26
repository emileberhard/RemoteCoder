use std::collections::{BTreeMap, HashMap};
use std::path::Path;

use anyhow::{Context, Result};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};

use super::content::Content;
use super::patch::{Comparison, Lines};
use crate::turns::TurnKey;

const MAXIMUM_CONTENT_BYTES: i64 = 256 * 1024 * 1024;
const MAXIMUM_TURNS: i64 = 10_000;
const TURNS_KEPT: i64 = MAXIMUM_TURNS / 10 * 9;
const MAXIMUM_LISTED_FILES: usize = 256;
const MAXIMUM_COUNTED: usize = 8192;
const MAXIMUM_REVIEWED_FILES: usize = 2000;
const MAXIMUM_FILE_PATCH_BYTES: usize = 256 * 1024;
const MAXIMUM_PATCH_BYTES: usize = 4 * 1024 * 1024;
const MAXIMUM_CHAIN_ROWS: i64 = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) enum Key {
    Absent,
    Text(blake3::Hash),
    Binary(blake3::Hash),
    Unread(blake3::Hash),
}

impl Key {
    fn of(content: &Content) -> Self {
        match content {
            Content::Absent => Self::Absent,
            Content::Text(bytes) => Self::Text(blake3::hash(bytes)),
            Content::Binary(hash) => Self::Binary(*hash),
            Content::Unread(hash) => Self::Unread(*hash),
        }
    }

    fn stored(self) -> Option<Vec<u8>> {
        let (kind, hash) = match self {
            Self::Absent => return None,
            Self::Text(hash) => (b't', hash),
            Self::Binary(hash) => (b'b', hash),
            Self::Unread(hash) => (b'u', hash),
        };
        Some([&[kind], hash.as_bytes().as_slice()].concat())
    }

    pub(super) fn restored(stored: Option<Vec<u8>>) -> Result<Self> {
        let Some(stored) = stored else {
            return Ok(Self::Absent);
        };
        let (kind, hash) = stored.split_first().context("empty content identity")?;
        let hash = blake3::Hash::from_slice(hash)?;
        match kind {
            b't' => Ok(Self::Text(hash)),
            b'b' => Ok(Self::Binary(hash)),
            b'u' => Ok(Self::Unread(hash)),
            _ => anyhow::bail!("unknown content identity"),
        }
    }
}

pub(super) struct Row {
    pub(super) at_ms: i64,
    pub(super) checkout: String,
    pub(super) path: String,
    pub(super) before: Content,
    pub(super) after: Content,
    pub(super) credits: Vec<TurnKey>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Kind {
    Added,
    Edited,
    Deleted,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct File {
    pub(crate) path: String,
    pub(crate) checkout: usize,
    pub(crate) kind: Kind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) lines: Option<Lines>,
    pub(crate) has_patch: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TurnEdits {
    pub(crate) turn_id: String,
    pub(crate) revision: i64,
    pub(crate) complete: bool,
    pub(crate) checkouts: Vec<String>,
    pub(crate) files: Vec<File>,
    pub(crate) unlisted_files: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) unlisted_lines: Option<Lines>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Review {
    pub(crate) complete: bool,
    pub(crate) checkouts: Vec<String>,
    pub(crate) files: Vec<ReviewedFile>,
    pub(crate) unlisted_files: usize,
    pub(crate) captured_at_ms: i64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ReviewedFile {
    #[serde(flatten)]
    pub(crate) file: File,
    pub(crate) patch: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) omitted: Option<Omission>,
    pub(crate) replaced_invalid_utf8: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Omission {
    TooLarge,
    ReviewFull,
    Expired,
}

struct Edited {
    checkout: usize,
    path: String,
    chains: Vec<(Key, Key)>,
}

enum Count {
    Lines(Lines),
    Binary,
    Unknown,
}

impl Edited {
    fn kind(&self) -> Kind {
        if self
            .chains
            .last()
            .is_some_and(|(_, after)| *after == Key::Absent)
        {
            Kind::Deleted
        } else if self
            .chains
            .first()
            .is_some_and(|(before, _)| *before == Key::Absent)
        {
            Kind::Added
        } else {
            Kind::Edited
        }
    }

    fn file(&self, count: &Count) -> File {
        File {
            path: self.path.clone(),
            checkout: self.checkout,
            kind: self.kind(),
            lines: match count {
                Count::Lines(lines) => Some(*lines),
                Count::Binary | Count::Unknown => None,
            },
            has_patch: matches!(count, Count::Lines(_)),
        }
    }
}

fn joined(
    rows: impl Iterator<Item = Result<(String, String, Key, Key)>>,
) -> Result<(Vec<String>, Vec<Edited>)> {
    let mut files: BTreeMap<(String, String), Vec<(Key, Key)>> = BTreeMap::new();
    for row in rows {
        let (checkout, path, before, after) = row?;
        let chains = files.entry((checkout, path)).or_default();
        match chains.last_mut() {
            Some((_, end)) if *end == before => *end = after,
            _ => chains.push((before, after)),
        }
    }
    let mut checkouts: Vec<String> = Vec::new();
    let mut edited = Vec::new();
    for ((checkout, path), mut chains) in files {
        chains.retain(|(before, after)| before != after);
        if chains.is_empty() {
            continue;
        }
        if checkouts.last() != Some(&checkout) {
            checkouts.push(checkout);
        }
        edited.push(Edited {
            checkout: checkouts.len() - 1,
            path,
            chains,
        });
    }
    Ok((checkouts, edited))
}

pub(super) struct Store {
    pub(super) db: Connection,
    content_bytes: i64,
    counted: HashMap<(Key, Key), Lines>,
}

const SCHEMA: &str = "
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA max_page_count=98304;
CREATE TABLE IF NOT EXISTS rows(id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
  checkout TEXT NOT NULL, path TEXT NOT NULL, before BLOB, after BLOB);
CREATE INDEX IF NOT EXISTS rows_by_file ON rows(checkout, path);
CREATE TABLE IF NOT EXISTS credits(thread TEXT NOT NULL, turn TEXT NOT NULL, row INTEGER NOT NULL,
  PRIMARY KEY(thread, turn, row)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS credits_by_row ON credits(row);
CREATE TABLE IF NOT EXISTS contents(hash BLOB PRIMARY KEY, bytes BLOB NOT NULL, used_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS turns(thread TEXT NOT NULL, turn TEXT NOT NULL, touched_at INTEGER NOT NULL,
  incomplete INTEGER NOT NULL DEFAULT 0, revision INTEGER NOT NULL DEFAULT 0, summary BLOB,
  PRIMARY KEY(thread, turn));
CREATE TABLE IF NOT EXISTS remotes(thread TEXT NOT NULL, host TEXT NOT NULL, after INTEGER NOT NULL,
  read_at INTEGER NOT NULL, working INTEGER NOT NULL, PRIMARY KEY(thread, host)) WITHOUT ROWID;
";

impl Store {
    pub(super) fn open(directory: &Path) -> Result<Self> {
        crate::storage::private_state::ensure_private_directory(directory)?;
        let db = Connection::open(directory.join("edits.sqlite3"))?;
        db.busy_timeout(std::time::Duration::from_secs(1))?;
        db.execute_batch(SCHEMA)?;
        let content_bytes = stored_bytes(&db)?;
        Ok(Self {
            db,
            content_bytes,
            counted: HashMap::new(),
        })
    }

    pub(super) fn append(&mut self, rows: &[Row]) -> Result<()> {
        if rows.is_empty() {
            return Ok(());
        }
        self.append_with(rows, |_| Ok(()))
    }

    pub(super) fn append_with(
        &mut self,
        rows: &[Row],
        finish: impl FnOnce(&Transaction<'_>) -> Result<()>,
    ) -> Result<()> {
        let now = crate::time::unix_millis();
        let mut content_bytes = self.content_bytes;
        let transaction = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for row in rows {
            for content in [&row.before, &row.after] {
                let Content::Text(bytes) = content else {
                    continue;
                };
                let hash = blake3::hash(bytes);
                let known = transaction.execute(
                    "UPDATE contents SET used_at=? WHERE hash=?",
                    params![now, hash.as_bytes()],
                )?;
                if known == 0 {
                    transaction.execute(
                        "INSERT INTO contents(hash, bytes, used_at) VALUES(?, ?, ?)",
                        params![hash.as_bytes(), &bytes[..], now],
                    )?;
                    content_bytes += i64::try_from(bytes.len())?;
                }
            }
            transaction.execute(
                "INSERT INTO rows(at, checkout, path, before, after) VALUES(?, ?, ?, ?, ?)",
                params![
                    row.at_ms,
                    row.checkout,
                    row.path,
                    Key::of(&row.before).stored(),
                    Key::of(&row.after).stored()
                ],
            )?;
            let id = transaction.last_insert_rowid();
            for turn in &row.credits {
                touch(&transaction, turn, now)?;
                transaction.execute(
                    "INSERT OR IGNORE INTO credits(thread, turn, row) VALUES(?, ?, ?)",
                    params![turn.thread_id(), turn.turn_id(), id],
                )?;
            }
        }
        if content_bytes > MAXIMUM_CONTENT_BYTES {
            transaction.execute(
                "DELETE FROM contents WHERE hash IN (SELECT hash FROM (
                 SELECT hash, sum(length(bytes)) OVER (ORDER BY used_at DESC, hash) AS total FROM contents)
                 WHERE total > ?)",
                [MAXIMUM_CONTENT_BYTES / 4 * 3],
            )?;
            content_bytes = stored_bytes(&transaction)?;
        }
        finish(&transaction)?;
        transaction.commit()?;
        self.content_bytes = content_bytes;
        Ok(())
    }

    pub(super) fn mark_incomplete<'a>(
        &mut self,
        turns: impl IntoIterator<Item = &'a TurnKey>,
    ) -> Result<()> {
        let now = crate::time::unix_millis();
        let transaction = self.db.transaction()?;
        for turn in turns {
            touch(&transaction, turn, now)?;
            transaction.execute(
                "UPDATE turns SET incomplete=1 WHERE thread=? AND turn=?",
                [turn.thread_id(), turn.turn_id()],
            )?;
        }
        transaction.commit()?;
        Ok(())
    }

    pub(super) fn recorded_from(
        &self,
        checkout: &str,
        path: &str,
    ) -> Result<Option<(Recorded, Recorded)>> {
        let mut statement = self.db.prepare(
            "SELECT before, after FROM rows WHERE checkout=? AND path=? ORDER BY id DESC LIMIT ?",
        )?;
        let mut rows = statement.query(params![checkout, path, MAXIMUM_CHAIN_ROWS])?;
        let mut chain: Option<(Key, Key)> = None;
        while let Some(row) = rows.next()? {
            let (before, after) = (Key::restored(row.get(0)?)?, Key::restored(row.get(1)?)?);
            chain = match chain {
                None => Some((before, after)),
                Some((start, end)) if start == after => Some((before, end)),
                Some(_) => break,
            };
        }
        Ok(chain.map(|(start, end)| (Recorded(start), Recorded(end))))
    }

    pub(super) fn content(&self, recorded: Recorded) -> Result<Option<Content>> {
        Ok(match recorded.0 {
            Key::Absent => Some(Content::Absent),
            Key::Text(hash) => self.bytes(hash)?.map(|bytes| Content::Text(bytes.into())),
            Key::Binary(hash) => Some(Content::Binary(hash)),
            Key::Unread(hash) => Some(Content::Unread(hash)),
        })
    }

    pub(super) fn bytes(&self, hash: blake3::Hash) -> Result<Option<Vec<u8>>> {
        Ok(self
            .db
            .prepare("SELECT bytes FROM contents WHERE hash=?")?
            .query_row([hash.as_bytes()], |row| row.get(0))
            .optional()?)
    }

    fn edited(&self, thread: &str, turn: Option<&str>) -> Result<(Vec<String>, Vec<Edited>)> {
        let mut statement = self.db.prepare(
            "SELECT rows.checkout, rows.path, rows.before, rows.after FROM credits
             JOIN rows ON rows.id = credits.row
             WHERE credits.thread = ?1 AND (?2 IS NULL OR credits.turn = ?2) ORDER BY rows.id",
        )?;
        let rows = statement.query_and_then(params![thread, turn], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                Key::restored(row.get(2)?)?,
                Key::restored(row.get(3)?)?,
            ))
        })?;
        joined(rows)
    }

    fn pair(&self, before: Key, after: Key) -> Result<Option<(Vec<u8>, Vec<u8>)>> {
        let read = |key| match key {
            Key::Absent => Ok(Some(Vec::new())),
            Key::Text(hash) => self.bytes(hash),
            Key::Binary(_) | Key::Unread(_) => Ok(None),
        };
        Ok(read(before)?.zip(read(after)?))
    }

    fn count(&mut self, file: &Edited) -> Result<Count> {
        let keys = || {
            file.chains
                .iter()
                .flat_map(|(before, after)| [before, after])
        };
        if keys().any(|key| matches!(key, Key::Binary(_))) {
            return Ok(Count::Binary);
        }
        if keys().any(|key| matches!(key, Key::Unread(_))) {
            return Ok(Count::Unknown);
        }
        let mut total = Lines::default();
        for &(before, after) in &file.chains {
            let lines = match self.counted.get(&(before, after)) {
                Some(lines) => *lines,
                None => {
                    let Some((old, new)) = self.pair(before, after)? else {
                        return Ok(Count::Unknown);
                    };
                    let lines = Comparison::new(&old, &new).lines();
                    if self.counted.len() >= MAXIMUM_COUNTED {
                        self.counted.clear();
                    }
                    self.counted.insert((before, after), lines);
                    lines
                }
            };
            total += lines;
        }
        Ok(Count::Lines(total))
    }

    fn compare(&mut self, file: &Edited, maximum_bytes: usize) -> Result<(Count, Option<Vec<u8>>)> {
        if maximum_bytes == 0 {
            return Ok((self.count(file)?, None));
        }
        let mut lines = Lines::default();
        let mut patch = Some(Vec::new());
        for &(before, after) in &file.chains {
            let Some((old, new)) = self.pair(before, after)? else {
                let keys = file
                    .chains
                    .iter()
                    .flat_map(|(before, after)| [before, after]);
                let is_binary = keys.into_iter().any(|key| matches!(key, Key::Binary(_)));
                let count = if is_binary {
                    Count::Binary
                } else {
                    Count::Unknown
                };
                return Ok((count, None));
            };
            let comparison = Comparison::new(&old, &new);
            lines += comparison.lines();
            patch = patch.and_then(|mut patch: Vec<u8>| {
                patch.extend(comparison.hunks(maximum_bytes - patch.len())?);
                Some(patch)
            });
        }
        Ok((Count::Lines(lines), patch))
    }

    pub(super) fn publish(&mut self, turn: &TurnKey) -> Result<Option<TurnEdits>> {
        let (checkouts, edited) = self.edited(turn.thread_id(), Some(turn.turn_id()))?;
        let stored: Option<(bool, i64, Option<Vec<u8>>)> = self
            .db
            .query_row(
                "SELECT incomplete, revision, summary FROM turns WHERE thread=? AND turn=?",
                [turn.thread_id(), turn.turn_id()],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        let Some((incomplete, revision, summary)) = stored else {
            return Ok(None);
        };
        let mut edits = TurnEdits {
            turn_id: turn.turn_id().to_owned(),
            revision,
            complete: !incomplete,
            checkouts,
            files: Vec::with_capacity(edited.len().min(MAXIMUM_LISTED_FILES)),
            unlisted_files: edited.len().saturating_sub(MAXIMUM_LISTED_FILES),
            unlisted_lines: (edited.len() > MAXIMUM_LISTED_FILES).then(Lines::default),
        };
        for (index, file) in edited.iter().enumerate() {
            let count = self.count(file)?;
            edits.complete &= !matches!(count, Count::Unknown);
            if index < MAXIMUM_LISTED_FILES {
                edits.files.push(file.file(&count));
            } else if let (Some(unlisted), Count::Lines(lines)) = (&mut edits.unlisted_lines, count)
            {
                *unlisted += lines;
            }
        }
        edits
            .checkouts
            .truncate(edits.files.last().map_or(0, |file| file.checkout + 1));
        if let Some(summary) = summary
            && serde_json::from_slice::<TurnEdits>(&summary)? == edits
        {
            return Ok(None);
        }
        edits.revision = crate::time::unix_millis().max(revision + 1);
        self.db.execute(
            "UPDATE turns SET revision=?, summary=? WHERE thread=? AND turn=?",
            params![
                edits.revision,
                serde_json::to_vec(&edits)?,
                turn.thread_id(),
                turn.turn_id()
            ],
        )?;
        self.retain_newest_turns()?;
        Ok(Some(edits))
    }

    fn retain_newest_turns(&mut self) -> Result<()> {
        let kept: i64 =
            self.db
                .query_row("SELECT count(*) FROM turns WHERE touched_at>0", [], |row| {
                    row.get(0)
                })?;
        if kept > MAXIMUM_TURNS {
            self.expire_turns(TURNS_KEPT)?;
        }
        Ok(())
    }

    pub(super) fn expire_turns(&mut self, kept: i64) -> Result<()> {
        const OLDEST: &str =
            "SELECT rowid FROM turns WHERE touched_at>0 ORDER BY touched_at DESC LIMIT -1 OFFSET ?";
        let transaction = self.db.transaction()?;
        let shortened: Vec<String> = transaction
            .prepare(&format!(
                "SELECT DISTINCT thread FROM turns WHERE rowid IN ({OLDEST})"
            ))?
            .query_map([kept], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        transaction.execute(
            &format!("DELETE FROM turns WHERE rowid IN ({OLDEST})"),
            [kept],
        )?;
        for thread in shortened {
            transaction.execute(
                "INSERT INTO turns(thread, turn, touched_at, incomplete)
                 VALUES(?, '', 0, 1)
                 ON CONFLICT(thread, turn) DO UPDATE SET incomplete=1",
                [thread],
            )?;
        }
        transaction.execute(
            "DELETE FROM turns WHERE rowid IN (SELECT rowid FROM turns WHERE touched_at=0
             ORDER BY rowid DESC LIMIT -1 OFFSET ?)",
            [MAXIMUM_TURNS],
        )?;
        transaction.execute(
            "DELETE FROM credits WHERE NOT EXISTS
             (SELECT 1 FROM turns WHERE turns.thread=credits.thread AND turns.turn=credits.turn)",
            [],
        )?;
        transaction.execute(
            "DELETE FROM remotes WHERE NOT EXISTS
             (SELECT 1 FROM turns WHERE turns.thread=remotes.thread AND touched_at>0)",
            [],
        )?;
        self.content_bytes = remove_uncredited(transaction)?;
        Ok(())
    }

    pub(super) fn forget(&mut self, thread: &str) -> Result<()> {
        let transaction = self.db.transaction()?;
        for table in ["turns", "credits", "remotes"] {
            transaction.execute(&format!("DELETE FROM {table} WHERE thread=?"), [thread])?;
        }
        self.content_bytes = remove_uncredited(transaction)?;
        Ok(())
    }

    pub(super) fn summaries(
        &self,
        thread: &str,
        turns: Vec<String>,
        maximum_bytes: usize,
    ) -> Result<HashMap<String, serde_json::Value>> {
        let mut statement = self.db.prepare(
            "SELECT summary FROM turns WHERE thread=? AND turn=? AND summary IS NOT NULL",
        )?;
        let mut found = HashMap::new();
        let mut bytes = 0;
        for turn in turns {
            let summary: Option<Vec<u8>> = statement
                .query_row([thread, &turn], |row| row.get(0))
                .optional()?;
            let Some(summary) = summary else { continue };
            bytes += summary.len();
            if bytes > maximum_bytes {
                break;
            }
            found.insert(turn, serde_json::from_slice(&summary)?);
        }
        Ok(found)
    }

    pub(super) fn review(&mut self, thread: &str, turn: Option<&str>) -> Result<Review> {
        let (checkouts, edited) = self.edited(thread, turn)?;
        let incomplete: bool = self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM turns WHERE thread=?1 AND (?2 IS NULL OR turn=?2) AND incomplete=1)",
            params![thread, turn],
            |row| row.get(0),
        )?;
        let mut review = Review {
            complete: !incomplete,
            checkouts,
            files: Vec::with_capacity(edited.len().min(MAXIMUM_REVIEWED_FILES)),
            unlisted_files: edited.len().saturating_sub(MAXIMUM_REVIEWED_FILES),
            captured_at_ms: crate::time::unix_millis(),
        };
        let mut patch_bytes = 0;
        for edited in edited.iter().take(MAXIMUM_REVIEWED_FILES) {
            let room = MAXIMUM_PATCH_BYTES - patch_bytes;
            let (count, patch) = self.compare(edited, room.min(MAXIMUM_FILE_PATCH_BYTES))?;
            review.complete &= !matches!(count, Count::Unknown);
            let mut file = ReviewedFile {
                file: edited.file(&count),
                patch: String::new(),
                omitted: None,
                replaced_invalid_utf8: false,
            };
            match count {
                Count::Binary => {}
                Count::Unknown => {
                    let unread = edited.chains.iter().any(|(before, after)| {
                        [before, after]
                            .iter()
                            .any(|key| matches!(key, Key::Unread(_)))
                    });
                    file.omitted = Some(if unread {
                        Omission::TooLarge
                    } else {
                        Omission::Expired
                    });
                }
                Count::Lines(_) => match patch {
                    Some(patch) => {
                        patch_bytes += patch.len();
                        file.patch = String::from_utf8(patch).unwrap_or_else(|error| {
                            file.replaced_invalid_utf8 = true;
                            String::from_utf8_lossy(error.as_bytes()).into_owned()
                        });
                    }
                    None => {
                        file.file.has_patch = false;
                        file.omitted = Some(if room < MAXIMUM_FILE_PATCH_BYTES {
                            Omission::ReviewFull
                        } else {
                            Omission::TooLarge
                        });
                    }
                },
            }
            review.files.push(file);
        }
        Ok(review)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Recorded(Key);

impl Recorded {
    pub(super) fn is(self, content: &Content) -> bool {
        self.0 == Key::of(content)
    }
}

fn touch(transaction: &Transaction<'_>, turn: &TurnKey, now: i64) -> Result<()> {
    transaction.execute(
        "INSERT INTO turns(thread, turn, touched_at) VALUES(?, ?, ?)
         ON CONFLICT(thread, turn) DO UPDATE SET touched_at=excluded.touched_at",
        params![turn.thread_id(), turn.turn_id(), now],
    )?;
    Ok(())
}

fn stored_bytes(db: &Connection) -> Result<i64> {
    Ok(db.query_row(
        "SELECT coalesce(sum(length(bytes)), 0) FROM contents",
        [],
        |row| row.get(0),
    )?)
}

fn remove_uncredited(transaction: Transaction<'_>) -> Result<i64> {
    transaction.execute_batch(
        "DELETE FROM rows WHERE NOT EXISTS (SELECT 1 FROM credits WHERE credits.row=rows.id);
         DELETE FROM contents WHERE hash NOT IN (
           SELECT substr(before, 2) FROM rows WHERE before IS NOT NULL
           UNION SELECT substr(after, 2) FROM rows WHERE after IS NOT NULL);",
    )?;
    let kept = stored_bytes(&transaction)?;
    transaction.commit()?;
    Ok(kept)
}
