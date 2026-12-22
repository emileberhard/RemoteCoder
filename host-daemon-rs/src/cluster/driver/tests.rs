use super::*;
use crate::agents::jobs::model::*;
use crate::agents::jobs::store::fingerprint;
use crate::cluster::link::reconnect_tests::{Peer, accept_peer, receive, reply};
use crate::test_support::TestGateway;
use tokio::sync::oneshot;

#[tokio::test]
async fn cluster_reachable_member_expedites_its_pending_delivery() -> Result<()> {
    let directory = tempfile::tempdir()?;
    let gateway = TestGateway::with_native_runtime(directory.path());
    let link = gateway.cluster_link().await?;
    let Peer {
        listener,
        identity,
        hello,
        ..
    } = Peer::joined(link.clone(), directory.path()).await;
    let host = hello.host.clone();
    let record = link.store.resolve(&host).await?;
    let refused = tokio::spawn(async move {
        for _ in 0..2 {
            let (stream, _) = listener.accept().await.unwrap();
            drop(stream);
        }
        listener
    });
    let store = gateway.jobs.store().await?;
    let mut job = crate::agents::jobs::store_tests::job(87);
    job.recipient = Recipient::Remote {
        host: host.clone(),
        incarnation: hello.incarnation.clone(),
        conversation: ConversationIdentity {
            provider: Provider::Codex,
            provider_home: ProviderHome::Known {
                path: directory.path().join("codex"),
            },
            thread_id: crate::ids::new_session_uuid(),
        },
    };
    let (job, _) = store.admit(job).await?;
    let at = crate::time::unix_millis() - 60 * 60 * 1000;
    let job = store
        .advance(
            job.job_id.clone(),
            job.revision,
            ExecutionState::Terminal {
                terminal: Terminal {
                    at_ms: Some(at),
                    execution: None,
                    git: GitSnapshot::Unknown {
                        reason: "fixture".into(),
                    },
                    outcome: JobOutcome::Completed,
                    result: ResultEvidence::Unavailable {
                        reason: "fixture".into(),
                    },
                    completion: Completion::Required {
                        payload: CompletionPayload::Prepared {
                            delivery_id: format!("{}:completion", job.job_id.as_str()),
                            fingerprint: fingerprint(b"Child finished."),
                            text: "Child finished.".into(),
                        },
                        delivery: DeliveryState::Pending,
                    },
                    cleanup: CleanupState::Complete,
                },
            },
            at,
        )
        .await?;
    gateway.jobs.deliver_obligations(job.clone()).await?;
    let deadline = gateway
        .jobs
        .next_delivery_due()
        .expect("failed delivery has backoff");
    assert!(deadline > tokio::time::Instant::now() + Duration::from_secs(60));
    let listener = refused.await?;
    let (release, released) = oneshot::channel();
    let server = tokio::spawn(async move {
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        let request = receive(&mut socket).await;
        assert_eq!(request["method"], "agent/jobs/deliver");
        reply(
            &mut socket,
            &request,
            json!({"deliveryState":DeliveryState::Accepted { receipt: "fixture".into() }}),
        )
        .await;
        released.await.unwrap();
    });
    let shutdown = tokio_util::sync::CancellationToken::new();
    let worker = tokio::spawn(member_worker(
        Arc::downgrade(&gateway),
        record,
        Arc::new(tokio::sync::Semaphore::new(1)),
        shutdown.clone(),
    ));
    let mut changes = store.member_changes(host.clone()).await?;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let latest = store.read(job.job_id.clone()).await?;
            if matches!(latest.execution, ExecutionState::Terminal { terminal }
                if matches!(terminal.completion, Completion::Required { delivery: DeliveryState::Accepted { .. }, .. })) {
                break Ok::<_, anyhow::Error>(());
            }
            changes.changed().await?;
        }
    }).await??;
    assert!(tokio::time::Instant::now() < deadline);
    assert_eq!(
        link.members().await?[0].reachability.state,
        crate::cluster::link::ReachabilityState::Reachable
    );
    shutdown.cancel();
    worker.await??;
    release.send(()).unwrap();
    server.await?;
    Ok(())
}
