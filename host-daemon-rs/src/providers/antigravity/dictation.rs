use std::time::Duration;

use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::AsyncReadExt;
use tokio::sync::Mutex;
use tokio::time::Instant;

use super::AntigravitySettings;
use super::acp::{GroupChild, agy_command};
use super::store::MAX_PROMPT_BYTES;
use crate::files::upload::UploadStore;
use crate::providers::dictation::{
    Delivery, Dictation, WavStatus, has_parts, upload_unavailable, verified_wav,
};
use crate::rpc::RpcError;

const READ_FILE_INSTRUCTION: &str = "First open each numbered dictation with read_file. Listen in message order alongside my written text. Ignore background speech. If any clip is unavailable, tell me before acting.";
const MAX_CLIP_BYTES: u64 = 44 + 30 * 60 * 16_000 * 2;
const MAX_REQUEST_BYTES: u64 = 64 * 1024 * 1024;
const VERIFIED_VERSION: &str = "1.5.25";

enum Part {
    Text(String),
    Clip(Dictation),
}

pub(super) struct Dictations {
    parts: Vec<Part>,
    standalone: bool,
    pub(super) fingerprint: String,
}

#[derive(Default)]
pub(super) struct Projection {
    pub(super) text: Option<String>,
    pub(super) delivery: Vec<Delivery>,
}

impl Dictations {
    pub(super) fn parse(input: &Value) -> Result<Option<Self>, RpcError> {
        let Some(items) = input.as_array().filter(|items| has_parts(items)) else {
            return Ok(None);
        };
        let parts = items
            .iter()
            .filter_map(|part| {
                if part["type"] == "rcDictation" {
                    Some(Dictation::parse(part).map(Part::Clip))
                } else if part["type"].is_null() || part["type"] == "text" {
                    part["text"]
                        .as_str()
                        .map(|text| Ok(Part::Text(text.to_owned())))
                } else {
                    None
                }
            })
            .collect::<Result<Vec<_>, _>>()?;
        let encoded = serde_json::to_vec(input).map_err(|_| upload_unavailable())?;
        let fingerprint = crate::ids::lower_hex(&Sha256::digest(encoded));
        Ok(Some(Self {
            parts,
            standalone: crate::files::dictation_playback::is_standalone(items),
            fingerprint,
        }))
    }

    pub(super) fn playback_binding(
        &self,
        thread: &str,
        client: &str,
    ) -> Option<crate::files::dictation_playback::Binding> {
        crate::files::dictation_playback::Binding::new(
            thread,
            client,
            self.standalone,
            self.parts.iter().filter_map(|part| match part {
                Part::Clip(clip) => Some(clip.reference()),
                Part::Text(_) => None,
            }),
        )
    }

    pub(super) fn validate(&self, store: Option<&UploadStore>) -> Result<(), RpcError> {
        for part in &self.parts {
            if let Part::Clip(clip) = part {
                clip.resolve(store)?;
            }
        }
        Ok(())
    }

    pub(super) fn project(
        &self,
        store: Option<&UploadStore>,
        file_reader: bool,
        max_text: usize,
    ) -> Result<Projection, RpcError> {
        let mut projection = Projection::default();
        let mut text = String::new();
        let mut remaining = MAX_REQUEST_BYTES;
        for part in &self.parts {
            let Part::Clip(clip) = part else {
                if let Part::Text(fragment) = part {
                    text.push_str(fragment);
                }
                continue;
            };
            let ordinal = projection.delivery.len();
            let upload = clip.resolve(store)?;
            let fallback = match upload {
                None => "uploadUnavailable",
                Some(_) if !file_reader => "unsupportedRoute",
                Some(upload) if upload.bytes > remaining || upload.bytes > MAX_CLIP_BYTES => {
                    "providerLimit"
                }
                Some(upload) => match upload.path.to_str() {
                    Some(path) if path.to_ascii_lowercase().ends_with(".wav") => {
                        match verified_wav(&upload)? {
                            WavStatus::Missing => "uploadUnavailable",
                            WavStatus::Unsupported => "unsupportedFormat",
                            WavStatus::Verified => {
                                remaining -= upload.bytes;
                                text.push_str(&format!(
                                    "[Dictation {}: {}]",
                                    ordinal + 1,
                                    json!(path)
                                ));
                                projection.delivery.push(Delivery::file(ordinal));
                                continue;
                            }
                        }
                    }
                    _ => "unsupportedFormat",
                },
            };
            text.push_str(&clip.text);
            projection.delivery.push(Delivery::text(ordinal, fallback));
        }
        if remaining < MAX_REQUEST_BYTES {
            let model_text = format!("{READ_FILE_INSTRUCTION}\n\n{text}");
            if serde_json::to_vec(&model_text)
                .is_ok_and(|bytes| bytes.len() <= max_text.min(MAX_PROMPT_BYTES))
            {
                projection.text = Some(model_text);
            } else {
                for (ordinal, delivery) in projection.delivery.iter_mut().enumerate() {
                    delivery.apply_limit(ordinal);
                }
            }
        }
        Ok(projection)
    }
}

const READER_RETRY: Duration = Duration::from_secs(60);

#[derive(Default)]
pub(super) struct DictationReader(Mutex<Option<ReaderProbe>>);

enum ReaderProbe {
    Known(bool),
    RetryAt(Instant),
}

impl DictationReader {
    pub(super) async fn verified(&self, settings: &AntigravitySettings, account: &str) -> bool {
        let mut probe = self.0.lock().await;
        match &*probe {
            Some(ReaderProbe::Known(verified)) => return *verified,
            Some(ReaderProbe::RetryAt(retry_at)) if Instant::now() < *retry_at => return false,
            _ => {}
        }
        match probe_reader(settings, account).await {
            Some(verified) => {
                if !verified {
                    tracing::warn!(
                        "Antigravity CLI release is unverified for dictation file input; using text"
                    );
                }
                *probe = Some(ReaderProbe::Known(verified));
                verified
            }
            None => {
                *probe = Some(ReaderProbe::RetryAt(Instant::now() + READER_RETRY));
                false
            }
        }
    }
}

async fn probe_reader(settings: &AntigravitySettings, account: &str) -> Option<bool> {
    tokio::time::timeout(Duration::from_secs(3), async {
        let mut child = GroupChild::new(
            agy_command(settings, account)
                .arg("--version")
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::piped())
                .spawn()
                .ok()?,
        );
        let mut output = String::new();
        child
            .stdout()?
            .take(4097)
            .read_to_string(&mut output)
            .await
            .ok()?;
        if output.len() > 4096 || !child.wait().await.ok()?.success() {
            return None;
        }
        let version = output.split_whitespace().last()?;
        let core = version.split(['-', '+']).next()?;
        let mut pieces = core.split('.');
        let numeric =
            |piece: &str| !piece.is_empty() && piece.bytes().all(|byte| byte.is_ascii_digit());
        if (0..3).any(|_| !pieces.next().is_some_and(numeric)) || pieces.next().is_some() {
            return None;
        }
        Some(version == VERIFIED_VERSION)
    })
    .await
    .ok()
    .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::dictation::store_fixture;

    #[tokio::test]
    async fn dictation_reader_reprobes_after_a_transient_failure() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let binary = dir.path().join("agy");
        std::fs::write(&binary, "#!/bin/sh\ntest -f ready || exit 1\ncat ready\n").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
        let settings = AntigravitySettings::for_test(&binary, dir.path());
        let probe = DictationReader::default();
        assert!(!probe.verified(&settings, "fixture").await);
        std::fs::write(dir.path().join("ready"), "1.5.25\n").unwrap();
        assert!(!probe.verified(&settings, "fixture").await);
        tokio::time::pause();
        tokio::time::advance(READER_RETRY).await;
        tokio::time::resume();
        assert!(probe.verified(&settings, "fixture").await);

        let unsupported = DictationReader::default();
        std::fs::write(dir.path().join("ready"), "1.5.26\n").unwrap();
        assert!(!unsupported.verified(&settings, "fixture").await);
        std::fs::write(dir.path().join("ready"), "1.5.25-beta\n").unwrap();
        assert!(
            !DictationReader::default()
                .verified(&settings, "fixture")
                .await
        );
    }

    #[tokio::test]
    async fn dictation_file_prompt_preserves_order_and_excludes_the_alternate() {
        let dir = tempfile::tempdir().unwrap();
        let store = UploadStore::open_in(dir.path().join("uploads")).unwrap();
        let bytes = b"RIFF\x04\x00\x00\x00WAVE";
        let (clip, upload) = store_fixture(&store, bytes).await;
        let (mut expired, removed) = store_fixture(&store, bytes).await;
        expired["text"] = json!("speak this");
        std::fs::remove_file(removed.path).unwrap();
        let input = json!([
            {"type":"text","text":"🙂 Before "}, clip, {"type":"text","text":" then "},
            expired, {"type":"text","text":" after."}
        ]);
        let parsed = Dictations::parse(&input).unwrap().unwrap();
        let projection = parsed
            .project(Some(&store), true, MAX_PROMPT_BYTES)
            .unwrap();
        assert_eq!(
            projection.text.unwrap(),
            format!(
                "{READ_FILE_INSTRUCTION}\n\n🙂 Before [Dictation 1: {}] then speak this after.",
                json!(upload.path),
            )
        );
        assert_eq!(
            json!(projection.delivery),
            json!([
                {"ordinal":0,"mode":"file"},
                {"ordinal":1,"mode":"text","reason":"uploadUnavailable"}
            ])
        );

        let text_only = parsed
            .project(Some(&store), false, MAX_PROMPT_BYTES)
            .unwrap();
        assert!(text_only.text.is_none());
        assert_eq!(
            json!(text_only.delivery[0]),
            json!({
                "ordinal":0,"mode":"text","reason":"unsupportedRoute"
            })
        );
        let display = crate::providers::input::UserInput::from_input_items(Some(&input)).unwrap();
        assert_eq!(
            display.text,
            "🙂 Before private alternate then speak this after."
        );

        std::fs::write(&upload.path, b"RIFF\x08\x00\x00\x00WAVE").unwrap();
        assert!(
            parsed
                .project(Some(&store), true, MAX_PROMPT_BYTES)
                .is_err()
        );
    }
}
