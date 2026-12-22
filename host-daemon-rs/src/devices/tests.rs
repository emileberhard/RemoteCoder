use serde_json::json;

use super::*;
use crate::config::HostPaths;

fn alert_token(seed: u8) -> String {
    format!("a1{seed:02x}").repeat(16)
}

fn registration(seed: u8) -> DeviceRegistration {
    fixture_registration(seed)
}

fn registration_with(seed: u8, edit: impl FnOnce(&mut serde_json::Value)) -> DeviceRegistration {
    let mut value = fixture_registration_json(seed);
    edit(&mut value);
    serde_json::from_value(value).expect("edited fixture registration")
}

#[tokio::test]
async fn concurrent_registrations_through_separate_handles_are_all_kept() {
    let first = DeviceRegistry::temporary();
    let second = first.clone();
    let mut tasks = Vec::new();
    for seed in 1..=16u8 {
        let registry = if seed % 2 == 0 {
            first.clone()
        } else {
            second.clone()
        };
        tasks.push(tokio::spawn(async move {
            registry
                .register(registration(seed))
                .await
                .expect("register");
        }));
    }
    for task in tasks {
        task.await.expect("registration task");
    }
    assert_eq!(first.alert_targets().await.unwrap().len(), 16);
}

#[tokio::test]
async fn registering_replaces_the_devices_whole_token_set() {
    let registry = DeviceRegistry::temporary();
    registry.register(registration(1)).await.unwrap();
    registry
        .register(registration_with(1, |value| {
            value["tokens"] = json!({"alert": alert_token(7)});
        }))
        .await
        .unwrap();

    let targets = registry.alert_targets().await.unwrap();
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].destination.token.as_str(), alert_token(7));
    assert!(registry.voip_destination().await.unwrap().is_none());
    assert!(registry.location_target().await.unwrap().is_none());

    registry
        .register(registration_with(2, |value| {
            value["tokens"] = json!({"alert": alert_token(7)});
        }))
        .await
        .unwrap();
    let targets = registry.alert_targets().await.unwrap();
    assert_eq!(targets.len(), 1);
    assert_eq!(
        targets[0].destination.device_id(),
        registration(2).device_id.as_str()
    );
}

#[tokio::test]
async fn invalidation_only_removes_the_token_that_was_rejected() {
    let registry = DeviceRegistry::temporary();
    registry.register(registration(1)).await.unwrap();
    let rejected = registry
        .alert_targets()
        .await
        .unwrap()
        .remove(0)
        .destination;
    registry
        .register(registration_with(1, |value| {
            value["tokens"]["alert"] = json!(alert_token(8));
        }))
        .await
        .unwrap();

    registry.invalidate(&rejected, TokenKind::Alert).await;
    let targets = registry.alert_targets().await.unwrap();
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].destination.token.as_str(), alert_token(8));

    let unknown = registration(2).device_id;
    assert!(!registry.unregister(&unknown).await.unwrap());
    assert_eq!(registry.alert_targets().await.unwrap().len(), 1);
    assert!(registry.unregister("not-a-uuid").await.is_err());

    let current = targets[0].destination.clone();
    registry.invalidate(&current, TokenKind::Alert).await;
    assert!(registry.alert_targets().await.unwrap().is_empty());
    assert!(registry.voip_destination().await.unwrap().is_some());
}

#[tokio::test]
async fn the_registry_holds_at_most_thirty_two_devices() {
    let registry = DeviceRegistry::temporary();
    let mut store = DeviceStore::default();
    for seed in 1..=32u8 {
        store.upsert(registration(seed), 1).unwrap();
    }
    private_state::write_json(&registry.path, &store).unwrap();
    assert!(matches!(
        registry.register(registration(33)).await,
        Err(RegisterError::Full(_))
    ));
    registry.register(registration(32)).await.unwrap();
    assert_eq!(registry.alert_targets().await.unwrap().len(), 32);
}

#[tokio::test]
async fn an_unreadable_registry_is_reported_and_never_overwritten() {
    for contents in [
        "{not json",
        r#"{"version":1,"devices":[]}"#,
        r#"{"version":3,"devices":[]}"#,
    ] {
        let registry = DeviceRegistry::temporary();
        std::fs::write(&registry.path, contents).unwrap();
        assert!(registry.alert_targets().await.is_err());
        assert!(matches!(
            registry.register(registration(2)).await,
            Err(RegisterError::Unavailable(_))
        ));
        assert_eq!(std::fs::read_to_string(&registry.path).unwrap(), contents);
    }
}

const FLEET_A: &str = "AAAAAAAA-0000-4000-8000-00000000000A";
const FLEET_B: &str = "bbbbbbbb-0000-4000-8000-00000000000b";

fn fleet_token(seed: u8) -> String {
    format!("f1{seed:02x}").repeat(16)
}

fn with_fleet(seed: u8, hosts: serde_json::Value) -> DeviceRegistration {
    registration_with(seed, |value| {
        value["tokens"]["fleetActivity"] = json!({"token": fleet_token(seed), "hosts": hosts});
    })
}

#[tokio::test]
async fn a_fleet_activity_registration_keeps_its_declared_hosts() {
    let registry = DeviceRegistry::temporary();
    registry
        .register(with_fleet(1, json!([FLEET_A, FLEET_B])))
        .await
        .unwrap();
    let targets = registry.fleet_activity_targets().await.unwrap();
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].destination.token.as_str(), fleet_token(1));
    assert_eq!(
        targets[0].hosts,
        vec![FLEET_A.to_lowercase(), FLEET_B.to_lowercase()]
    );

    registry.register(registration(1)).await.unwrap();
    assert!(registry.fleet_activity_targets().await.unwrap().is_empty());
}

#[tokio::test]
async fn invalid_registrations_are_refused_unwritten() {
    let registry = DeviceRegistry::temporary();
    let many: Vec<String> = (0..33)
        .map(|index| format!("00000000-0000-4000-8000-{index:012}"))
        .collect();
    for registration in [
        with_fleet(1, json!([])),
        with_fleet(1, json!(["not-a-host"])),
        with_fleet(1, json!([FLEET_A, FLEET_A.to_lowercase()])),
        with_fleet(1, json!(many)),
        registration_with(1, |value| value["bundleId"] = json!("someone.else")),
    ] {
        assert!(matches!(
            registry.register(registration).await,
            Err(RegisterError::Invalid(_))
        ));
    }
    assert!(!registry.path.exists());
}

#[tokio::test]
async fn voip_and_location_go_to_the_most_recently_registered_device() {
    let registry = DeviceRegistry::temporary();
    registry.register(registration(1)).await.unwrap();
    registry
        .register(registration_with(2, |value| {
            value["tokens"]["location"]["navigation"]["eventBaseUrl"] =
                json!("https://second.example");
        }))
        .await
        .unwrap();
    let voip = registry.voip_destination().await.unwrap().unwrap();
    assert_eq!(voip.device_id(), registration(2).device_id);
    let location = registry.location_target().await.unwrap().unwrap();
    assert_eq!(location.navigation.event_base_url, "https://second.example");

    registry.register(registration(1)).await.unwrap();
    let voip = registry.voip_destination().await.unwrap().unwrap();
    assert_eq!(voip.device_id(), registration(1).device_id);
}

#[tokio::test]
async fn tokens_never_appear_in_debug_output_or_the_journaled_entry() {
    let registry = DeviceRegistry::temporary();
    let recorded = registry.register(registration(1)).await.unwrap();
    let recorded = recorded.to_string();
    let debug = format!("{:?}", registration(1));
    let target = format!("{:?}", registry.alert_targets().await.unwrap());
    for text in [recorded, debug, target] {
        for kind in [0xa1u8, 0xa3, 0xa4] {
            assert!(
                !text.contains(&format!("{kind:02x}01").repeat(16)),
                "{text}"
            );
        }
    }
}

#[test]
fn a_token_must_be_hexadecimal_of_plausible_length() {
    assert!(Token::try_from("ab".repeat(16)).is_ok());
    assert!(Token::try_from("ab".repeat(15)).is_err());
    assert!(Token::try_from("ab".repeat(129)).is_err());
    assert!(Token::try_from("zz".repeat(16)).is_err());
    assert_eq!(
        Token::try_from(format!(" {} ", "AB".repeat(16)))
            .unwrap()
            .as_str(),
        "ab".repeat(16)
    );
}

#[test]
fn event_base_url_must_be_a_plain_http_or_https_origin() {
    let inputs = |url: &str| NavigationStartInputs {
        event_base_url: url.to_string(),
        setup_ready: true,
        authorization: "authorizedAlways".to_string(),
        full_accuracy: true,
        google_terms_accepted: true,
    };
    assert_eq!(
        inputs(" https://gateway.example:8443/ ")
            .normalized_event_base_url()
            .unwrap(),
        "https://gateway.example:8443"
    );
    for rejected in [
        "https://",
        "ftp://gateway.example",
        "gateway.example",
        "https://user:secret@gateway.example",
        "https://gateway.example?next=1",
        "https://gateway.example#frag",
    ] {
        assert!(inputs(rejected).validate().is_err(), "{rejected}");
    }
}

#[tokio::test]
async fn the_shared_fixture_registration_is_accepted() {
    let fixture: DeviceRegistration = serde_json::from_str(include_str!(
        "../../../protocol-fixtures/devices/register.json"
    ))
    .expect("fixture registration");
    let registry = DeviceRegistry::temporary();
    registry.register(fixture).await.unwrap();
    assert_eq!(registry.alert_targets().await.unwrap().len(), 1);
    assert!(registry.location_target().await.unwrap().is_some());
}

#[test]
fn device_settings_use_the_gateway_configuration_source() {
    let directory = tempfile::tempdir().unwrap();
    let paths = HostPaths::from_home(directory.path().to_owned()).unwrap();
    let sources =
        crate::config::ConfigSources::from_file_vars(std::collections::HashMap::from([(
            "RC_APNS_BUNDLE_ID".into(),
            "fixture.bundle.dev".into(),
        )]));
    let registry = DeviceRegistry::open(&paths, &sources).unwrap();
    assert_eq!(registry.bundle_id(), "fixture.bundle.dev");
}
