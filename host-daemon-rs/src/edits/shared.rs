use std::collections::HashSet;

use anyhow::Result;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use super::content::Content;
use super::store::{Key, Row, Store};
use crate::turns::TurnKey;

const MAXIMUM_TEXT_BYTES: usize = 1024 * 1024;
const MAXIMUM_PAGE_BYTES: usize = 4 * 1024 * 1024;
const ROW_BYTES: usize = 512;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind", content = "value")]
enum SharedContent {
    Absent,
    Text(String),
    Binary(String),
    Unread(String),
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SharedRow {
    id: i64,
    at_ms: i64,
    checkout: String,
    path: String,
    before: SharedContent,
    after: SharedContent,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SharedPage {
    rows: Vec<SharedRow>,
    pub(crate) more: bool,
    pub(crate) complete: bool,
    working: bool,
    read_at_ms: i64,
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Position {
    pub(crate) after: i64,
    pub(crate) read_at_ms: i64,
    pub(crate) working: bool,
}

#[derive(Clone, Debug)]
pub(crate) struct Source {
    pub(crate) host: String,
    pub(crate) name: String,
}

impl SharedRow {
    fn bytes(&self) -> usize {
        let text = |content: &SharedContent| match content {
            SharedContent::Text(text) => text.len(),
            _ => 0,
        };
        ROW_BYTES + self.checkout.len() + self.path.len() + text(&self.before) + text(&self.after)
    }
}

impl TryFrom<SharedContent> for Content {
    type Error = anyhow::Error;

    fn try_from(shared: SharedContent) -> Result<Self> {
        Ok(match shared {
            SharedContent::Absent => Self::Absent,
            SharedContent::Text(text) => Self::Text(STANDARD.decode(text)?.into()),
            SharedContent::Binary(hash) => Self::Binary(hash.parse()?),
            SharedContent::Unread(hash) => Self::Unread(hash.parse()?),
        })
    }
}

impl Store {
    fn shared_content(&self, key: Key) -> Result<SharedContent> {
        Ok(match key {
            Key::Absent => SharedContent::Absent,
            Key::Text(hash) => match self.bytes(hash)? {
                Some(bytes) if bytes.len() <= MAXIMUM_TEXT_BYTES => {
                    SharedContent::Text(STANDARD.encode(bytes))
                }
                _ => SharedContent::Unread(hash.to_string()),
            },
            Key::Binary(hash) => SharedContent::Binary(hash.to_string()),
            Key::Unread(hash) => SharedContent::Unread(hash.to_string()),
        })
    }

    pub(super) fn shared(
        &self,
        threads: &[String],
        after: i64,
        since_ms: i64,
        working: bool,
    ) -> Result<SharedPage> {
        let threads = serde_json::to_string(threads)?;
        let incomplete: bool = self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM turns WHERE incomplete=1 AND touched_at>=?
             AND thread IN (SELECT value FROM json_each(?)))",
            params![since_ms, threads],
            |row| row.get(0),
        )?;
        let mut page = SharedPage {
            rows: Vec::new(),
            more: false,
            complete: !incomplete,
            working,
            read_at_ms: crate::time::unix_millis(),
        };
        let mut statement = self.db.prepare(
            "SELECT id, at, checkout, path, before, after FROM rows WHERE id>? AND EXISTS
             (SELECT 1 FROM credits WHERE credits.row=rows.id
              AND thread IN (SELECT value FROM json_each(?))) ORDER BY id",
        )?;
        let mut found = statement.query(params![after, threads])?;
        let mut bytes = 0;
        while let Some(row) = found.next()? {
            let row = SharedRow {
                id: row.get(0)?,
                at_ms: row.get(1)?,
                checkout: row.get(2)?,
                path: row.get(3)?,
                before: self.shared_content(Key::restored(row.get(4)?)?)?,
                after: self.shared_content(Key::restored(row.get(5)?)?)?,
            };
            bytes += row.bytes();
            if bytes > MAXIMUM_PAGE_BYTES {
                page.more = true;
                break;
            }
            page.rows.push(row);
        }
        Ok(page)
    }

    pub(super) fn position(&self, thread: &str, host: &str) -> Result<Option<Position>> {
        Ok(self
            .db
            .query_row(
                "SELECT after, read_at, working FROM remotes WHERE thread=? AND host=?",
                [thread, host],
                |row| {
                    Ok(Position {
                        after: row.get(0)?,
                        read_at_ms: row.get(1)?,
                        working: row.get(2)?,
                    })
                },
            )
            .optional()?)
    }

    pub(super) fn receive(
        &mut self,
        thread: &str,
        source: &Source,
        page: SharedPage,
        credits: impl Fn(i64) -> Vec<TurnKey>,
    ) -> Result<HashSet<TurnKey>> {
        let mut position = self.position(thread, &source.host)?.unwrap_or_default();
        position.working = page.working || page.more;
        position.read_at_ms = page.read_at_ms;
        let mut rows = Vec::with_capacity(page.rows.len());
        for row in page.rows {
            if row.id <= position.after {
                continue;
            }
            position.after = row.id;
            rows.push(Row {
                at_ms: row.at_ms,
                checkout: format!("{}:{}", source.name, row.checkout),
                path: row.path,
                before: row.before.try_into()?,
                after: row.after.try_into()?,
                credits: credits(row.at_ms),
            });
        }
        self.append_with(&rows, |transaction| {
            save_position(transaction, thread, &source.host, position)
        })?;
        Ok(rows.into_iter().flat_map(|row| row.credits).collect())
    }

    pub(super) fn miss_host(&self, thread: &str, host: &str) -> Result<()> {
        let position = Position {
            working: true,
            ..self.position(thread, host)?.unwrap_or_default()
        };
        save_position(&self.db, thread, host, position)
    }
}

fn save_position(db: &Connection, thread: &str, host: &str, position: Position) -> Result<()> {
    db.execute(
        "INSERT OR REPLACE INTO remotes(thread, host, after, read_at, working)
         VALUES(?, ?, ?, ?, ?)",
        params![
            thread,
            host,
            position.after,
            position.read_at_ms,
            position.working
        ],
    )?;
    Ok(())
}
