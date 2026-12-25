use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, MutexGuard};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde_json::value::RawValue;

use crate::rpc::MAX_PENDING_REQUESTS;

pub(super) const BASE_MEMBER: &str = "rcBase";

const MINIMUM_RESULT_BYTES: usize = 2 * 1024;
const MINIMUM_CHUNK_BYTES: usize = 1024;
const MAXIMUM_CHUNK_BYTES: usize = 16 * 1024;
const BOUNDARY_BITS: u32 = 12;
const HASH_BYTES: usize = 8;
const LENGTH_BYTES: usize = 3;

static GEAR: LazyLock<[u64; 256]> =
    LazyLock::new(|| std::array::from_fn(|byte| u64::from_le_bytes(hash(&[byte as u8]))));

type ChunkHash = [u8; HASH_BYTES];

fn hash(bytes: &[u8]) -> ChunkHash {
    let mut short = ChunkHash::default();
    short.copy_from_slice(&blake3::hash(bytes).as_bytes()[..HASH_BYTES]);
    short
}

fn chunks(text: &str) -> Vec<(&str, ChunkHash)> {
    let mut chunks = Vec::with_capacity(text.len() / (1 << BOUNDARY_BITS) + 1);
    let mut rest = text;
    while !rest.is_empty() {
        let limit = rest.len().min(MAXIMUM_CHUNK_BYTES);
        let mut rolling = 0u64;
        let mut end = rest.as_bytes()[..limit]
            .iter()
            .enumerate()
            .skip(MINIMUM_CHUNK_BYTES)
            .find_map(|(index, byte)| {
                rolling = (rolling << 1).wrapping_add(GEAR[usize::from(*byte)]);
                (rolling >> (u64::BITS - BOUNDARY_BITS) == 0).then_some(index + 1)
            })
            .unwrap_or(limit);
        while !rest.is_char_boundary(end) {
            end += 1;
        }
        let (chunk, remaining) = rest.split_at(end);
        chunks.push((chunk, hash(chunk.as_bytes())));
        rest = remaining;
    }
    chunks
}

fn table(chunks: &[(&str, ChunkHash)]) -> String {
    let mut table = Vec::with_capacity(chunks.len() * (LENGTH_BYTES + HASH_BYTES));
    for (chunk, hash) in chunks {
        table.extend_from_slice(&(chunk.len() as u32).to_le_bytes()[..LENGTH_BYTES]);
        table.extend_from_slice(hash);
    }
    STANDARD.encode(table)
}

fn known_offsets(table: &str) -> HashMap<ChunkHash, usize> {
    let table = STANDARD.decode(table).unwrap_or_default();
    let mut offset = 0;
    let (entries, _) = table.as_chunks::<{ LENGTH_BYTES + HASH_BYTES }>();
    entries
        .iter()
        .map(|[low, middle, high, hash @ ..]| {
            let start = offset;
            offset += u32::from_le_bytes([*low, *middle, *high, 0]) as usize;
            (*hash, start)
        })
        .collect()
}

fn delta(chunks: &[(&str, ChunkHash)], base: &str) -> serde_json::Result<String> {
    let known = known_offsets(base);
    let mut parts: Vec<serde_json::Value> = Vec::new();
    let mut copied: Option<(usize, usize)> = None;
    let mut literal = String::new();
    for (chunk, hash) in chunks {
        let Some(&offset) = known.get(hash) else {
            parts.extend(copied.take().map(|(start, length)| [start, length].into()));
            literal.push_str(chunk);
            continue;
        };
        if !literal.is_empty() {
            parts.push(std::mem::take(&mut literal).into());
        }
        copied = Some(match copied {
            Some((start, length)) if start + length == offset => (start, length + chunk.len()),
            other => {
                parts.extend(other.map(|(start, length)| [start, length].into()));
                (offset, chunk.len())
            }
        });
    }
    parts.extend(copied.map(|(start, length)| [start, length].into()));
    if !literal.is_empty() {
        parts.push(literal.into());
    }
    serde_json::to_string(&parts)
}

#[derive(serde::Deserialize)]
struct Reply<'a> {
    id: i64,
    #[serde(borrow)]
    method: Option<&'a RawValue>,
    #[serde(borrow)]
    result: Option<&'a RawValue>,
}

#[derive(Default)]
pub(super) struct ReplyDeltas {
    bases: Mutex<HashMap<i64, String>>,
}

impl ReplyDeltas {
    fn bases(&self) -> MutexGuard<'_, HashMap<i64, String>> {
        self.bases.lock().expect("reply bases poisoned")
    }

    pub(super) fn expect(&self, id: i64, base: String) {
        let mut bases = self.bases();
        if bases.len() < MAX_PENDING_REQUESTS {
            bases.insert(id, base);
        }
    }

    pub(super) fn encode(&self, text: String) -> String {
        if self.bases().is_empty() {
            return text;
        }
        let Ok(Reply {
            id,
            method: None,
            result,
        }) = serde_json::from_str(&text)
        else {
            return text;
        };
        let (Some(base), Some(result)) = (self.bases().remove(&id), result) else {
            return text;
        };
        let result = result.get();
        if result.len() < MINIMUM_RESULT_BYTES {
            return text;
        }
        let chunks = chunks(result);
        let table = table(&chunks);
        match delta(&chunks, &base) {
            Ok(parts) if parts.len() < result.len() => {
                format!(r#"{{"rcChunks":"{table}","id":{id},"rcDelta":{parts}}}"#)
            }
            _ => format!(r#"{{"rcChunks":"{table}","id":{id},"result":{result}}}"#),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn page(items: impl Iterator<Item = usize>) -> Value {
        json!({"data": items.map(|index| {
            let words = (0..12).map(|word| blake3::hash(format!("{index} {word}").as_bytes()).to_hex());
            json!({
                "id": format!("item-{index}"),
                "text": format!("Rad {index}: åäö 🧵 \"citat\" {}", words.collect::<Vec<_>>().join(" ")),
            })
        }).collect::<Vec<_>>()})
    }

    fn reply(deltas: &ReplyDeltas, id: i64, base: &str, result: &Value) -> Value {
        deltas.expect(id, base.to_owned());
        serde_json::from_str(&deltas.encode(json!({"id":id,"result":result}).to_string())).unwrap()
    }

    fn rebuilt(base: &Value, frame: &Value) -> Value {
        let base = base.to_string();
        let mut result = String::new();
        for part in frame["rcDelta"].as_array().unwrap() {
            match part {
                Value::String(literal) => result.push_str(literal),
                range => {
                    let start = range[0].as_u64().unwrap() as usize;
                    result.push_str(&base[start..start + range[1].as_u64().unwrap() as usize]);
                }
            }
        }
        serde_json::from_str(&result).unwrap()
    }

    #[test]
    fn a_repeated_read_sends_only_what_changed_and_rebuilds_the_exact_result() {
        let base = page(0..200);
        let deltas = ReplyDeltas::default();
        let first = reply(&deltas, 1, "", &base);
        assert_eq!(first["result"], base);
        let table = first["rcChunks"].as_str().unwrap();

        let mut edited = base.clone();
        edited["data"][100]["text"] = json!("kort ändring 🎄");
        for (id, changed) in [
            (2, page(0..200)),
            (3, page(7..207)),
            (4, page((100..200).chain(0..100))),
            (5, edited),
        ] {
            let full = json!({"id":id,"result":changed}).to_string().len();
            let frame = reply(&deltas, id, table, &changed);
            assert_eq!(frame["id"], id);
            assert_eq!(rebuilt(&base, &frame), changed);
            assert!(frame.to_string().len() * 2 < full);
        }
        let unrelated = page(1000..1200);
        assert_eq!(reply(&deltas, 6, table, &unrelated)["result"], unrelated);
    }

    #[test]
    fn the_frames_match_the_ones_the_app_decodes() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../../protocol-fixtures/replies/deltas.json"
        ))
        .unwrap();
        let deltas = ReplyDeltas::default();
        let mut table = String::new();
        for read in fixture["reads"].as_array().unwrap() {
            let id = read["id"].as_i64().unwrap();
            deltas.expect(id, table);
            let result: Box<RawValue> =
                serde_json::from_str(read["result"].as_str().unwrap()).unwrap();
            let frame = deltas.encode(format!("{{\"id\":{id},\"result\":{result}}}"));
            assert_eq!(frame, read["frame"].as_str().unwrap());
            table = serde_json::from_str::<Value>(&frame).unwrap()["rcChunks"]
                .as_str()
                .unwrap()
                .to_owned();
        }
    }

    #[test]
    fn only_the_reply_that_asked_is_rewritten() {
        let deltas = ReplyDeltas::default();
        deltas.expect(7, String::new());
        let result = page(0..50);
        for untouched in [
            json!({"id":7,"method":"item/tool/requestUserInput","params":{}}),
            json!({"method":"turn/started","params":{"id":7}}),
            json!({"id":8,"result":result}),
        ] {
            let text = untouched.to_string();
            assert_eq!(deltas.encode(text.clone()), text);
        }
        assert!(
            deltas
                .encode(json!({"id":7,"result":result}).to_string())
                .contains("rcChunks")
        );

        deltas.expect(9, String::new());
        let refused = json!({"id":9,"error":{"code":-32001,"message":"busy"}}).to_string();
        assert_eq!(deltas.encode(refused.clone()), refused);
        assert!(deltas.bases().is_empty());
    }
}
