use super::*;
use crate::providers::router::{Router, RouterConfig};
use std::os::unix::fs::PermissionsExt;

fn payload() -> Value {
    json!({"accounts":[
        {"id":"first","provider":"claude","label":"First","plan":"max","tier":"max_20x","shared":false,"credential":"rejected",
         "availability":"rejected","available_at":"2026-10-06T10:00:00Z",
         "usage":{"observed_at":"2026-10-06T07:00:00Z",
                  "five_hour":{"utilization":1.2,"resets_at":"2026-10-06T10:00:00Z"},
                  "weekly":{"utilization":0.55,"resets_at":"2026-10-09T16:00:00Z"},
                  "model_limits":[{"model":"fable","group":"weekly","utilization":1,"resets_at":"2026-10-09T16:00:00Z",
                                   "observed_at":"2026-10-06T07:00:00Z"}]}},
        {"id":"ca4d1cbc-865c-4136-a13c-bd004f229c93","provider":"codex","label":"codex@example.test","plan":"pro",
         "shared":false,"credential":"invalid","availability":"unavailable","available_at":null,"usage":null},
        {"id":"second","provider":"claude","label":"Second","plan":"pro","shared":true,"credential":"ready",
         "availability":"available","available_at":null,"usage":null}
    ],"claude":{"automatic":"second","preference":"first"},"codex":{"inventory":"ok"}})
}
#[test]
fn maps_claude_accounts_without_inventing_missing_observations() {
    let observed = 1791270000.0;
    let directory = map_directory(payload()).unwrap();
    assert_eq!(directory.automatic, "second");
    assert_eq!(directory.preference.as_deref(), Some("first"));
    assert_eq!(directory.accounts.len(), 2);
    assert_eq!(directory.codex_accounts.len(), 1);
    assert_eq!(directory.codex_accounts[0].label, "codex@example.test");
    let account = &directory.accounts[0];
    assert_eq!(account.plan, "max");
    assert_eq!(account.tier.as_deref(), Some("max_20x"));
    assert!(directory.accounts[1].tier.is_none());
    assert_eq!(account.available_at, Some(1791280800.0));
    assert_eq!(account.observed_at, Some(observed));
    assert_eq!(account.windows.len(), 3);
    assert_eq!(account.windows[0].used_percent, 100.0);
    assert_eq!(account.windows[0].duration_minutes, Some(300));
    assert_eq!(account.windows[0].resets_at, Some(1791280800.0));
    assert!((account.windows[1].used_percent - 55.0).abs() < 1e-10);
    assert_eq!(account.windows[1].id, "weekly");
    assert_eq!(account.windows[1].duration_minutes, Some(10080));
    assert_eq!(account.windows[1].resets_at, Some(1791561600.0));
    let fable = &account.windows[2];
    assert_eq!(
        (
            fable.id.as_str(),
            fable.label.as_str(),
            fable.model.as_deref()
        ),
        ("fable-weekly", "Fable weekly", Some("fable"))
    );
    assert_eq!(fable.duration_minutes, Some(10080));
    assert_eq!(fable.used_percent, 100.0);
    assert_eq!(fable.resets_at, Some(1791561600.0));
    assert_eq!(fable.observed_at, Some(observed));
    assert!(account.windows[0].observed_at.is_none());
    assert!(directory.accounts[1].shared);
    assert!(directory.accounts[1].windows.is_empty());
    assert!(directory.accounts[1].observed_at.is_none());
    let mut invalid = payload();
    invalid["accounts"][0]["usage"]["five_hour"]["utilization"] = json!(-0.1);
    assert!(map_directory(invalid).is_err());
    for malformed in [
        json!([{}]),
        json!([{"model":"","group":"weekly","utilization":1,
        "resets_at":"2026-10-09T16:00:00Z","observed_at":"2026-10-06T07:00:00Z"}]),
    ] {
        let mut inventory = payload();
        inventory["accounts"][0]["usage"]["model_limits"] = malformed;
        let directory = map_directory(inventory).unwrap();
        assert_eq!(directory.accounts[0].windows.len(), 2);
    }
    for (field, value) in [
        ("automatic", json!("absent")),
        ("preference", json!("ca4d1cbc-865c-4136-a13c-bd004f229c93")),
    ] {
        let mut invalid = payload();
        invalid["claude"][field] = value;
        assert!(map_directory(invalid).is_err());
    }
    let mut automatic = payload();
    automatic["claude"]["preference"] = Value::Null;
    assert!(map_directory(automatic).unwrap().preference.is_none());
}

#[test]
fn model_choices_preserve_unknown_empty_selected_and_exhausted_states() {
    let older = serde_json::to_value(map_directory(payload()).unwrap()).unwrap();
    assert!(older.get("models").is_none());
    let mut inventory = payload();
    inventory["claude"]["models"] = json!([]);
    let empty = serde_json::to_value(map_directory(inventory.clone()).unwrap()).unwrap();
    assert_eq!(empty["models"], json!([]));
    inventory["claude"]["models"] = json!([
        {"model":"fable","automatic":"first","available_at":null},
        {"model":"sonnet","automatic":null,"available_at":"2026-10-09T16:00:00Z"},
        {"model":"opus","automatic":null,"available_at":null}
    ]);
    inventory["accounts"][0]["availability"] = json!("exhausted");
    let wire = serde_json::to_value(map_directory(inventory.clone()).unwrap()).unwrap();
    assert_eq!(
        wire["models"],
        json!([
            {"model":"fable","automatic":"first","availableAt":null},
            {"model":"sonnet","automatic":null,"availableAt":1791561600.0},
            {"model":"opus","automatic":null,"availableAt":null}
        ])
    );
    assert_eq!(wire["accounts"][0]["availability"], "exhausted");
    inventory["accounts"][0]["availability"] = json!("cooling");
    assert!(map_directory(inventory).is_ok());
}

#[test]
fn invalid_model_choices_fail_the_directory_mapping() {
    for models in [
        json!([{"model":"fable","automatic":"absent","available_at":null}]),
        json!([{"model":"fable","automatic":"ca4d1cbc-865c-4136-a13c-bd004f229c93","available_at":null}]),
        json!([{"model":"","automatic":"first","available_at":null}]),
        json!([{"model":"fable","automatic":null,"available_at":"invalid"}]),
        json!([{"model":"fable","automatic":"first","available_at":"2026-10-09T16:00:00Z"}]),
        json!([{"model":"fable","automatic":"first"},{"model":"fable","automatic":"second"}]),
        json!({"fable":"first"}),
    ] {
        let mut inventory = payload();
        inventory["claude"]["models"] = models;
        assert!(map_directory(inventory).is_err());
    }
}
#[tokio::test]
async fn private_router_authenticates_and_preserves_actionable_refusals() {
    async fn backend(headers: axum::http::HeaderMap) -> Response {
        assert_eq!(headers[header::AUTHORIZATION], "Bearer fixture-key");
        Json(payload()).into_response()
    }
    async fn refused(Json(body): Json<Value>) -> Response {
        assert_eq!(body, json!({"provider":"claude","account":"absent"}));
        (
            StatusCode::NOT_FOUND,
            Json(json!({"error":{"code":"account_not_found"}})),
        )
            .into_response()
    }
    let directory = tempfile::tempdir().unwrap();
    let key = directory.path().join("key");
    std::fs::write(&key, "fixture-key").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let app = axum::Router::new()
        .route("/accounts", axum::routing::get(backend))
        .route(
            "/accounts/refresh",
            axum::routing::post(|Json(body): Json<Value>| async move {
                assert_eq!(body, json!({"scope":"codex"}));
                Json(payload())
            }),
        )
        .route("/accounts/preference", axum::routing::put(refused));
    let server = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let router = Router::new(Some(RouterConfig::local_for_test(address, key.clone()))).unwrap();
    let refreshed = response(router.refresh_accounts(RefreshScope::Codex).await);
    assert_eq!(refreshed.status(), StatusCode::OK);
    let result = response(router.get("accounts").await);
    assert_eq!(result.status(), StatusCode::OK);
    assert_eq!(result.headers()[header::CACHE_CONTROL], "no-store");
    let result = response(
        router
            .put(
                "accounts/preference",
                json!({"provider":"claude","account":"absent"}),
            )
            .await,
    );
    assert_eq!(result.status(), StatusCode::NOT_FOUND);
    let bytes = axum::body::to_bytes(result.into_body(), 4096)
        .await
        .unwrap();
    let error: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(error["error"]["code"], "account_not_found");
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o644)).unwrap();
    let result = response(router.get("accounts").await);
    assert_eq!(result.status(), StatusCode::SERVICE_UNAVAILABLE);
    let bytes = axum::body::to_bytes(result.into_body(), 4096)
        .await
        .unwrap();
    let error: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(error["error"]["code"], "router_key_unavailable");
    server.abort();
}

#[test]
fn claude_resets_map_dates_nullable_details_and_unavailable_observations() {
    let mut inventory = payload();
    inventory["accounts"][0]["resets"] = json!({
        "state":"known","observed_at":"2026-10-06T07:00:00Z","available":3,
        "offers":[{"id":"grant","title":"Full reset","remaining":3,
            "expires_at":"2026-10-09T16:00:00Z","usable_now":false,
            "requires_limit":true,"clears":["five_hour","seven_day"]}],"error":null
    });
    inventory["accounts"][2]["resets"] = json!({
        "state":"unavailable","observed_at":null,"available":null,"offers":null,
        "error":{"code":"reauthorization_required"}
    });
    let wire = serde_json::to_value(map_directory(inventory.clone()).unwrap()).unwrap();
    assert_eq!(
        wire["accounts"][0]["resets"],
        json!({
            "state":"known","observedAt":1791270000.0,"available":3,
            "offers":[{"id":"grant","title":"Full reset","remaining":3,
                "expiresAt":1791561600.0,"usableNow":false,"requiresLimit":true,
                "clears":["five_hour","seven_day"]}],"error":null
        })
    );
    assert_eq!(
        wire["accounts"][1]["resets"],
        json!({
            "state":"unavailable","observedAt":null,"available":null,"offers":null,
            "error":"reauthorization_required"
        })
    );
    for details in [Value::Null, json!([])] {
        inventory["accounts"][0]["resets"]["offers"] = details.clone();
        let wire = serde_json::to_value(map_directory(inventory.clone()).unwrap()).unwrap();
        assert_eq!(wire["accounts"][0]["resets"]["offers"], details);
        assert_eq!(wire["accounts"][0]["resets"]["available"], 3);
    }
    inventory["accounts"][0]["resets"] = Value::Null;
    assert!(
        map_directory(inventory).unwrap().accounts[0]
            .resets
            .is_none()
    );
}

#[test]
fn malformed_resets_degrade_only_the_affected_claude_observation() {
    for malformed in [
        json!({"state":"unexpected"}),
        json!({"state":"known","available":-1}),
        json!({"state":"known","offers":[{"id":"offer","remaining":1,"expires_at":"invalid"}]}),
        json!({"state":"unavailable","available":0,"error":{"code":"upstream_unavailable"}}),
    ] {
        let mut inventory = payload();
        inventory["accounts"][0]["resets"] = malformed;
        inventory["accounts"][2]["resets"] =
            json!({"state":"known","available":0,"offers":[],"error":null});
        let wire = serde_json::to_value(map_directory(inventory).unwrap()).unwrap();
        assert_eq!(wire["accounts"][0]["windows"].as_array().unwrap().len(), 3);
        assert_eq!(
            wire["accounts"][0]["resets"],
            json!({"state":"unavailable","available":null,"offers":null,"observedAt":null,"error":"upstream_unavailable"})
        );
        assert_eq!(wire["accounts"][1]["resets"]["available"], 0);
        assert_eq!(wire["accounts"][1]["resets"]["offers"], json!([]));
    }
}

#[test]
fn route_inventory_preserves_provider_options_and_active_routes() {
    let mut inventory = payload();
    inventory["accounts"].as_array_mut().unwrap().push(json!({
        "id":"plus-workspace","provider":"codex","label":"second@example.test","plan":"plus",
        "shared":false,"credential":"ready","availability":"available",
        "usage":{"observed_at":"2026-10-06T07:00:00Z","weekly":{"utilization":0.25,"resets_at":"2026-10-09T16:00:00Z"}}
    }));
    inventory["claude"]["active_route"] = json!({"kind":"anthropic"});
    inventory["claude"]["route_options"] = json!(["subscription", "anthropic", "other"]);
    inventory["codex"] = json!({
        "automatic": "plus-workspace",
        "active_route": {"kind":"openrouter"},
        "route_options": ["subscription", "openrouter"]
    });
    inventory["accounts"][1]["usage_error"] = json!("Usage refresh failed");
    inventory["accounts"][3]["usage"]["codex_buckets"] =
        json!({"review":{"primary":{"usedPercent":35,"windowDurationMins":90}}});
    let mut unavailable = payload();
    unavailable["codex"]["inventory"] = json!("unavailable");
    assert!(
        map_directory(unavailable)
            .unwrap()
            .codex_inventory_error
            .is_some()
    );
    let mut unknown = inventory.clone();
    unknown["codex"]["automatic"] = json!("missing-workspace");
    assert!(map_directory(unknown).is_err());
    let wire = serde_json::to_value(map_directory(inventory).unwrap()).unwrap();
    assert_eq!(
        wire["codexAccounts"][0]["usageError"],
        "Usage refresh failed"
    );
    assert_eq!(wire["codexAccounts"][1]["windows"][1]["model"], "review");
    assert_eq!(
        wire["codexAccounts"][1]["windows"][1]["durationMinutes"],
        90
    );
    assert_eq!(wire["codexAutomatic"], "plus-workspace");
    assert_eq!(wire["codexAccounts"][1]["windows"][0]["usedPercent"], 25.0);
    assert_eq!(wire["claudeRouteId"], "anthropic");
    assert_eq!(
        wire["claudeRouteOptions"],
        json!(["subscription", "anthropic", "other"])
    );
    assert_eq!(wire["codexRouteId"], "openrouter");
    assert_eq!(
        wire["codexRouteOptions"],
        json!(["subscription", "openrouter"])
    );
    assert!(wire["codexRoute"].is_null());
}

fn copilot_row() -> Value {
    json!({"id":"copilot","provider":"copilot","label":"emil-eberhard-stretch","plan":"business",
        "shared":false,"credential":"COPILOT_GITHUB_TOKEN","availability":"exhausted",
        "available_at":"2026-12-01T00:00:00Z","usage":null,"resets":null,"credits":{"used":15025},
        "budget":{"limit_usd":150,"spent_usd":150.25,"unreported_usd":0.25,"remaining_usd":0,
            "resets_at":"2026-12-01T00:00:00Z"}})
}

#[test]
fn routes_and_copilot_stay_unknown_until_the_router_reports_them() {
    let older = serde_json::to_value(map_directory(payload()).unwrap()).unwrap();
    for field in ["route", "codexRoute", "copilot"] {
        assert_eq!(older[field], Value::Null, "{field}");
    }
    let mut inventory = payload();
    inventory["claude"]["preference"] = Value::Null;
    inventory["claude"]["route"] = json!({"kind":"copilot"});
    inventory["codex"]["route"] = json!({"kind":"subscription"});
    inventory["accounts"]
        .as_array_mut()
        .unwrap()
        .push(copilot_row());
    let wire = serde_json::to_value(map_directory(inventory.clone()).unwrap()).unwrap();
    assert_eq!(wire["route"], "copilot");
    assert_eq!(wire["codexRoute"], "subscription");
    assert_eq!(wire["accounts"].as_array().unwrap().len(), 2);
    assert_eq!(
        wire["copilot"],
        json!({"label":"emil-eberhard-stretch","plan":"business","availability":"exhausted",
            "availableAt":1796083200.0,"error":null,"budget":{"limitUsd":150.0,"spentUsd":150.25,
            "remainingUsd":0.0,"resetsAt":1796083200.0}})
    );
    let mut unavailable = payload();
    unavailable["codex"]["inventory"] = json!("unavailable");
    assert!(
        map_directory(unavailable)
            .unwrap()
            .codex_inventory_error
            .is_some()
    );
    let mut unknown = inventory.clone();
    unknown["accounts"][3]["availability"] = json!("unavailable");
    unknown["accounts"][3]["error"] = json!("GitHub Copilot usage is unknown");
    unknown["accounts"][3]["budget"]["spent_usd"] = Value::Null;
    unknown["accounts"][3]["budget"]["remaining_usd"] = Value::Null;
    let wire = serde_json::to_value(map_directory(unknown).unwrap()).unwrap();
    assert_eq!(wire["copilot"]["error"], "GitHub Copilot usage is unknown");
    assert_eq!(wire["copilot"]["budget"]["spentUsd"], Value::Null);
    assert_eq!(wire["copilot"]["budget"]["remainingUsd"], Value::Null);
    let mut invalid = inventory.clone();
    invalid["accounts"]
        .as_array_mut()
        .unwrap()
        .push(copilot_row());
    assert!(map_directory(invalid).is_err());
    let mut invalid = inventory.clone();
    invalid["accounts"][3]["budget"]["remaining_usd"] = json!(-1);
    assert!(map_directory(invalid).is_err());
    let mut invalid = inventory;
    invalid["codex"]["route"] = json!({"kind":"openrouter"});
    assert!(map_directory(invalid).is_err());
}

#[tokio::test]
async fn router_budget_proxies_preserve_the_provider_and_router_fields() {
    use axum::{Router as TestRouter, extract::Path, routing::get};

    async fn read(Path(provider): Path<String>) -> Json<Value> {
        Json(
            json!({"provider":provider,"limit_usd":150,"spent_usd":null,"resets_at":"2099-12-01T00:00:00Z"}),
        )
    }
    async fn write(Path(provider): Path<String>, Json(body): Json<Value>) -> Json<Value> {
        Json(json!({"provider":provider,"limit_usd":body["limit_usd"],"spent_usd":null}))
    }
    let (address, server) = crate::test_support::serve(
        TestRouter::new().route("/:provider/budget", get(read).put(write)),
    )
    .await;
    let directory = tempfile::tempdir().unwrap();
    let key = directory.path().join("key");
    std::fs::write(&key, "fixture-key").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    let router = Router::new(Some(RouterConfig::local_for_test(address, key))).unwrap();
    for provider in ["copilot", "vertex", "openrouter"] {
        let path = budget_path(provider).unwrap();
        let response = budget_response(router.get(path).await);
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), 4096)
            .await
            .unwrap();
        let read: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(read["provider"], provider);
        assert_eq!(read["limit_usd"], 150);
        assert!(read["spent_usd"].is_null());
        let response = budget_response(router.put(path, json!({"limit_usd": 42.5})).await);
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), 4096)
            .await
            .unwrap();
        let written: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(written["provider"], provider);
        assert_eq!(written["limit_usd"], 42.5);
    }
    assert!(budget_path("other").is_none());
    server.abort();
}
