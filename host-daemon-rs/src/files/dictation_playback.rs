mod wave;

use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use super::upload::{StoredUpload, UploadId, UploadStatus, UploadStore};
use crate::rpc::{RpcError, RpcResult, error::RpcCode};
use crate::storage::private_state;

const MAX_CLIENT_IDS: usize = 64;
const MAX_ID_BYTES: usize = 512;
const MAX_SEND_CLIPS: usize = 64;
const MAX_SENDS: usize = 2048;
const MAX_LEDGER_BYTES: usize = 2 * 1024 * 1024;
const WAVE_SCAN_BYTES_PER_SEND: u64 = 64 * 1024 * 1024;

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Reference {
    upload_id: String,
    sha256: String,
}

impl Reference {
    pub(crate) fn is_valid(&self) -> bool {
        UploadId::parse(&self.upload_id).is_some_and(|id| id.as_str() == self.upload_id)
            && self.sha256.len() == 64
            && self
                .sha256
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    }

    pub(crate) fn upload_id(&self) -> &str {
        &self.upload_id
    }

    pub(crate) fn sha256(&self) -> &str {
        &self.sha256
    }

    fn available(&self, store: &UploadStore) -> Option<StoredUpload> {
        let id = UploadId::parse(&self.upload_id)?;
        match store.dictation_status(&id).ok()? {
            UploadStatus::Stored(upload) if upload.sha256 == self.sha256 => Some(upload),
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ReadRequest {
    Sent(SentRequest),
    Draft(DraftRequest),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct DraftRequest {
    upload_id: String,
    sha256: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SentRequest {
    thread_id: String,
    client_ids: Vec<String>,
}

fn bounded_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_ID_BYTES
}

fn client_key(id: &str) -> String {
    if crate::ids::is_session_uuid(id) {
        id.to_ascii_lowercase()
    } else {
        id.to_owned()
    }
}

fn invalid_request() -> RpcError {
    RpcError::new(RpcCode::InvalidParams, "Invalid dictation playback request")
}

fn unavailable() -> RpcError {
    RpcError::new(
        RpcCode::Unavailable,
        "Dictation playback metadata is unavailable",
    )
}

pub(crate) fn is_standalone(input: &[Value]) -> bool {
    let mut found = false;
    for part in input {
        match part["type"].as_str() {
            Some("rcDictation") if !found => found = true,
            Some("text")
                if part["text"]
                    .as_str()
                    .is_some_and(|text| text.trim().is_empty())
                    && ["textElements", "text_elements"].into_iter().all(|field| {
                        part.get(field)
                            .is_none_or(|value| value.as_array().is_some_and(Vec::is_empty))
                    }) => {}
            _ => return false,
        }
    }
    found
}

pub(crate) struct Binding {
    thread_id: String,
    client_key: String,
    references: Vec<Reference>,
    standalone: bool,
}

impl Binding {
    pub(crate) fn new<'a>(
        thread: &str,
        client: &str,
        standalone: bool,
        references: impl Iterator<Item = &'a Reference>,
    ) -> Option<Self> {
        if !bounded_id(thread) || !bounded_id(client) {
            return None;
        }
        let references = references
            .take(MAX_SEND_CLIPS + 1)
            .cloned()
            .collect::<Vec<_>>();
        if references.is_empty() || references.len() > MAX_SEND_CLIPS {
            return None;
        }
        Some(Self {
            thread_id: thread.to_owned(),
            client_key: client_key(client),
            references,
            standalone,
        })
    }

    pub(crate) fn from_params(params: &Value) -> Option<Self> {
        let input = params["input"].as_array()?;
        let parts = input.iter().filter(|part| part["type"] == "rcDictation");
        let references = parts
            .take(MAX_SEND_CLIPS + 1)
            .map(Reference::deserialize)
            .collect::<Result<Vec<_>, _>>()
            .ok()?;
        Self::new(
            params["threadId"].as_str()?,
            params["clientUserMessageId"].as_str()?,
            is_standalone(input),
            references.iter(),
        )
    }
}

#[derive(Clone, Deserialize, Serialize)]
struct SendManifest {
    thread_id: String,
    client_key: String,
    fingerprint: Option<String>,
    standalone: bool,
    clips: Vec<SavedClip>,
}

#[derive(Clone, Deserialize, Serialize)]
struct SavedClip {
    ordinal: usize,
    reference: Reference,
    bytes: u64,
    wave: Option<wave::Wave>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Clip<'a> {
    client_id: &'a str,
    ordinal: usize,
    upload_id: &'a str,
    sha256: &'a str,
    path: String,
    bytes: u64,
    standalone: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    duration_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    levels: Option<Vec<f32>>,
}

impl<'a> Clip<'a> {
    fn new(
        client_id: &'a str,
        ordinal: usize,
        reference: &'a Reference,
        upload: StoredUpload,
        standalone: bool,
        wave: Option<&wave::Wave>,
    ) -> Option<Self> {
        Some(Self {
            client_id,
            ordinal,
            upload_id: &reference.upload_id,
            sha256: &reference.sha256,
            path: upload.path.into_os_string().into_string().ok()?,
            bytes: upload.bytes,
            standalone,
            duration_ms: wave.map(|wave| wave.duration_ms),
            levels: wave.map(|wave| {
                wave.peaks
                    .iter()
                    .map(|&peak| f32::from(peak) / 32768.0)
                    .collect()
            }),
        })
    }
}

pub(crate) struct Playback {
    path: PathBuf,
    state: Arc<Mutex<Option<VecDeque<SendManifest>>>>,
    writers: Arc<tokio::sync::Semaphore>,
}

impl Playback {
    pub(crate) fn new(path: PathBuf) -> Self {
        if private_state::remove_dead_writer_temporaries(&path).is_err() {
            tracing::warn!("Could not clean abandoned dictation playback metadata");
        }
        Self {
            path,
            state: Arc::default(),
            writers: Arc::new(tokio::sync::Semaphore::new(4)),
        }
    }

    async fn with_ledger<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Path, &mut Option<VecDeque<SendManifest>>) -> anyhow::Result<T>
        + Send
        + 'static,
    ) -> anyhow::Result<T> {
        let path = self.path.clone();
        let mut state = self.state.clone().lock_owned().await;
        tokio::task::spawn_blocking(move || {
            if state.is_none() {
                *state = Some(load(&path)?);
            }
            work(&path, &mut state)
        })
        .await?
    }

    pub(crate) async fn reserve_writer(&self) -> tokio::sync::OwnedSemaphorePermit {
        self.writers
            .clone()
            .acquire_owned()
            .await
            .expect("playback writer admission stays open")
    }

    pub(crate) async fn record(&self, uploads: &UploadStore, binding: Option<Binding>) {
        let Some(binding) = binding else { return };
        let uploads = uploads.clone();
        let Ok(manifest) = tokio::task::spawn_blocking(move || bind(binding, &uploads)).await
        else {
            tracing::warn!("Could not prepare dictation playback metadata");
            return;
        };
        if self
            .with_ledger(move |path, state| {
                let next = state.as_mut().expect("loaded playback ledger");
                if let Some(send) = next.iter_mut().find(|send| {
                    send.thread_id == manifest.thread_id && send.client_key == manifest.client_key
                }) {
                    if send.fingerprint.is_none() || send.fingerprint == manifest.fingerprint {
                        return Ok(());
                    }
                    send.fingerprint = None;
                    send.clips.clear();
                } else {
                    next.push_back(manifest);
                }
                let result = trim(next, MAX_SENDS, MAX_LEDGER_BYTES)
                    .and_then(|bytes| private_state::replace(path, &bytes));
                if result.is_err() {
                    *state = None;
                }
                result
            })
            .await
            .is_err()
        {
            tracing::warn!("Could not save dictation playback metadata");
        }
    }

    pub(crate) async fn read(uploads: Option<&UploadStore>, params: Value) -> RpcResult {
        let request = serde_json::from_value(params).map_err(|_| invalid_request())?;
        match request {
            ReadRequest::Draft(draft) => {
                let reference = Reference {
                    upload_id: draft.upload_id,
                    sha256: draft.sha256,
                };
                if !reference.is_valid() {
                    return Err(invalid_request());
                }
                let Some(uploads) = uploads.cloned() else {
                    return Ok(json!({"clips": []}));
                };
                tokio::task::spawn_blocking(move || {
                    let clip = reference.available(&uploads).and_then(|upload| {
                        let wave = if upload.bytes <= WAVE_SCAN_BYTES_PER_SEND {
                            wave::inspect(&upload).ok()?
                        } else {
                            None
                        };
                        Clip::new("", 0, &reference, upload, false, wave.as_ref())
                    });
                    Ok(json!({"clips": clip.into_iter().collect::<Vec<_>>() }))
                })
                .await
                .map_err(|_| unavailable())?
            }
            ReadRequest::Sent(sent) => {
                let mut unique = HashSet::new();
                if !bounded_id(&sent.thread_id)
                    || sent.client_ids.len() > MAX_CLIENT_IDS
                    || !sent
                        .client_ids
                        .iter()
                        .all(|id| bounded_id(id) && unique.insert(client_key(id)))
                {
                    return Err(invalid_request());
                }
                let Some(uploads) = uploads else {
                    return Ok(json!({"clips": []}));
                };
                let store = uploads.clone();
                uploads
                    .playback()
                    .with_ledger(move |_, state| {
                        let sends = state.as_ref().expect("loaded playback ledger");
                        let mut clips = Vec::new();
                        for id in &sent.client_ids {
                            let key = client_key(id);
                            if let Some(send) = sends.iter().find(|send| {
                                send.thread_id == sent.thread_id && send.client_key == key
                            }) {
                                clips.extend(send.clips.iter().filter_map(|clip| {
                                    let upload = clip
                                        .reference
                                        .available(&store)
                                        .filter(|upload| upload.bytes == clip.bytes)?;
                                    Clip::new(
                                        id,
                                        clip.ordinal,
                                        &clip.reference,
                                        upload,
                                        send.standalone,
                                        clip.wave.as_ref(),
                                    )
                                }));
                            }
                        }
                        Ok(json!({"clips": clips}))
                    })
                    .await
                    .map_err(|_| unavailable())
            }
        }
    }
}

fn load(path: &Path) -> anyhow::Result<VecDeque<SendManifest>> {
    let contents = private_state::read_bounded(path, MAX_LEDGER_BYTES as u64)
        .map_err(|_| anyhow::anyhow!("reading playback ledger failed"))?;
    let Some(contents) = contents else {
        return Ok(VecDeque::new());
    };
    let sends: VecDeque<SendManifest> = serde_json::from_slice(&contents)?;
    anyhow::ensure!(sends.len() <= MAX_SENDS, "too many playback records");
    Ok(sends)
}

fn trim(
    sends: &mut VecDeque<SendManifest>,
    max_sends: usize,
    max_bytes: usize,
) -> anyhow::Result<Vec<u8>> {
    while sends.len() > max_sends {
        sends.pop_front();
    }
    loop {
        let bytes = serde_json::to_vec(sends)?;
        if bytes.len() <= max_bytes {
            return Ok(bytes);
        }
        anyhow::ensure!(
            sends.pop_front().is_some(),
            "playback ledger limit is too small"
        );
    }
}

fn bind(binding: Binding, uploads: &UploadStore) -> SendManifest {
    let fingerprint = crate::ids::sha256_hex(
        serde_json::to_vec(&(binding.standalone, &binding.references))
            .expect("serializable upload references"),
    );
    let mut remaining = WAVE_SCAN_BYTES_PER_SEND;
    let clips = binding
        .references
        .into_iter()
        .enumerate()
        .filter_map(|(ordinal, reference)| {
            let upload = reference.available(uploads)?;
            let wave = if upload.bytes <= remaining {
                remaining -= upload.bytes;
                wave::inspect(&upload).ok()?
            } else {
                None
            };
            Some(SavedClip {
                ordinal,
                reference,
                bytes: upload.bytes,
                wave,
            })
        })
        .collect();
    SendManifest {
        thread_id: binding.thread_id,
        client_key: binding.client_key,
        fingerprint: Some(fingerprint),
        standalone: binding.standalone,
        clips,
    }
}

#[cfg(test)]
mod tests;
