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
    pub(super) resets_at: Option<String>,
}

pub(super) type Models = BTreeMap<String, String>;

struct CachedModels {
    refreshed_at: Instant,
    result: anyhow::Result<Models, Arc<anyhow::Error>>,
}

#[derive(Default)]
pub(super) struct GeminiRouter {
    router: Option<Arc<Router>>,
    auto_models: Mutex<Option<CachedModels>>,
}

impl GeminiRouter {
    pub(super) fn new(router: Option<Arc<Router>>) -> Self {
        Self {
            router,
            auto_models: Mutex::default(),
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

    pub(super) async fn auto_models(&self) -> anyhow::Result<Models> {
        self.config()?;
        let mut cache = self.auto_models.lock().await;
        if let Some(cached) = cache.as_ref()
            && cached.refreshed_at.elapsed() < MODEL_CACHE_TTL
        {
            return cached.result.clone().map_err(anyhow::Error::msg);
        }

        let result = match self.models(AUTO).await {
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

    pub(super) async fn models(&self, route: &str) -> anyhow::Result<Models> {
        let router = self.router.as_ref().ok_or(RouterError::NotConfigured)?;
        let value = router.gemini_models(route).await?;
        let models = value
            .get("models")
            .and_then(Value::as_array)
            .ok_or(RouterError::InvalidResponse)?;
        Ok(models
            .iter()
            .filter_map(|model| {
                let id = model.get("name")?.as_str()?.strip_prefix("models/")?;
                if !valid_model_id(id) {
                    return None;
                }
                let name = model
                    .get("displayName")
                    .and_then(Value::as_str)
                    .unwrap_or(id);
                Some((id.to_owned(), name.to_owned()))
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

pub(super) fn native_available(
    snapshot: &QuotaSnapshot,
    use_credits: Option<bool>,
    now: f64,
) -> Option<bool> {
    let quota = snapshot.windows.as_ref().and_then(|windows| {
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
    });
    let credits = match (use_credits, &snapshot.credits) {
        (Some(false), _) => Some(false),
        (Some(true), Some(credits)) => Some(credits.remaining_credits > 0.0),
        _ => None,
    };
    match (quota, credits) {
        (Some(true), _) | (_, Some(true)) => Some(true),
        (Some(false), Some(false)) => Some(false),
        _ => None,
    }
}

pub(super) async fn credits_enabled(profile_dir: &std::path::Path) -> Option<bool> {
    let path = profile_dir.join("antigravity-cli/settings.json");
    tokio::task::spawn_blocking(move || {
        let file = match std::fs::File::open(path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some(false),
            Err(_) => return None,
        };
        use std::io::Read;
        let mut bytes = Vec::new();
        file.take(64 * 1024 + 1).read_to_end(&mut bytes).ok()?;
        if bytes.len() > 64 * 1024 {
            return None;
        }
        let settings: Value = serde_json::from_slice(&bytes).ok()?;
        match settings.get("useG1Credits") {
            Some(value) => value.as_bool(),
            None => Some(false),
        }
    })
    .await
    .ok()
    .flatten()
}

pub(super) fn gateway_headers(thread: &str, turn: &str) -> String {
    json!({"X-Llm-Router-Thread": thread, "X-Llm-Router-Turn": turn}).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::types::UsageWindow;
    use crate::providers::antigravity::quota::Credits;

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
                        Json(json!({"models": [{"name": "models/gemini-fixture", "displayName": "Gemini Fixture"}]})),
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

        let expected = Models::from([("gemini-fixture".to_owned(), "Gemini Fixture".to_owned())]);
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
    fn auto_combines_proven_quota_and_credits_and_refreshes_unknowns() {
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
        assert_eq!(native_available(&snapshot, Some(false), 100.0), Some(false));
        assert_eq!(native_available(&snapshot, Some(true), 100.0), None);
        snapshot.credits = Some(Credits {
            remaining_credits: 1.0,
            observed_at: 100.0,
        });
        assert_eq!(native_available(&snapshot, Some(true), 100.0), Some(true));
        assert_eq!(native_available(&snapshot, Some(false), 160.0), None);
        snapshot.windows.as_mut().unwrap().pop();
        assert_eq!(native_available(&snapshot, None, 100.0), Some(true));
    }
}
