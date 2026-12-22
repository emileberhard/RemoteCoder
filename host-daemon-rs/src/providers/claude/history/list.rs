use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::providers::claude::projection::HistoryError;

const CURSOR_PREFIX: &str = "claude-list-1:";
const CURSOR_LIMIT: usize = 2_048;

pub(crate) struct ThreadListQuery {
    limit: usize,
    anchor: Option<Cursor>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Cursor {
    thread_id: String,
    updated_at: i64,
}

impl ThreadListQuery {
    pub(crate) fn new(limit: u64, cursor: Option<&str>) -> Result<Self, HistoryError> {
        let anchor = cursor
            .map(|cursor| {
                if cursor.len() > CURSOR_LIMIT {
                    return Err(invalid_cursor());
                }
                let raw = cursor
                    .strip_prefix(CURSOR_PREFIX)
                    .ok_or_else(invalid_cursor)?;
                let decoded = URL_SAFE_NO_PAD.decode(raw).map_err(|_| invalid_cursor())?;
                let anchor: Cursor =
                    serde_json::from_slice(&decoded).map_err(|_| invalid_cursor())?;
                if !anchor.thread_id.starts_with("claude_")
                    || anchor.thread_id.len() <= "claude_".len()
                    || anchor.thread_id.len() > 512
                {
                    return Err(invalid_cursor());
                }
                Ok(anchor)
            })
            .transpose()?;
        Ok(Self {
            limit: limit.clamp(1, 500) as usize,
            anchor,
        })
    }

    pub(super) fn page<'a>(
        &self,
        headers: impl IntoIterator<Item = &'a Value>,
        hidden: impl Fn(&str) -> bool,
    ) -> Result<Value, HistoryError> {
        let mut data = Vec::new();
        let mut has_more = false;
        for header in headers {
            let id = header["id"]
                .as_str()
                .ok_or_else(|| invalid_header("missing identity"))?;
            let updated_at = header["updatedAt"]
                .as_i64()
                .ok_or_else(|| invalid_header("missing activity time"))?;
            if self.anchor.as_ref().is_some_and(|anchor| {
                updated_at > anchor.updated_at
                    || (updated_at == anchor.updated_at && id <= anchor.thread_id.as_str())
            }) || hidden(id)
            {
                continue;
            }
            if data.len() == self.limit {
                has_more = true;
                break;
            }
            data.push(header.clone());
        }
        let next_cursor = if has_more {
            let last = data.last().ok_or_else(|| invalid_header("empty page"))?;
            let cursor = Cursor {
                thread_id: last["id"]
                    .as_str()
                    .ok_or_else(|| invalid_header("missing identity"))?
                    .into(),
                updated_at: last["updatedAt"]
                    .as_i64()
                    .ok_or_else(|| invalid_header("missing activity time"))?,
            };
            let raw = serde_json::to_vec(&cursor).map_err(anyhow::Error::from)?;
            Some(format!("{CURSOR_PREFIX}{}", URL_SAFE_NO_PAD.encode(raw)))
        } else {
            None
        };
        Ok(json!({"data":data,"nextCursor":next_cursor}))
    }
}

fn invalid_cursor() -> HistoryError {
    HistoryError::InvalidCursor("Claude list cursor is malformed; read the first page again".into())
}

fn invalid_header(reason: &str) -> HistoryError {
    HistoryError::Internal(anyhow::anyhow!("Invalid Claude list header: {reason}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_list_cursors_reject_wrong_scope_version_and_shape() {
        let wrong_scope = URL_SAFE_NO_PAD.encode(
            serde_json::to_vec(&Cursor {
                thread_id: "antigravity_a".into(),
                updated_at: 1,
            })
            .unwrap(),
        );
        let wrong_shape = URL_SAFE_NO_PAD.encode(br#"{"threadId":1,"updatedAt":1}"#);
        for cursor in [
            String::new(),
            "other-list-1:opaque".into(),
            "claude-list-2:opaque".into(),
            "claude-list-1:%%%".into(),
            "x".repeat(CURSOR_LIMIT + 1),
            format!("{CURSOR_PREFIX}{wrong_scope}"),
            format!("{CURSOR_PREFIX}{wrong_shape}"),
        ] {
            assert!(matches!(
                ThreadListQuery::new(1, Some(&cursor)),
                Err(HistoryError::InvalidCursor(_))
            ));
        }
    }

    #[test]
    fn hidden_claude_rows_never_take_a_page_slot() {
        let headers = vec![
            json!({"id":"claude_hidden_newest","updatedAt":4}),
            json!({"id":"claude_a","updatedAt":3}),
            json!({"id":"claude_hidden_middle","updatedAt":2}),
            json!({"id":"claude_b","updatedAt":1}),
        ];
        let hidden = |id: &str| id.starts_with("claude_hidden");
        let first = ThreadListQuery::new(1, None)
            .unwrap()
            .page(&headers, hidden)
            .unwrap();
        assert_eq!(first["data"][0]["id"], "claude_a");
        let second = ThreadListQuery::new(1, first["nextCursor"].as_str())
            .unwrap()
            .page(&headers, hidden)
            .unwrap();
        assert_eq!(second["data"][0]["id"], "claude_b");
        assert!(second["nextCursor"].is_null());
    }
}
