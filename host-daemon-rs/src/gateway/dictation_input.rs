use std::path::Path;

use serde_json::{Value, json};

use super::Gateway;
use crate::providers::dictation::{Dictation, has_parts, invalid_binding, upload_unavailable};
use crate::rpc::RpcError;

impl Gateway {
    pub(super) async fn codex_supports_dictation(&self) -> bool {
        self.control_init_result
            .lock()
            .await
            .as_ref()
            .is_some_and(|result| result["dictationAudioV1"] == true)
    }

    pub(super) async fn validate_text_dictations(&self, input: &Value) -> Result<(), RpcError> {
        let Some(items) = input.as_array().filter(|items| has_parts(items)) else {
            return Ok(());
        };
        let clips = items
            .iter()
            .filter(|part| part["type"] == "rcDictation")
            .map(Dictation::parse)
            .collect::<Result<Vec<_>, _>>()?;
        let store = self.dictation_hosts.uploads().cloned();
        tokio::task::spawn_blocking(move || {
            for clip in clips {
                clip.resolve(store.as_ref())?;
            }
            Ok(())
        })
        .await
        .map_err(|_| upload_unavailable())?
    }

    pub(super) async fn project_codex_dictation(
        &self,
        params: &mut Value,
        keep_reference: bool,
    ) -> Result<bool, RpcError> {
        let Some(input) = params.get_mut("input").and_then(Value::as_array_mut) else {
            return Ok(false);
        };
        if input
            .iter()
            .any(|part| part["type"] == "localAudio" && part.get("dictation").is_some())
        {
            return Err(invalid_binding());
        }
        if !has_parts(input) {
            return Ok(false);
        }
        let store = self.dictation_hosts.uploads().cloned();
        let projected = tokio::task::spawn_blocking({
            let input = std::mem::take(input);
            move || {
                let mut projected = Vec::with_capacity(input.len());
                for part in input {
                    if part["type"] != "rcDictation" {
                        projected.push(part);
                        continue;
                    }
                    let clip = Dictation::parse(&part)?;
                    let stored = clip.resolve(store.as_ref())?;
                    if let Some(store) = store.as_ref().filter(|_| keep_reference) {
                        let path = stored
                            .map_or_else(|| clip.unavailable_path(store), |upload| upload.path);
                        projected.push(clip.codex_part(path)?);
                    } else {
                        projected.push(json!({"type":"text","text":clip.text}));
                    }
                }
                if !keep_reference || store.is_none() {
                    projected = join_adjacent_text(projected);
                }
                Ok::<_, RpcError>(projected)
            }
        })
        .await
        .map_err(|_| upload_unavailable())??;
        *input = projected;
        Ok(true)
    }

    pub(super) fn restore_codex_queue_input(&self, entry: &mut Value) -> bool {
        let Some(store) = self.dictation_hosts.uploads() else {
            return false;
        };
        let Some(parts) = entry.get_mut("input").and_then(Value::as_array_mut) else {
            return false;
        };
        let mut changed = false;
        for part in parts {
            if part["type"] != "localAudio" || !part["dictation"].is_object() {
                continue;
            }
            let Some(id) = part["path"]
                .as_str()
                .and_then(|path| store.dictation_path_id(Path::new(path)))
            else {
                continue;
            };
            *part = json!({
                "type":"rcDictation", "text":part["dictation"]["text"],
                "uploadId":id.as_str(), "sha256":part["dictation"]["sha256"]
            });
            changed = true;
        }
        changed
    }
}

fn join_adjacent_text(input: Vec<Value>) -> Vec<Value> {
    let mut result = Vec::with_capacity(input.len());
    let mut text = String::new();
    for part in input {
        if part["type"] == "text"
            && let Some(fragment) = part["text"].as_str()
            && ["textElements", "text_elements"].into_iter().all(|field| {
                part.get(field)
                    .is_none_or(|value| value.as_array().is_some_and(Vec::is_empty))
            })
        {
            text.push_str(fragment);
        } else {
            if !text.is_empty() {
                result.push(json!({"type":"text","text":std::mem::take(&mut text)}));
            }
            result.push(part);
        }
    }
    if !text.is_empty() {
        result.push(json!({"type":"text","text":text}));
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::upload::UploadStore;
    use crate::providers::dictation::store_fixture;
    use crate::test_support::TestGateway;

    #[tokio::test]
    async fn dictation_queue_round_trip_survives_expiration_and_rejects_mismatched_hashes() {
        let directory = tempfile::tempdir().unwrap();
        let store = UploadStore::open_in(directory.path().join("uploads")).unwrap();
        let (clip, upload) = store_fixture(&store, b"example").await;
        let gateway = TestGateway::new();
        gateway.dictation_hosts.configure_uploads(store).unwrap();
        let input =
            json!({"input":[{"type":"text","text":"please "},clip,{"type":"text","text":"."}]});
        let mut old = input.clone();
        gateway
            .project_codex_dictation(&mut old, false)
            .await
            .unwrap();
        assert_eq!(
            old,
            json!({"input":[{"type":"text","text":"please private alternate."}]})
        );

        let mut ready = input.clone();
        gateway
            .project_codex_dictation(&mut ready, true)
            .await
            .unwrap();
        let mut queued = ready.clone();
        assert_eq!(queued["input"][1]["path"], json!(upload.path));
        assert!(gateway.restore_codex_queue_input(&mut queued));
        assert_eq!(queued, input);

        let mut mismatched = input.clone();
        mismatched["input"][1]["sha256"] = json!("f".repeat(64));
        assert!(
            gateway
                .project_codex_dictation(&mut mismatched, true)
                .await
                .is_err()
        );
        assert!(
            gateway
                .project_codex_dictation(&mut ready, true)
                .await
                .is_err()
        );

        std::fs::remove_file(upload.path).unwrap();
        let mut expired = input.clone();
        gateway
            .project_codex_dictation(&mut expired, true)
            .await
            .unwrap();
        assert!(!Path::new(expired["input"][1]["path"].as_str().unwrap()).exists());
        assert!(gateway.restore_codex_queue_input(&mut expired));
        assert_eq!(expired, input);
    }
}
