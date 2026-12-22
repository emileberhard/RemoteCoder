use super::*;
use crate::test_support::fixture_router;
use serde_json::Value;

async fn wire(response: Response) -> Value {
    let bytes = axum::body::to_bytes(response.into_body(), 8192)
        .await
        .unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

async fn redeem_codex(router: &Router, reset: &str) -> Result<Redemption> {
    let key = "e1741c43-3d9a-4448-9f4a-3c7e5906e852".to_owned();
    redeem(
        router,
        "codex",
        "workspace-a",
        reset.into(),
        key.try_into().unwrap(),
    )
    .await
}

#[tokio::test]
async fn reset_redemption_errors_distinguish_uncertainty_credentials_and_availability() {
    let refused = |status, code: &str| RouterError::Refused {
        status,
        code: code.into(),
    };
    for (failures, status, code) in [
        (
            vec![
                refused(503, "reset_scope_insufficient"),
                refused(503, "reset_credential_rejected"),
                refused(503, "codex_credential_unavailable"),
                refused(503, "reset_credential_missing"),
                refused(503, "reauthorization_required"),
            ],
            503,
            "reset_credential_unavailable",
        ),
        (
            vec![
                refused(503, "reset_state_unavailable"),
                refused(503, "account_store_unavailable"),
                refused(503, "upstream_unavailable"),
            ],
            503,
            "router_retry_later",
        ),
        (
            vec![
                refused(504, "redeem_unconfirmed"),
                refused(504, "other_timeout"),
                refused(502, "router_request_refused"),
            ],
            504,
            "redeem_unconfirmed",
        ),
        (
            vec![RouterError::RequestFailed, RouterError::InvalidResponse],
            502,
            "router_request_refused",
        ),
        (
            vec![refused(403, "insufficient_scope")],
            502,
            "router_unauthorized",
        ),
        (
            vec![RouterError::KeyUnavailable],
            503,
            "router_key_unavailable",
        ),
        (
            vec![RouterError::TransportUnavailable],
            503,
            "router_unavailable",
        ),
        (
            vec![refused(404, "account_not_found")],
            404,
            "account_not_found",
        ),
        (
            vec![refused(409, "redeem_in_progress")],
            409,
            "redeem_in_progress",
        ),
        (
            vec![refused(409, "redeem_unconfirmed_pending")],
            409,
            "redeem_unconfirmed_pending",
        ),
        (
            vec![refused(503, "router_stopping")],
            503,
            "router_stopping",
        ),
    ] {
        for failure in failures {
            let label = failure.to_string();
            let response = response(Err(failure.into()));
            assert_eq!(response.status().as_u16(), status, "{label}");
            assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
            let value = wire(response).await;
            assert_eq!(value["error"]["code"], code, "{label}");
            if code == "router_unauthorized" {
                assert!(
                    value["error"]["message"]
                        .as_str()
                        .unwrap()
                        .contains("accounts:redeem")
                );
            }
        }
    }
}

#[tokio::test]
async fn reset_redemption_preserves_the_attempt_and_maps_all_outcomes() {
    let directory = tempfile::tempdir().unwrap();
    let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let recorded = requests.clone();
    let backend = axum::Router::new().route(
        "/accounts/resets/redeem",
        axum::routing::post(
            move |headers: axum::http::HeaderMap, Json(body): Json<Value>| {
                let recorded = recorded.clone();
                async move {
                    assert_eq!(headers[header::AUTHORIZATION], "Bearer fixture-key");
                    recorded.lock().unwrap().push(body.clone());
                    Json(json!({"outcome":body["reset_id"],"reason":"provider-value"}))
                }
            },
        ),
    );
    let (address, server) = crate::test_support::serve(backend).await;
    let router = fixture_router(directory.path(), address);
    for (provider_outcome, app_outcome) in [
        ("reset", "reset"),
        ("already_redeemed", "alreadyRedeemed"),
        ("not_needed", "notNeeded"),
        ("refused", "refused"),
    ] {
        let result = redeem(
            &router,
            "claude",
            "first",
            provider_outcome.into(),
            "E1741C43-3D9A-4448-9F4A-3C7E5906E852"
                .to_owned()
                .try_into()
                .unwrap(),
        )
        .await;
        assert_eq!(
            wire(response(result)).await,
            json!({"outcome":app_outcome,"reason":"provider-value"})
        );
    }
    let recorded = requests.lock().unwrap();
    assert_eq!(recorded.len(), 4);
    assert_eq!(
        recorded[0],
        json!({"provider":"claude","account_id":"first","reset_id":"reset","idempotency_key":"e1741c43-3d9a-4448-9f4a-3c7e5906e852"})
    );
    server.abort();
}

#[tokio::test]
async fn reset_redemption_deadline_exceeds_the_ordinary_router_budget() {
    let directory = tempfile::tempdir().unwrap();
    let backend = axum::Router::new().route(
        "/accounts/resets/redeem",
        axum::routing::post(|| async {
            tokio::time::pause();
            tokio::time::advance(
                crate::providers::router::ROUTER_BUDGET + std::time::Duration::from_secs(1),
            )
            .await;
            tokio::time::resume();
            Json(json!({"outcome":"reset","reason":null}))
        }),
    );
    let (address, server) = crate::test_support::serve(backend).await;
    let router = fixture_router(directory.path(), address);
    let result = redeem_codex(&router, "offer").await;
    assert_eq!(
        wire(response(result)).await,
        json!({"outcome":"reset","reason":null})
    );
    server.abort();
}

#[tokio::test]
async fn reset_transport_checks_error_status_before_json_and_marks_only_uncertain_submissions() {
    let directory = tempfile::tempdir().unwrap();
    let backend = axum::Router::new().route(
        "/accounts/resets/redeem",
        axum::routing::post(|Json(body): Json<Value>| async move {
            match body["reset_id"].as_str().unwrap() {
                "non-json-error" => (StatusCode::GATEWAY_TIMEOUT, "upstream timeout".into()),
                "unknown-error" => (
                    StatusCode::BAD_REQUEST,
                    json!({"error":{"code":"unexpected"}}).to_string(),
                ),
                "unconfirmed" => (
                    StatusCode::GATEWAY_TIMEOUT,
                    json!({"error":{"code":"redeem_unconfirmed"}}).to_string(),
                ),
                "invalid-json-success" => (StatusCode::OK, "truncated".into()),
                "invalid-shape-success" => {
                    (StatusCode::OK, json!({"outcome":"new-outcome"}).to_string())
                }
                "oversized-error" => (StatusCode::BAD_GATEWAY, "x".repeat(65 * 1024)),
                "oversized-success" => (StatusCode::OK, "x".repeat(65 * 1024)),
                _ => unreachable!(),
            }
        }),
    );
    let (address, server) = crate::test_support::serve(backend).await;
    let router = fixture_router(directory.path(), address);
    for (id, expected) in [
        ("non-json-error", "redeem_unconfirmed"),
        ("unknown-error", "router_request_refused"),
        ("unconfirmed", "redeem_unconfirmed"),
        ("invalid-json-success", "redeem_unconfirmed"),
        ("invalid-shape-success", "redeem_unconfirmed"),
        ("oversized-error", "redeem_unconfirmed"),
        ("oversized-success", "redeem_unconfirmed"),
    ] {
        let result = redeem_codex(&router, id).await;
        assert_eq!(
            unconfirmed(result.as_ref().err().unwrap()),
            expected == "redeem_unconfirmed"
        );
        assert_eq!(
            wire(response(result)).await["error"]["code"],
            expected,
            "{id}"
        );
    }
    server.abort();
    let router = Router::new(Some(
        crate::providers::router::RouterConfig::unreachable_for_test(
            directory.path().join("router-key"),
        ),
    ))
    .unwrap();
    let result = redeem_codex(&router, "offer").await;
    assert_eq!(
        wire(response(result)).await["error"]["code"],
        "router_unavailable"
    );
}

#[tokio::test]
async fn reset_truncated_error_bodies_preserve_the_status_submission_contract() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let directory = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let router = fixture_router(directory.path(), listener.local_addr().unwrap());
    let statuses = [400, 409, 503, 504, 500, 502, 302];
    let server = tokio::spawn(async move {
        for status in statuses {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buffer = [0; 8192];
            assert!(socket.read(&mut buffer).await.unwrap() > 0);
            socket
                .write_all(
                    format!("HTTP/1.1 {status} fixture\r\nContent-Length: 128\r\nConnection: close\r\n\r\n{{\"error\":")
                        .as_bytes(),
                )
                .await
                .unwrap();
            socket.shutdown().await.unwrap();
        }
    });
    for status in statuses {
        let result = redeem_codex(&router, "offer").await;
        let response = response(result);
        let (gateway_status, code) = if [400, 409, 503].contains(&status) {
            (StatusCode::BAD_GATEWAY, "router_request_refused")
        } else {
            (StatusCode::GATEWAY_TIMEOUT, "redeem_unconfirmed")
        };
        assert_eq!(response.status(), gateway_status, "HTTP {status}");
        assert_eq!(wire(response).await["error"]["code"], code, "HTTP {status}");
    }
    server.await.unwrap();
}

#[tokio::test]
async fn reset_connection_loss_after_submission_is_unconfirmed_but_reads_stay_neutral() {
    use tokio::io::AsyncReadExt;
    let directory = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let router = fixture_router(directory.path(), listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        for _ in 0..2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buffer = [0; 8192];
            assert!(socket.read(&mut buffer).await.unwrap() > 0);
        }
    });
    let result = redeem_codex(&router, "offer").await;
    assert_eq!(
        wire(response(result)).await["error"]["code"],
        "redeem_unconfirmed"
    );
    let error = router.get("accounts").await.unwrap_err();
    assert!(matches!(
        error.downcast_ref::<RouterError>(),
        Some(RouterError::RequestFailed)
    ));
    assert!(!error.to_string().contains("outcome"));
    server.await.unwrap();
}

#[test]
fn redemption_keys_must_be_uuids_and_normalize() {
    for value in [
        "default",
        "8dc8844a-15b0-4117-9c52-f61246c8012/",
        "8dc8844a-15b0-4117-9c52-f61246c8012g",
    ] {
        assert!(RedemptionKey::try_from(value.to_owned()).is_err());
    }
    let key = RedemptionKey::try_from("8DC8844A-15B0-4117-9C52-F61246C8012A".to_owned()).unwrap();
    assert_eq!(key.0, "8dc8844a-15b0-4117-9c52-f61246c8012a");
}
