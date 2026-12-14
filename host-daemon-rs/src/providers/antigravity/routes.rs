use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Mutex;
use tokio::time::Instant;

use super::quota::QuotaSnapshot;
use super::valid_model_id;
use crate::providers::claude::valid_id;
use crate::providers::router::{Router, RouterConfig, RouterError};

pub(super) const SUBSCRIPTION: &str = "subscription";
pub(super) const AUTO: &str = "auto";
pub(super) const AUTO_NAME: &str = "Automatic";
const OPENROUTER: &str = "openrouter";
const MODEL_CACHE_TTL: Duration = Duration::from_secs(60);

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(super) enum TurnLaunch {
    Native,
    Router { route: String },
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(super) struct InferenceRoute {
    pub(super) id: String,
    pub(super) name: String,
}

#[derive(Deserialize)]
pub(super) struct RouterTurnOutcome {
    pub(super) provider: Option<String>,
    pub(super) error: Option<RouterTurnError>,
}

#[derive(Deserialize)]
pub(super) struct RouterTurnError {
    pub(super) status: u16,
    pub(super) message: String,
}

pub(super) type Models = BTreeMap<String, String>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct RouterModel {
    pub(super) name: String,
    pub(super) window_tokens: u64,
    pub(super) output_tokens: u64,
    pub(super) thinking: bool,
    pub(super) audio: bool,
    pub(super) catalog_audio: bool,
}

pub(super) type RouterModels = BTreeMap<String, RouterModel>;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ViaModel {
    name: String,
    display_name: Option<String>,
    input_token_limit: u64,
    output_token_limit: u64,
    thinking: bool,
    #[serde(default)]
    input_modalities: Vec<String>,
    #[serde(default)]
    catalog_input_modalities: Vec<String>,
}

struct CachedModels {
    refreshed_at: Instant,
    result: anyhow::Result<RouterModels, Arc<anyhow::Error>>,
}

#[derive(Default)]
pub(super) struct GeminiRouter {
    router: Option<Arc<Router>>,
    auto_models: Mutex<Option<CachedModels>>,
    native_catalog: Mutex<Option<CachedModels>>,
}

impl GeminiRouter {
    pub(super) fn new(router: Option<Arc<Router>>) -> Self {
        Self {
            router,
            auto_models: Mutex::default(),
            native_catalog: Mutex::default(),
        }
    }

    pub(super) fn config(&self) -> anyhow::Result<&RouterConfig> {
        self.router
            .as_ref()
            .ok_or(RouterError::NotConfigured)?
            .config()
    }

    pub(super) async fn options(&self) -> anyhow::Result<Vec<InferenceRoute>> {
        let router = self.router.as_ref().ok_or(RouterError::NotConfigured)?;
        let value = router.get("accounts/thread-routes").await?;
        let options = value
            .pointer("/route_options/gemini")
            .and_then(Value::as_array)
            .ok_or(RouterError::InvalidResponse)?;
        Ok(options
            .iter()
            .filter_map(|option| {
                let option: InferenceRoute = serde_json::from_value(option.clone()).ok()?;
                (valid_id(&option.id) && !matches!(option.id.as_str(), SUBSCRIPTION | AUTO))
                    .then_some(option)
            })
            .collect())
    }

    pub(super) async fn auto_models(&self) -> anyhow::Result<RouterModels> {
        self.cached_models(AUTO, &self.auto_models).await
    }

    pub(super) async fn native_catalog(&self) -> anyhow::Result<RouterModels> {
        self.cached_models(OPENROUTER, &self.native_catalog).await
    }

    async fn cached_models(
        &self,
        route: &str,
        cache: &Mutex<Option<CachedModels>>,
    ) -> anyhow::Result<RouterModels> {
        self.config()?;
        let mut cache = cache.lock().await;
        if let Some(cached) = cache.as_ref()
            && cached.refreshed_at.elapsed() < MODEL_CACHE_TTL
        {
            return cached.result.clone().map_err(anyhow::Error::msg);
        }

        let result = match self.models(route).await {
            Ok(models) => Ok(models),
            Err(error) => match cache.take().map(|cached| cached.result) {
                Some(Ok(models)) => Ok(models),
                _ => Err(Arc::new(error)),
            },
        };
        cache
            .insert(CachedModels {
                refreshed_at: Instant::now(),
                result,
            })
            .result
            .clone()
            .map_err(anyhow::Error::msg)
    }

    pub(super) async fn models(&self, route: &str) -> anyhow::Result<RouterModels> {
        let router = self.router.as_ref().ok_or(RouterError::NotConfigured)?;
        let value = router.gemini_models(route).await?;
        let models = value
            .get("models")
            .and_then(Value::as_array)
            .ok_or(RouterError::InvalidResponse)?;
        Ok(models
            .iter()
            .filter_map(|model| {
                let model: ViaModel = serde_json::from_value(model.clone()).ok()?;
                let id = model.name.strip_prefix("models/")?;
                if !valid_model_id(id) || model.input_token_limit == 0 {
                    return None;
                }
                Some((
                    id.to_owned(),
                    RouterModel {
                        name: model.display_name.unwrap_or_else(|| id.to_owned()),
                        window_tokens: model.input_token_limit,
                        output_tokens: model.output_token_limit,
                        thinking: model.thinking,
                        audio: model.input_modalities.iter().any(|mode| mode == "audio"),
                        catalog_audio: model
                            .catalog_input_modalities
                            .iter()
                            .any(|mode| mode == "audio"),
                    },
                ))
            })
            .collect())
    }

    pub(super) async fn outcome(
        &self,
        thread: &str,
        turn: &str,
        model: &str,
    ) -> Option<RouterTurnOutcome> {
        let result = self
            .router
            .as_ref()?
            .gemini_turn(thread, turn, model)
            .await
            .ok()?;
        serde_json::from_value(result).ok()
    }
}

pub(super) fn native_available(snapshot: &QuotaSnapshot, now: f64) -> Option<bool> {
    snapshot.windows.as_ref().and_then(|windows| {
        let weekly = windows
            .iter()
            .find(|window| window.duration_minutes == Some(10080))?;
        let has_quota = |window: &crate::accounts::types::UsageWindow| {
            if window.resets_at.is_some_and(|time| time <= now) {
                None
            } else {
                Some(window.used_percent < 100.0)
            }
        };
        let weekly_available = has_quota(weekly);
        let short_available = match windows
            .iter()
            .find(|window| window.duration_minutes == Some(300))
        {
            Some(window) => has_quota(window),
            None => Some(true),
        };
        match (weekly_available, short_available) {
            (Some(false), _) | (_, Some(false)) => Some(false),
            (Some(true), Some(true)) => Some(true),
            _ => None,
        }
    })
}

pub(super) fn gateway_headers(thread: &str, turn: &str) -> String {
    json!({"X-Llm-Router-Thread": thread, "X-Llm-Router-Turn": turn}).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::types::UsageWindow;

    #[tokio::test]
    async fn auto_models_coalesces_failed_refreshes_and_keeps_the_last_success() {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::atomic::{AtomicUsize, Ordering};

        use axum::{Json, Router as HttpRouter, http::StatusCode, routing::get};

        let directory = tempfile::tempdir().unwrap();
        let key = directory.path().join("router-key");
        std::fs::write(&key, "catalog-fixture").unwrap();
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();

        let requests = Arc::new(AtomicUsize::new(0));
        let backend_requests = Arc::clone(&requests);
        let app = HttpRouter::new().route("/via/auto/v1beta/models", get(move || {
            let backend_requests = Arc::clone(&backend_requests);
            async move {
                if backend_requests.fetch_add(1, Ordering::Relaxed) == 0 {
                    (
                        StatusCode::OK,
                        Json(json!({"models": [{"name": "models/gemini-fixture", "displayName": "Gemini Fixture", "inputTokenLimit": 200000, "outputTokenLimit": 8192, "thinking": true}]})),
                    )
                } else {
                    (
                        StatusCode::SERVICE_UNAVAILABLE,
                        Json(json!({"error": {"code": 503, "message": "Fixture router outage", "status": "UNAVAILABLE"}})),
                    )
                }
            }
        }));
        let (address, server) = crate::test_support::serve(app).await;
        let router =
            Arc::new(Router::new(Some(RouterConfig::local_for_test(address, key))).unwrap());
        let warm = GeminiRouter::new(Some(Arc::clone(&router)));
        let cold = GeminiRouter::new(Some(router));

        let expected = RouterModels::from([(
            "gemini-fixture".to_owned(),
            RouterModel {
                name: "Gemini Fixture".to_owned(),
                window_tokens: 200000,
                output_tokens: 8192,
                thinking: true,
                audio: false,
                catalog_audio: false,
            },
        )]);
        assert_eq!(warm.auto_models().await.unwrap(), expected);
        assert_eq!(requests.load(Ordering::Relaxed), 1);

        tokio::time::pause();
        tokio::time::advance(MODEL_CACHE_TTL).await;
        tokio::time::resume();

        let (first, second) = tokio::join!(warm.auto_models(), warm.auto_models());
        assert_eq!(first.unwrap(), expected);
        assert_eq!(second.unwrap(), expected);
        assert_eq!(requests.load(Ordering::Relaxed), 2);

        let (first, second) = tokio::join!(cold.auto_models(), cold.auto_models());
        let failure = first.unwrap_err().to_string();
        assert!(failure.contains("HTTP 503"), "{failure}");
        assert_eq!(second.unwrap_err().to_string(), failure);
        assert_eq!(requests.load(Ordering::Relaxed), 3);

        tokio::time::pause();
        tokio::time::advance(MODEL_CACHE_TTL).await;
        tokio::time::resume();

        assert_eq!(cold.auto_models().await.unwrap_err().to_string(), failure);
        assert_eq!(requests.load(Ordering::Relaxed), 4);
        server.abort();
    }

    #[test]
    fn auto_decides_on_native_quota_alone_and_refreshes_unknowns() {
        let mut snapshot = QuotaSnapshot {
            windows: Some(vec![
                UsageWindow {
                    id: "gemini-weekly".into(),
                    label: "Weekly".into(),
                    duration_minutes: Some(10080),
                    used_percent: 5.0,
                    resets_at: Some(200.0),
                    model: None,
                    observed_at: Some(100.0),
                },
                UsageWindow {
                    id: "gemini-5h".into(),
                    label: "Five hours".into(),
                    duration_minutes: Some(300),
                    used_percent: 100.0,
                    resets_at: Some(150.0),
                    model: None,
                    observed_at: Some(100.0),
                },
            ]),
            ..QuotaSnapshot::default()
        };
        assert_eq!(native_available(&snapshot, 100.0), Some(false));
        assert_eq!(native_available(&snapshot, 160.0), None);
        snapshot.windows.as_mut().unwrap().pop();
        assert_eq!(native_available(&snapshot, 100.0), Some(true));
        snapshot.windows.as_mut().unwrap()[0].used_percent = 100.0;
        assert_eq!(native_available(&snapshot, 100.0), Some(false));
    }
}
