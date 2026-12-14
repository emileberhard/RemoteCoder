use std::io::{self, Read};
use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::files::upload::{StoredUpload, UploadError, UploadId, UploadStatus, UploadStore};
use crate::rpc::{RpcError, error::RpcCode};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Dictation {
    pub(crate) text: String,
    #[serde(flatten)]
    reference: crate::files::dictation_playback::Reference,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Delivery {
    ordinal: usize,
    mode: Mode,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Mode {
    File,
    Text,
}

impl Delivery {
    pub(crate) fn file(ordinal: usize) -> Self {
        Self {
            ordinal,
            mode: Mode::File,
            reason: None,
        }
    }

    pub(crate) fn text(ordinal: usize, reason: &str) -> Self {
        Self {
            ordinal,
            mode: Mode::Text,
            reason: Some(reason.to_owned()),
        }
    }
    pub(crate) fn apply_limit(&mut self, ordinal: usize) {
        if matches!(self.mode, Mode::File) {
            *self = Self::text(ordinal, "providerLimit");
        }
    }
}

pub(crate) fn has_parts(input: &[Value]) -> bool {
    input.iter().any(|part| part["type"] == "rcDictation")
}

impl Dictation {
    pub(crate) fn parse(part: &Value) -> Result<Self, RpcError> {
        let parsed: Self = serde_json::from_value(part.clone()).map_err(|_| invalid_binding())?;
        if parsed.text.trim().is_empty() || !parsed.reference.is_valid() {
            return Err(invalid_binding());
        }
        Ok(parsed)
    }

    pub(crate) fn reference(&self) -> &crate::files::dictation_playback::Reference {
        &self.reference
    }

    pub(crate) fn resolve(
        &self,
        store: Option<&UploadStore>,
    ) -> Result<Option<StoredUpload>, RpcError> {
        let Some(store) = store else { return Ok(None) };
        let id = UploadId::parse(self.reference.upload_id()).ok_or_else(invalid_binding)?;
        let status = store.dictation_status(&id).map_err(|error| {
            if matches!(error, UploadError::HashMismatch) {
                invalid_binding()
            } else {
                upload_unavailable()
            }
        })?;
        match status {
            UploadStatus::Stored(upload) if upload.sha256 == self.reference.sha256() => {
                Ok(Some(upload))
            }
            UploadStatus::Absent => Ok(None),
            UploadStatus::Stored(_) | UploadStatus::Incomplete { .. } => Err(invalid_binding()),
        }
    }

    pub(crate) fn codex_part(&self, path: PathBuf) -> Result<Value, RpcError> {
        let path = path.to_str().ok_or_else(upload_unavailable)?;
        Ok(json!({"type":"localAudio","path":path,
            "dictation":{"text":self.text,"sha256":self.reference.sha256()}}))
    }

    pub(crate) fn unavailable_path(&self, store: &UploadStore) -> PathBuf {
        store.unavailable_dictation_path(self.reference.upload_id())
    }
}

pub(crate) fn invalid_binding() -> RpcError {
    RpcError::new(RpcCode::InvalidParams, "Invalid dictation upload binding")
}

pub(crate) fn upload_unavailable() -> RpcError {
    RpcError::new(RpcCode::Unavailable, "Could not read the dictation upload")
}

pub(crate) enum WavStatus {
    Missing,
    Unsupported,
    Verified,
}

pub(crate) fn verified_wav(upload: &StoredUpload) -> Result<WavStatus, RpcError> {
    let mut file = match std::fs::File::open(&upload.path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(WavStatus::Missing),
        Err(_) => return Err(upload_unavailable()),
    };
    let mut hash = Sha256::new();
    let mut buffer = [0; 64 * 1024];
    let mut remaining = upload.bytes;
    let mut header = [0; 12];
    let mut header_bytes = 0;
    while remaining > 0 {
        let capacity = remaining.min(buffer.len() as u64) as usize;
        let size = file
            .read(&mut buffer[..capacity])
            .map_err(|_| upload_unavailable())?;
        if size == 0 {
            return Err(invalid_binding());
        }
        let copied = (header.len() - header_bytes).min(size);
        header[header_bytes..header_bytes + copied].copy_from_slice(&buffer[..copied]);
        header_bytes += copied;
        hash.update(&buffer[..size]);
        remaining -= size as u64;
    }
    if file
        .read(&mut buffer[..1])
        .map_err(|_| upload_unavailable())?
        > 0
        || crate::ids::lower_hex(&hash.finalize()) != upload.sha256
    {
        return Err(invalid_binding());
    }
    if &header[..4] == b"RIFF" && &header[8..] == b"WAVE" {
        Ok(WavStatus::Verified)
    } else {
        Ok(WavStatus::Unsupported)
    }
}

#[cfg(test)]
pub(crate) async fn store_fixture(
    store: &UploadStore,
    bytes: &'static [u8],
) -> (Value, StoredUpload) {
    use crate::files::upload::{Append, Appended, Declaration};

    let id = UploadId::random();
    let sha256 = crate::ids::lower_hex(&Sha256::digest(bytes));
    let body = futures_util::stream::iter([Ok::<_, std::convert::Infallible>(
        axum::body::Bytes::from_static(bytes),
    )]);
    let length = bytes.len() as u64;
    let Appended::Stored(upload) = store
        .append(
            &id,
            Declaration {
                name: "dictation.wav",
                length,
                sha256: &sha256,
            },
            Append {
                offset: 0,
                content_length: length,
            },
            body,
        )
        .await
        .unwrap()
    else {
        panic!("expected a completed upload")
    };
    (
        json!({"type":"rcDictation", "text":"private alternate", "uploadId":id.as_str(), "sha256":sha256}),
        upload,
    )
}
