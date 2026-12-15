use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{Result, ensure};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use tracing::warn;

use crate::rpc::HISTORY_PAGE_RESPONSE_BUDGET;
use crate::storage::private_state::ensure_private_directory;
use crate::turns::TurnKey;

const PATCH_LIMIT: i64 = 256 * 1024 * 1024;
const SUMMARY_LIMIT: i64 = 32 * 1024 * 1024;
const PAGE_BYTES: usize = 512 * 1024;

#[derive(Clone)]
pub(crate) struct Store {
    directory: Option<PathBuf>,
    connection: Arc<Mutex<Option<Connection>>>,
}

fn preview_of(edits: &Value) -> Result<Value> {
    let mut preview = edits.clone();
    let files = preview["changes"].as_array_mut().expect("capture files");
    let mut remaining = 24 * 1024usize;
    for file in files.iter_mut() {
        let Some(text) = file["diff"].as_str() else {
            continue;
        };
        if text.len() <= remaining {
            remaining -= text.len();
            continue;
        }
        let excerpt = if remaining >= 2400 {
            let prefix = &text[..text.floor_char_boundary(remaining)];
            remaining = 0;
            json!(prefix)
        } else {
            Value::Null
        };
        file["diff"] = excerpt;
        file["rcPreviewOmitted"] = json!(true);
    }
    while serde_json::to_vec(&preview)?.len() > 64 * 1024 {
        ensure!(
            preview["changes"]
                .as_array_mut()
                .and_then(Vec::pop)
                .is_some(),
            "oversized summary"
        );
        preview["incomplete"] = json!(true);
    }
    Ok(preview)
}

impl Store {
    pub(super) fn new(directory: Option<&Path>) -> Self {
        Self {
            directory: directory.map(|p| p.join("shell-edits")),
            connection: Arc::default(),
        }
    }

    async fn run<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let root = self
            .directory
            .clone()
            .ok_or_else(|| anyhow::anyhow!("no persistent state"))?;
        let connection = self.connection.clone();
        tokio::task::spawn_blocking(move || {
            let mut cached = connection.lock().expect("shell edit connection");
            if cached.is_none() {
                ensure_private_directory(&root)?;
                let db = Connection::open(root.join("edits.sqlite3"))?;
                db.busy_timeout(std::time::Duration::from_secs(1))?;
                db.execute_batch(
                    "PRAGMA max_page_count=98304;
              CREATE TABLE IF NOT EXISTS edits(
              thread TEXT NOT NULL, turn TEXT NOT NULL, preview BLOB NOT NULL, body BLOB,
              UNIQUE(thread,turn));",
                )?;
                *cached = Some(db);
            }
            work(cached.as_mut().expect("initialized database"))
        })
        .await?
    }

    pub(super) async fn save(&self, key: TurnKey, edits: Value) -> Result<Value> {
        self.run(move |db| {
            let preview = preview_of(&edits)?;
            let tx=db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            tx.execute("INSERT OR REPLACE INTO edits(thread,turn,preview,body) VALUES(?,?,?,?)",
                params![key.thread_id(),key.turn_id(),serde_json::to_vec(&preview)?,serde_json::to_vec(&edits)?])?;
            tx.execute("UPDATE edits SET body=NULL WHERE rowid IN (SELECT rowid FROM (
              SELECT rowid,sum(length(body)) OVER(ORDER BY rowid DESC) AS bytes FROM edits WHERE body IS NOT NULL)
              WHERE bytes>?)",[PATCH_LIMIT])?;
            tx.execute("DELETE FROM edits WHERE rowid IN (SELECT rowid FROM (
              SELECT rowid,sum(length(preview)) OVER(ORDER BY rowid DESC) AS bytes,
              row_number() OVER(ORDER BY rowid DESC) AS n FROM edits)
              WHERE bytes>? OR n>10000)",[SUMMARY_LIMIT])?;
            tx.commit()?;
            Ok(preview)
        }).await
    }

    pub(crate) async fn forget(&self, thread: String) -> Result<()> {
        self.run(move |db| {
            db.execute("DELETE FROM edits WHERE thread=?", [thread])?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn read(&self, thread: &str, turn: &str) -> Result<Option<Value>> {
        if self.directory.is_none() {
            return Ok(None);
        }
        let key = TurnKey::new(thread, turn);
        self.run(move |db| {
            let row=db.query_row(
                "SELECT body IS NULL,coalesce(body,preview) FROM edits WHERE thread=? AND turn=?",

                [key.thread_id(),key.turn_id()],|r|Ok((r.get::<_,bool>(0)?,r.get::<_,Vec<u8>>(1)?)))
                .optional()?;
            let Some((expired, bytes)) = row else {
                return Ok(None);
            };
            let mut value: Value = serde_json::from_slice(&bytes)?;
            if expired {
                value["incomplete"] = json!(true);
                for change in value["changes"].as_array_mut().into_iter().flatten() {
                    if change["rcPreviewOmitted"] == true {
                        change["diff"] = Value::Null;
                    }
                }
            }
            Ok(Some(value))
        })
        .await
    }

    pub(crate) async fn project(&self, thread: &str, page: &mut Value) -> bool {
        let Some(data) = page.get_mut("data").and_then(Value::as_array_mut) else {
            return false;
        };
        let mut stripped = false;
        let mut turns = Vec::new();
        for entry in data.iter_mut() {
            if let Some(obj) = entry.as_object_mut() {
                stripped |= obj.remove("rcShellEdits").is_some();
            }
            if let Some(turn) = entry["turnId"].as_str()
                && !turns.iter().any(|id| id == turn)
            {
                turns.push(turn.to_owned());
            }
        }
        if self.directory.is_none() || turns.is_empty() {
            return stripped;
        }
        let thread = thread.to_owned();
        let previews = self
            .run(move |db| {
                let mut stmt = db.prepare("SELECT preview FROM edits WHERE thread=? AND turn=?")?;
                let mut found = HashMap::<String, Value>::new();
                let mut bytes = 0;
                for turn in turns {
                    if let Some(raw) = stmt
                        .query_row([&thread, &turn], |r| r.get::<_, Vec<u8>>(0))
                        .optional()?
                    {
                        bytes += raw.len();
                        if bytes > PAGE_BYTES {
                            break;
                        }
                        found.insert(turn, serde_json::from_slice(&raw)?);
                    }
                }
                Ok(found)
            })
            .await;
        let mut previews = match previews {
            Ok(p) => p,
            Err(error) => {
                warn!(%error,"shell edit summaries unavailable");
                return stripped;
            }
        };
        if previews.is_empty() {
            return stripped;
        }
        let Ok(Some(mut bytes)) =
            crate::wire::json::encoded_len_at_most(page, HISTORY_PAGE_RESPONSE_BUDGET - 4096)
        else {
            return stripped;
        };
        let mut changed = stripped;
        for entry in page["data"].as_array_mut().expect("item page") {
            if let Some(preview) = entry["turnId"].as_str().and_then(|id| previews.remove(id)) {
                bytes += preview.to_string().len() + 16;
                if bytes > HISTORY_PAGE_RESPONSE_BUDGET - 4096 {
                    break;
                }
                entry["rcShellEdits"] = preview;
                changed = true;
            }
        }
        changed
    }
}
