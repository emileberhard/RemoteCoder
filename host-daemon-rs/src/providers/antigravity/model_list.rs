use std::path::Path;

use serde::Deserialize;
use serde_json::{Map, Value, json};

use super::routes::RouterModels;

const POLICY: &str = "config/remotecoder.json";
const AGY_CONFIG: &str = "config/config.json";

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Policy {
    auto_compact_tokens: u64,
}

pub(super) fn auto_compact_tokens(profile_dir: &Path) -> Result<u64, String> {
    let path = profile_dir.join(POLICY);
    let text = std::fs::read_to_string(&path).map_err(|error| {
        format!(
            "Gemini router turns need {} with autoCompactTokens: {error}",
            path.display()
        )
    })?;
    match serde_json::from_str::<Policy>(&text) {
        Ok(Policy {
            auto_compact_tokens: tokens @ 1..,
        }) => Ok(tokens),
        Ok(_) => Err(format!(
            "{}: autoCompactTokens must be positive",
            path.display()
        )),
        Err(error) => Err(format!("{}: {error}", path.display())),
    }
}

pub(super) fn entries(models: &RouterModels, efforts: &[String], compact_at: u64) -> Vec<Value> {
    models
        .iter()
        .flat_map(|(id, model)| {
            let entry = |model_id: String| {
                json!({
                    "modelId": model_id,
                    "maxTokens": model.window_tokens.min(compact_at + model.output_tokens),
                    "maxOutputTokens": model.output_tokens,
                })
            };
            if model.thinking && !efforts.is_empty() {
                efforts
                    .iter()
                    .map(|effort| entry(format!("{id}-{effort}")))
                    .collect()
            } else {
                vec![entry(id.clone())]
            }
        })
        .collect()
}

pub(super) fn install(profile_dir: &Path, list: Vec<Value>) -> Result<(), String> {
    let path = profile_dir.join(AGY_CONFIG);
    let describe = |error: &dyn std::fmt::Display| format!("{}: {error}", path.display());
    let mut config: Map<String, Value> = match std::fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|error| describe(&error))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Map::new(),
        Err(error) => return Err(describe(&error)),
    };
    let models = json!({ "list": list });
    if config.get("models") == Some(&models) {
        return Ok(());
    }
    config.insert("models".to_owned(), models);
    let bytes = serde_json::to_vec_pretty(&config).map_err(|error| describe(&error))?;
    let parent = path.parent().expect("agy config path has a parent");
    std::fs::create_dir_all(parent).map_err(|error| describe(&error))?;
    crate::storage::private_state::replace(&path, &bytes).map_err(|error| describe(&error))
}
