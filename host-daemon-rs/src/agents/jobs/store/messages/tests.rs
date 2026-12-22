use super::*;
use crate::agents::jobs::store_tests::open_store;

fn message(id: &str, at_ms: i64) -> MessageRecord {
    MessageRecord {
        delivery_id: id.into(),
        request_fingerprint: fingerprint(format!("request-{id}").as_bytes()),
        payload_fingerprint: fingerprint(b"frozen original envelope"),
        sender: Origin::TopLevel,
        requested_target: MessageTarget::Selector {
            selector: "missing-target".into(),
        },
        text: Some("frozen original envelope".into()),
        resolved: None,
        delivery_state: DeliveryState::Pending,
        created_at_ms: at_ms,
        updated_at_ms: at_ms,
    }
}

#[tokio::test]
async fn sender_receipts_survive_reopen_and_freeze_payload_before_resolution() {
    let root = tempfile::tempdir().unwrap();
    let store = open_store(root.path().into()).await.unwrap();
    let original = message("durable-id", 100);
    store.admit_message(original.clone()).await.unwrap();
    let failed = store
        .update_message(
            original.delivery_id.clone(),
            DeliveryState::Failed {
                reason: "target does not exist".into(),
            },
            101,
        )
        .await
        .unwrap();
    drop(store);
    let store = open_store(root.path().into()).await.unwrap();
    assert_eq!(
        store
            .message(original.delivery_id.clone())
            .await
            .unwrap()
            .delivery_state,
        failed.delivery_state
    );
    let mut duplicate = original.clone();
    duplicate.text = Some("changed computed envelope after sender moved".into());
    let retained = store.admit_message(duplicate).await.unwrap();
    assert_eq!(retained.text, original.text);
    assert_eq!(retained.delivery_state, failed.delivery_state);
    assert!(
        store
            .existing_message(original.delivery_id, fingerprint(b"different raw request"))
            .await
            .unwrap_err()
            .to_string()
            .contains("different sender, target or message")
    );
}

#[tokio::test]
async fn settled_payload_expiry_preserves_receipts_and_pins_unresolved_text() {
    let root = tempfile::tempdir().unwrap();
    let store = open_store(root.path().into()).await.unwrap();
    let reason = || "fixture reason".to_owned();
    let states = [
        (
            DeliveryState::Accepted {
                receipt: "native accepted input receipt".into(),
            },
            true,
        ),
        (
            DeliveryState::Submitted {
                route: "claudeNative".into(),
            },
            true,
        ),
        (DeliveryState::Failed { reason: reason() }, true),
        (DeliveryState::Pending, false),
        (DeliveryState::Uncertain { reason: reason() }, false),
        (DeliveryState::Blocked { reason: reason() }, false),
        (DeliveryState::Unreachable { reason: reason() }, false),
    ];
    for (index, (state, _)) in states.iter().enumerate() {
        let id = index.to_string();
        store.admit_message(message(&id, 100)).await.unwrap();
        store.update_message(id, state.clone(), 101).await.unwrap();
    }
    store
        .admit_message(message("later-id", 102 + RETENTION_MS))
        .await
        .unwrap();
    for (index, (state, settled)) in states.into_iter().enumerate() {
        let id = index.to_string();
        let original = message(&id, 100);
        let retained = store.message(id.clone()).await.unwrap();
        assert_eq!(retained.settled(), settled, "{state:?}");
        assert_eq!(
            retained.text,
            original.text.filter(|_| !settled),
            "{state:?}"
        );
        assert_eq!(retained.request_fingerprint, original.request_fingerprint);
        assert_eq!(retained.payload_fingerprint, original.payload_fingerprint);
        assert_eq!(retained.delivery_state, state);
        let late = store
            .update_message(id, DeliveryState::Pending, 103 + RETENTION_MS)
            .await;
        assert_eq!(late.is_err(), settled, "{state:?}");
    }
}
