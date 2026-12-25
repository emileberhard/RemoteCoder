use super::super::model::*;
use super::super::store::fingerprint;
use super::super::store_tests::running_retry_fixture;
use crate::test_support::TestGateway;

async fn stopped_while_running(gateway: &TestGateway, sequence: u8) -> JobRecord {
    let store = gateway.jobs.store().await.unwrap();
    let running = running_retry_fixture(store, sequence).await;
    store
        .request_stop(running.job_id, "stop-fixture".into(), 104)
        .await
        .unwrap()
}

#[tokio::test]
async fn a_finished_job_with_an_unsettled_completion_never_reaches_the_provider_stop() {
    let directory = tempfile::tempdir().unwrap();
    let gateway = TestGateway::with_native_runtime(directory.path());
    let stopped = stopped_while_running(&gateway, 1).await;
    let store = gateway.jobs.store().await.unwrap();
    let finished = store
        .advance(
            stopped.job_id.clone(),
            stopped.revision,
            ExecutionState::Terminal {
                terminal: Terminal {
                    at_ms: Some(105),
                    execution: stopped.execution.binding().cloned(),
                    git: GitSnapshot::Unknown {
                        reason: "fixture".into(),
                    },
                    outcome: JobOutcome::Stopped {
                        effects: EffectEvidence::MayHaveRun,
                    },
                    result: ResultEvidence::Unavailable {
                        reason: "fixture".into(),
                    },
                    completion: Completion::Required {
                        payload: CompletionPayload::Prepared {
                            delivery_id: format!("{}:completion", stopped.job_id.as_str()),
                            fingerprint: fingerprint(b"Child stopped."),
                            text: "Child stopped.".into(),
                        },
                        delivery: DeliveryState::Submitted {
                            route: "conversation".into(),
                        },
                    },
                    cleanup: CleanupState::Complete,
                },
            },
            105,
        )
        .await
        .unwrap();
    assert!(matches!(finished.stop, StopState::Requested { .. }));
    assert_eq!(store.pending_ids().await.unwrap(), [finished.job_id]);

    let unapplied = gateway
        .jobs
        .apply_pending_stops(Provider::Codex)
        .await
        .unwrap();

    assert_eq!(unapplied, []);
}

#[tokio::test]
async fn a_stop_the_provider_refuses_is_reported_for_its_conversation_instead_of_failing() {
    let directory = tempfile::tempdir().unwrap();
    let gateway = TestGateway::with_native_runtime(directory.path());
    let stopped = stopped_while_running(&gateway, 1).await;
    let thread = stopped.execution.conversation().unwrap().thread_id.clone();

    let unapplied = gateway
        .jobs
        .apply_pending_stops(Provider::Codex)
        .await
        .unwrap();

    let [stop] = unapplied.as_slice() else {
        panic!("expected one unapplied Stop: {unapplied:?}");
    };
    assert!(stop.blocks_turn(&thread, "failed-0"));
    assert!(!stop.blocks_turn(&thread, "a-newer-turn"));
    assert!(stop.reason.contains("not hosted by this gateway"));
    assert_eq!(
        gateway
            .jobs
            .apply_pending_stops(Provider::Claude)
            .await
            .unwrap(),
        []
    );
}
