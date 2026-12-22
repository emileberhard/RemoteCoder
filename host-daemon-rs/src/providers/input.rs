use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct InputImage {
    pub media_type: String,
    pub base64_data: String,
}

#[derive(Default)]
pub(crate) struct UserInput {
    pub(crate) text: String,
    pub(crate) images: Vec<InputImage>,
}

impl UserInput {
    pub(crate) fn is_empty(&self) -> bool {
        self.text.trim().is_empty() && self.images.is_empty()
    }

    /// Parses the app-server `turn/start` / `turn/steer` `input` array.
    ///
    /// Unsupported image encodings are an error rather than a silent drop: an
    /// attachment that never reaches the provider looks to the user like the model
    /// ignored it.
    pub(crate) fn from_input_items(input: Option<&Value>) -> Result<Self, String> {
        let Some(items) = input.and_then(Value::as_array) else {
            return Ok(Self::default());
        };

        let separator = if super::dictation::has_parts(items) {
            ""
        } else {
            "\n"
        };
        let mut texts: Vec<&str> = Vec::new();
        let mut images: Vec<InputImage> = Vec::new();
        for item in items {
            match item.get("type").and_then(Value::as_str) {
                Some("text" | "rcDictation") | None => {
                    if let Some(text) = item.get("text").and_then(Value::as_str) {
                        texts.push(text);
                    }
                }
                Some("image") => {
                    let url = item
                        .get("url")
                        .and_then(Value::as_str)
                        .ok_or_else(|| "image input is missing url".to_string())?;
                    images.push(parse_data_url(url)?);
                }
                Some(other) => {
                    return Err(format!("unsupported input item type: {other}"));
                }
            }
        }

        Ok(Self {
            text: texts.join(separator),
            images,
        })
    }
}
/// `data:image/png;base64,<payload>` is the only form the iOS client sends;
/// The gateway does not fetch remote image URLs.
fn parse_data_url(url: &str) -> Result<InputImage, String> {
    let rest = url
        .strip_prefix("data:")
        .ok_or_else(|| "image input must be a data: URL".to_string())?;
    let (media_type, payload) = rest
        .split_once(";base64,")
        .ok_or_else(|| "image input must be base64-encoded".to_string())?;
    if media_type.is_empty() || payload.is_empty() {
        return Err("image input is empty".to_string());
    }
    Ok(InputImage {
        media_type: media_type.to_string(),
        base64_data: payload.to_string(),
    })
}

pub(crate) fn wrap_app_context(note: &str) -> String {
    use crate::prompt_summary::{REMOTE_CODER_NOTE_END, REMOTE_CODER_NOTE_START};
    let quoted = note
        .replace(REMOTE_CODER_NOTE_START, "&lt;remotecoder_note&gt;")
        .replace(REMOTE_CODER_NOTE_END, "&lt;/remotecoder_note&gt;");
    format!("{REMOTE_CODER_NOTE_START}\n{quoted}\n{REMOTE_CODER_NOTE_END}")
}
