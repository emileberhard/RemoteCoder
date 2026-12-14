use sha2::{Digest, Sha256};

use super::{MAX_RECORD_BYTES, MAX_STRING_BYTES};
use serde_json::{Value, json};

pub(super) fn insert_kind(fields: &mut Value, kind: &'static str) {
    if let Value::Object(map) = fields {
        map.insert("kind".to_string(), json!(kind));
    }
}

/// A payload parsed once, elided once, and consumed at most once.
pub(super) struct Payload(pub(super) Value);

impl Payload {
    pub(super) fn value(&self) -> &Value {
        &self.0
    }

    pub(super) fn take(&mut self) -> Value {
        std::mem::replace(&mut self.0, Value::Null)
    }
}

pub(super) fn parse(raw: &str) -> Payload {
    Payload(
        serde_json::from_str(raw)
            .unwrap_or_else(|_| json!({ "_unparsed": true, "bytes": raw.len() })),
    )
}

pub(super) fn redact_and_elide(payload: &mut Payload, bytes: usize) {
    redact_call_details(&mut payload.0);
    elide_long_strings(&mut payload.0);
    if bytes > MAX_RECORD_BYTES {
        elide_bulk_members(&mut payload.0);
    }
}

pub(super) fn parse_and_elide(raw: &str) -> Payload {
    let mut payload = parse(raw);
    redact_and_elide(&mut payload, raw.len());
    payload
}

// Call briefs and delivery capabilities belong to their private call store,
// not the general RPC diagnostic journal (including response-only envelopes).
pub(super) fn redact_call_details(value: &mut Value) {
    match value {
        Value::Object(map) => {
            if matches!(
                map.get("method").and_then(Value::as_str),
                Some(
                    "dictation/host/result"
                        | "dictation/host/transcribe"
                        | "dictation/transcribe"
                        | "dictation/playback/read"
                )
            ) {
                for field in ["params", "request"] {
                    if let Some(value) = map.get_mut(field) {
                        *value = json!({"_redacted": true});
                    }
                }
            }
            if matches!(
                map.get("method").and_then(Value::as_str),
                Some("sessions/conversations/search" | "sessions/conversations/searchByMeaning")
            ) {
                for field in ["params", "request"] {
                    if let Some(Value::Object(params)) = map.get_mut(field)
                        && let Some(query) = params.get_mut("query")
                    {
                        *query = Value::String("[redacted]".into());
                    }
                }
            }

            if map
                .get("clips")
                .and_then(Value::as_array)
                .is_some_and(|clips| {
                    clips.iter().any(|clip| {
                        clip.get("clientId").is_some()
                            && clip.get("ordinal").is_some()
                            && clip.get("uploadId").is_some()
                            && clip.get("sha256").is_some()
                    })
                })
            {
                *value = json!({"_redacted": true});
                return;
            }
            if map.get("type").and_then(Value::as_str) == Some("rcDictation")
                || map.get("type").and_then(Value::as_str) == Some("localAudio")
                    && map.contains_key("dictation")
            {
                *value = json!({"_redacted": true});
                return;
            }
            if map.get("type").and_then(Value::as_str) == Some("userMessage")
                && map.contains_key("rcDictationDelivery")
            {
                map.remove("content");
            }
            if matches!(
                map.get("type").and_then(Value::as_str),
                Some("dynamicToolCall" | "mcpToolCall" | "imageView")
            ) && map.values().any(crate::files::upload::has_upload_path)
            {
                for key in [
                    "name",
                    "tool",
                    "title",
                    "arguments",
                    "contentItems",
                    "result",
                    "error",
                    "path",
                ] {
                    map.remove(key);
                }
            }
            if map.get("type").and_then(Value::as_str) == Some("audio")
                && let Some(data) = map.get_mut("data")
            {
                *data = json!({"_redacted": true});
            }
            if map.get("type").and_then(Value::as_str) == Some("image")
                && let Some(data) = map.get_mut("data")
                && let Some(encoded) = data.as_str()
            {
                *data = json!({"imageCount": 1, "imageBytes": encoded.len()});
            }
            for (key, member) in map {
                if matches!(
                    key.as_str(),
                    "voipToken"
                        | "apnsToken"
                        | "deviceToken"
                        | "pushToken"
                        | "activityPushToken"
                        | "liveActivityPushToken"
                        | "locationPushToken"
                        | "location_push_token"
                        | "tokenHex"
                        | "brief"
                        | "accessToken"
                        | "refreshToken"
                        | "idToken"
                        | "apiKey"
                        | "authUrl"
                        | "verificationUrl"
                        | "userCode"
                        | "authorizationCode"
                        | "bearer"
                        | "credential"
                        | "_remoteCoderRootPermit"
                ) {
                    *member = Value::String("[redacted]".into());
                } else if key == "tokens" {
                    redact_device_tokens(member);
                } else if key == "to" && member.as_str().is_some_and(|to| to.starts_with('+')) {
                    *member = Value::String("[telephone recipient]".into());
                } else {
                    redact_call_details(member);
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(redact_call_details),
        Value::String(text)
            if text.trim_start().starts_with('{')
                && text.contains("\"content\"")
                && text.contains("\"image\"") =>
        {
            if let Ok(mut nested) = serde_json::from_str::<Value>(text) {
                redact_call_details(&mut nested);
                *value = Value::String(nested.to_string());
            }
        }
        Value::String(text) if text.starts_with("data:audio/") => {
            *value = json!({"_redacted": true});
        }
        Value::String(text) if text.contains("/uploads/") => {
            crate::files::upload::redact_upload_paths(text)
        }
        Value::String(text) if text.starts_with("data:image/") => {
            *value = json!({"imageCount": 1, "imageBytes": text.split_once(',').map_or(0, |(_, data)| data.len())});
        }
        _ => (),
    }
}

pub(super) fn redact_rpc_payload(payload: &mut Payload, method: Option<&str>, request: bool) {
    let Value::Object(map) = &mut payload.0 else {
        return;
    };
    if matches!(
        (request, method),
        (true, Some("visual/state/write"))
            | (false, Some("visual/state/read" | "visual/state/write"))
    ) {
        let field = if request { "params" } else { "result" };
        if let Some(Value::Object(value)) = map.get_mut(field) {
            let bytes = value
                .remove("json")
                .and_then(|json| json.as_str().map(str::len));
            value.retain(|key, _| matches!(key.as_str(), "threadId" | "title" | "revision"));
            value.insert("bytes".into(), json!(bytes));
        }
    } else if matches!(
        method,
        Some("dictation/host/result" | "dictation/transcribe" | "dictation/playback/read")
    ) {
        let field = if request { "params" } else { "result" };
        if let Some(value) = map.get_mut(field) {
            *value = json!({"_redacted": true});
        }
    } else if !request
        && let Some(Value::Object(result)) = map.get_mut("result")
        && result.contains_key("model")
        && let Some(text) = result.get_mut("text")
    {
        *text = Value::String("[redacted]".into());
    }
}

fn redact_device_tokens(value: &mut Value) {
    match value {
        Value::String(_) => *value = Value::String("[redacted]".into()),
        Value::Object(map) => {
            for (key, member) in map {
                if key == "navigation" {
                    redact_call_details(member);
                } else {
                    redact_device_tokens(member);
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(redact_device_tokens),
        _ => (),
    }
}

/// Second trimming rule, applied only to records over [`MAX_RECORD_BYTES`]:
/// the bulk `result`/`params` member becomes a digest stub while the JSON-RPC
/// envelope (id, method, ok) survives, so response correlation still works.
fn elide_bulk_members(value: &mut Value) {
    let Value::Object(map) = value else { return };
    for key in ["result", "params"] {
        if let Some(member) = map.get_mut(key) {
            let serialized = member.to_string();
            if serialized.len() > MAX_STRING_BYTES {
                *member = json!({
                    "_elided": true,
                    "bytes": serialized.len(),
                    "sha256Prefix": sha256_prefix(&serialized),
                });
            }
        }
    }
}

pub(super) fn elide_oversized_event(fields: &mut Value) {
    elide_long_strings(fields);
    let Value::Object(map) = fields else { return };
    let mut sizes: Vec<(String, usize)> = map
        .iter()
        .map(|(key, member)| (key.clone(), key.len() + member.to_string().len()))
        .collect();
    let mut total: usize = sizes.iter().map(|(_, size)| size).sum();
    if total <= MAX_RECORD_BYTES {
        return;
    }
    sizes.retain(|(key, _)| !matches!(key.as_str(), "kind" | "event"));
    sizes.sort_by_key(|(_, size)| std::cmp::Reverse(*size));
    for (key, size) in sizes {
        if total <= MAX_RECORD_BYTES {
            break;
        }
        let Some(member) = map.get_mut(&key) else {
            continue;
        };
        let serialized = member.to_string();
        *member = json!({
            "_elided": true,
            "bytes": serialized.len(),
            "sha256Prefix": sha256_prefix(&serialized),
        });
        total = total - size + key.len() + member.to_string().len();
    }
}

/// Replaces any string over [`MAX_STRING_BYTES`] with a digest stub — the
/// journal's first trimming rule.
fn elide_long_strings(value: &mut Value) {
    match value {
        Value::String(text) if text.len() > MAX_STRING_BYTES => {
            *value = json!({
                "_elided": true,
                "bytes": text.len(),
                "sha256Prefix": sha256_prefix(text),
            });
        }
        Value::Array(items) => items.iter_mut().for_each(elide_long_strings),
        Value::Object(map) => map.values_mut().for_each(elide_long_strings),
        _ => {}
    }
}

fn sha256_prefix(text: &str) -> String {
    let digest = Sha256::digest(text.as_bytes());
    digest
        .iter()
        .take(8)
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

pub(super) fn string_field(payload: &Payload, key: &str) -> Option<String> {
    payload
        .value()
        .get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
}

/// `method`, `threadId` and `turnId` for a notification frame.
pub(super) fn notification_identity(
    payload: &Payload,
) -> (Option<String>, Option<String>, Option<String>) {
    let method = string_field(payload, "method");
    let Some(params) = payload.value().get("params") else {
        return (method, None, None);
    };
    let thread_id = params
        .get("threadId")
        .and_then(Value::as_str)
        .or_else(|| {
            params
                .get("thread")
                .and_then(|thread| thread.get("id"))
                .and_then(Value::as_str)
        })
        .map(str::to_string);
    let turn_id = params
        .get("turnId")
        .and_then(Value::as_str)
        .or_else(|| {
            params
                .get("turn")
                .and_then(|turn| turn.get("id"))
                .and_then(Value::as_str)
        })
        .map(str::to_string);
    (method, thread_id, turn_id)
}

/// Thread id carried by a request's params, so `--thread` also finds the RPCs
/// that acted on a thread.
pub(super) fn rpc_thread_id(message: &Value) -> Option<String> {
    message
        .get("params")?
        .get("threadId")
        .and_then(Value::as_str)
        .map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn even_small_inline_images_never_reach_the_journal() {
        for raw in [
            json!({"method":"device/tool/result","params":{"content":[{"type":"image","mimeType":"image/jpeg","data":"private-photo"}]}}),
            json!({"result":{"contentItems":[{"type":"inputImage","imageUrl":"data:image/jpeg;base64,private-photo"}]}}),
            json!({"result":{"content":[{"type":"text","text":json!({"content":[{"type":"image","data":"private-photo","mimeType":"image/jpeg"}]}).to_string()}]}}),
        ] {
            let parsed = parse_and_elide(&raw.to_string());
            let text = parsed.value().to_string();
            assert!(!text.contains("private-photo"));
            assert!(text.contains("imageBytes"));
            assert!(text.contains("13"));
        }
    }

    #[test]
    fn cluster_credentials_are_redacted_in_requests_and_receipts() {
        let mut value = json!({"method":"cluster/accept","params":{"credential":"rcp1.private"},"result":{"credential":"rcp1.reply"}});
        redact_call_details(&mut value);
        assert_eq!(value["params"]["credential"], "[redacted]");
        assert_eq!(value["result"]["credential"], "[redacted]");
    }

    #[test]
    fn call_capabilities_and_briefs_are_redacted_in_requests_and_responses() {
        let payload = parse_and_elide(&json!({"id": 1, "params": {
            "voipToken": "private-token", "_remoteCoderRootPermit":"private-permit", "request": {"to": "+46000001709", "brief": {"context": "private context"}}
        }, "result": {"to": "+46000001709", "callId": "call-id"}}).to_string());
        let encoded = payload.value().to_string();
        for private in [
            "private-token",
            "private-permit",
            "+46000001709",
            "private context",
        ] {
            assert!(!encoded.contains(private));
        }
        assert_eq!(payload.value()["result"]["callId"], "call-id");
    }

    #[test]
    fn device_registration_tokens_are_redacted() {
        let params: Value = serde_json::from_str(include_str!(
            "../../../../protocol-fixtures/devices/register.json"
        ))
        .expect("fixture");
        let payload = parse_and_elide(
            &json!({"id": 1, "method": "devices/register", "params": params}).to_string(),
        );
        let encoded = payload.value().to_string();
        for kind in ["a1", "a2", "a3", "a4"] {
            assert!(!encoded.contains(&kind.repeat(32)));
        }
        assert_eq!(
            payload.value()["params"]["tokens"]["location"]["navigation"]["eventBaseUrl"],
            "https://gateway.example"
        );
    }

    #[test]
    fn strings_over_the_limit_are_replaced_by_a_digest_stub() {
        let long = "a".repeat(MAX_STRING_BYTES + 1);
        let short = "b".repeat(MAX_STRING_BYTES);
        let mut value = json!({
            "params": { "image": long, "text": short, "items": [{ "nested": "c".repeat(MAX_STRING_BYTES + 5) }] }
        });
        elide_long_strings(&mut value);

        let elided = &value["params"]["image"];
        assert_eq!(elided["_elided"], json!(true));
        assert_eq!(elided["bytes"], json!(MAX_STRING_BYTES + 1));
        assert_eq!(elided["sha256Prefix"].as_str().expect("prefix").len(), 16);
        assert_eq!(value["params"]["text"], json!(short));
        assert_eq!(
            value["params"]["items"][0]["nested"]["_elided"],
            json!(true)
        );
    }
}

#[cfg(test)]
mod search_privacy_tests {
    use super::*;

    #[test]
    fn conversation_query_text_never_enters_the_rpc_journal() {
        for method in [
            "sessions/conversations/search",
            "sessions/conversations/searchByMeaning",
        ] {
            for raw in [
                json!({"method":method,"params":{"query":"private search words","limit":30}}),
                json!({"method":"agent/cluster/dispatch","params":{"method":method,"request":{"query":"private search words","limit":30}}}),
            ] {
                let payload = parse_and_elide(&raw.to_string());
                let stored = payload.value().to_string();
                assert!(!stored.contains("private search words"));
                assert!(stored.contains("[redacted]") && stored.contains("limit"));
            }
        }
    }
}

#[cfg(test)]
mod dictation_privacy_tests {
    use super::*;

    #[test]
    fn dictation_alternates_and_recording_paths_do_not_enter_diagnostics() {
        let path = "/home/user/.remote-coder/uploads/e845c974-bd89-4d35-9184-5081a022dff5/clip.wav";
        let raw = json!({
            "input":[
                {"type":"rcDictation","text":"private alternate"},
                {"type":"localAudio","path":path,"dictation":{"text":"private alternate"}}
            ],
            "item":{"type":"userMessage","content":[{"type":"text","text":"private alternate"}],
                    "rcDictationDelivery":[{"ordinal":0,"mode":"file"}]},
            "steps":[
                {"type":"dynamicToolCall","tool":"Reading clip.wav","arguments":{"Path":path},
                 "contentItems":[{"type":"inputText","text":"private alternate"}]},
                {"type":"dynamicToolCall","tool":"Read notes","arguments":{"Path":"/workspace/notes.md"},
                 "contentItems":[{"type":"inputText","text":"ordinary result"}]},
                {"type":"userMessage","content":[{"type":"text","text":"ordinary prompt"}]}
            ],
            "arguments":format!("Open the recording with read_file: {path}"),
            "command":format!("cmp '{path}' '{path}' && echo done"),
            "returnedAudio":"data:audio/wav;base64,riffBytes"
        });
        let payload = parse_and_elide(&raw.to_string());
        let stored = payload.value().to_string();
        assert_eq!(
            payload.value()["command"],
            "cmp '[uploaded file]' '[uploaded file]' && echo done"
        );
        for secret in [path, "clip.wav", "private alternate", "riffBytes"] {
            assert!(!stored.contains(secret));
        }
        assert!(stored.contains("ordinary prompt"));
        assert!(stored.contains("ordinary result"));
        assert_eq!(
            payload.value()["item"]["rcDictationDelivery"][0]["mode"],
            "file"
        );
    }
}
