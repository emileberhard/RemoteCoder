use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};

use crate::agents::jobs::model::*;
use crate::providers::antigravity::tests::fake_agent;
use crate::providers::antigravity::{Antigravity, AntigravitySettings, LEGACY_MODEL};
use crate::test_support::TestGateway;
use crate::wire::agent_jobs::{
    Caller, ContinueIntent, ContinueParams, ContinueRecipient, StartParams, StopParams,
};

struct Host {
    _directory: tempfile::TempDir,
    root: PathBuf,
    gateway: TestGateway,
}

impl Host {
    async fn start() -> Self {
        let directory = tempfile::tempdir_in("/tmp").unwrap();
        let root = directory.path().canonicalize().unwrap();
        std::fs::create_dir_all(root.join("antigravity")).unwrap();
        std::fs::create_dir_all(root.join("work")).unwrap();
        let gateway = launch(&root).await;
        Self {
            _directory: directory,
            root,
            gateway,
        }
    }

    async fn restart(self) -> Self {
        self.restart_with(|_| {}).await
    }

    async fn restart_with(self, offline: impl FnOnce(&Path)) -> Self {
        self.gateway.stop().await.unwrap();
        let Self {
            _directory,
            root,
            gateway,
        } = self;
        drop(gateway);
        offline(&root);
        let gateway = launch(&root).await;
        Self {
            _directory,
            root,
            gateway,
        }
    }

    fn provider(&self) -> std::sync::Arc<Antigravity> {
        self.gateway.job_antigravity().unwrap()
    }

    fn spec(&self, prompt: &str) -> JobSpec {
        JobSpec {
            prompt: prompt.into(),
            cwd: self.root.join("work"),
            settings: ExecutionSettings::Antigravity {
                model: LEGACY_MODEL.into(),
                effort: None,
                route: None,
            },
            tool_scope: ToolScope::Full,
            title: Some("Pong check".into()),
        }
    }

    async fn start_job(&self, name: &str, prompt: &str) -> JobId {
        self.start_job_from(name, prompt, Origin::TopLevel).await
    }

    async fn start_job_from(&self, name: &str, prompt: &str, origin: Origin) -> JobId {
        let id = JobId::for_mutation(Provider::Antigravity, name).unwrap();
        self.gateway
            .jobs
            .start(
                StartParams {
                    job_id: id.clone(),
                    spec: self.spec(prompt),
                    caller: Caller::Operator,
                },
                origin,
            )
            .await
            .unwrap();
        id
    }

    async fn until(&self, id: &JobId, wanted: impl Fn(&ExecutionState) -> bool) -> JobRecord {
        let mut last = None;
        let reached = tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                let job = self.gateway.jobs.read(id).await.unwrap().job;
                if wanted(&job.execution) {
                    return job;
                }
                last = Some(job.execution);
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await;
        reached.unwrap_or_else(|_| {
            panic!(
                "job {} never reached the expected state; last state {last:?}; ACP log:\n{}",
                id.as_str(),
                std::fs::read_to_string(self.root.join("antigravity/acp.log")).unwrap_or_default()
            )
        })
    }

    async fn terminal(&self, id: &JobId) -> Terminal {
        let job = self
            .until(id, |execution| {
                matches!(execution, ExecutionState::Terminal { .. })
            })
            .await;
        let ExecutionState::Terminal { terminal } = job.execution else {
            unreachable!()
        };
        terminal
    }

    fn acp(&self, method: &str) -> Vec<Value> {
        std::fs::read_to_string(self.root.join("antigravity/acp.log"))
            .unwrap_or_default()
            .lines()
            .map(|line| serde_json::from_str::<Value>(line).unwrap())
            .filter(|frame| frame["method"] == method)
            .collect()
    }

    async fn until_prompted(&self, count: usize) {
        tokio::time::timeout(Duration::from_secs(30), async {
            while self.acp("session/prompt").len() < count {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("Gemini never received the prompt");
    }
}

async fn launch(root: &Path) -> TestGateway {
    let agy = root.join("antigravity");
    let gateway = TestGateway::with_native_runtime(root);
    gateway
        .install_antigravity(AntigravitySettings::for_test(
            &fake_agent(&agy, "normal"),
            &agy,
        ))
        .await
        .unwrap();
    let provider = gateway.job_antigravity().unwrap();
    tokio::time::timeout(Duration::from_secs(60), async {
        while provider.health()["status"] == "unknown" {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("Antigravity discovery did not finish");
    gateway.host_identity().await.unwrap();
    gateway.jobs.initialize().await.unwrap();
    gateway.recover_antigravity().await.unwrap();
    gateway.jobs.start_driver().unwrap();
    gateway.mark_listening();
    gateway
}

fn reply(terminal: &Terminal) -> &str {
    match &terminal.result {
        ResultEvidence::Available { result } => &result.text,
        other => panic!("the job has no reply: {other:?}"),
    }
}

#[tokio::test]
async fn a_job_runs_once_in_its_own_workspace_with_agent_tools() {
    let host = Host::start().await;
    let id = host.start_job("pong", "Reply with exactly: pong").await;
    let terminal = host.terminal(&id).await;

    assert_eq!(terminal.outcome, JobOutcome::Completed);
    assert_eq!(reply(&terminal), "pong");
    let binding = terminal
        .execution
        .clone()
        .expect("the job kept its binding");
    let thread = Antigravity::job_thread_id(id.as_str());
    assert_eq!(binding.conversation.thread_id, thread);
    assert_eq!(binding.conversation.provider, Provider::Antigravity);

    let work = json!(host.root.join("work").to_str().unwrap());
    let opened = host
        .acp("session/new")
        .into_iter()
        .find(|open| open["params"]["cwd"] == work)
        .expect("the job opened its workspace");
    assert_eq!(opened["_processCwd"], work);
    assert_eq!(
        opened["_coordinationSocket"],
        json!(host.gateway.jobs.coordination_socket().unwrap())
    );
    assert_eq!(
        opened["params"]["mcpServers"][0]["name"],
        crate::agents::tools::NAMESPACE
    );
    let prompts = host.acp("session/prompt");
    assert_eq!(prompts.len(), 1);
    assert_eq!(
        prompts[0]["params"]["prompt"],
        json!([{"type": "text", "text": "Reply with exactly: pong"}])
    );

    host.gateway
        .validate_dispatch(
            "agent/jobs/items",
            json!({"params": {"jobId": id}}).as_object().unwrap(),
        )
        .await
        .unwrap();
    let page = host
        .gateway
        .agent_jobs_rpc("agent/jobs/items", json!({"jobId": id}))
        .await
        .unwrap();
    let items = page["data"].as_array().unwrap();
    assert!(
        items
            .iter()
            .any(|entry| entry["item"]["type"] == "userMessage")
    );
    assert!(
        items
            .iter()
            .any(|entry| entry["item"]["type"] == "agentMessage" && entry["item"]["text"] == "pong"),
        "the job's items page lacks the reply: {page}"
    );

    let again = host
        .provider()
        .dispatch_job(
            &thread,
            &binding.input_id,
            "Reply with exactly: pong",
            (LEGACY_MODEL, None),
            crate::providers::antigravity::SessionContext::default(),
            host.gateway.jobs.coordination_socket().unwrap(),
        )
        .await
        .unwrap_or_else(|_| panic!("a repeated dispatch must find the accepted turn"));
    assert_eq!(again, binding.turn_id);
    assert_eq!(
        host.acp("session/prompt").len(),
        1,
        "an accepted prompt was sent twice"
    );

    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn an_unplanned_stop_ends_the_job_interrupted_without_resending_it() {
    let host = Host::start().await;
    let id = host.start_job("restart", "slow").await;
    host.until(&id, |execution| {
        matches!(execution, ExecutionState::Running { .. })
    })
    .await;
    host.until_prompted(1).await;

    let host = host.restart().await;
    let terminal = host.terminal(&id).await;

    assert_eq!(
        terminal.outcome,
        JobOutcome::Stopped {
            effects: EffectEvidence::MayHaveRun
        }
    );
    let ResultEvidence::Unavailable { reason } = &terminal.result else {
        panic!("an interrupted job reported a result");
    };
    assert!(reason.contains("RemoteCoder stopped while this response was running"));
    assert!(reason.contains("never sends an accepted prompt again"));
    assert_eq!(host.acp("session/prompt").len(), 1);
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn planned_restart_retains_the_running_antigravity_job_binding() {
    let host = Host::start().await;
    let id = host.start_job("planned-restart", "slow").await;
    let job = host
        .until(&id, |state| matches!(state, ExecutionState::Running { .. }))
        .await;
    let binding = job.execution.binding().unwrap().clone();
    let provider = host.provider();
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let thread = provider
                .read_thread(&json!({
                    "threadId": binding.conversation.thread_id, "includeTurns": true,
                }))
                .await
                .unwrap();
            if thread["thread"]["turns"][0]["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|item| item["type"] == "agentMessage")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("the first native response never arrived");

    host.gateway.suspend_antigravity_for_restart().await;
    let host = host.restart().await;
    let terminal = host.terminal(&id).await;
    assert_eq!(terminal.execution.as_ref(), Some(&binding));
    assert_eq!(terminal.outcome, JobOutcome::Completed);
    assert!(reply(&terminal).ends_with("pong"));
    let prompts = host.acp("session/prompt");
    assert_eq!(prompts.len(), 2);
    assert_eq!(
        prompts[1]["params"]["sessionId"],
        prompts[0]["params"]["sessionId"]
    );
    assert_eq!(
        prompts[1]["_coordinationSocket"],
        prompts[0]["_coordinationSocket"]
    );
    assert!(
        prompts[1]["params"]["prompt"][0]["text"]
            .as_str()
            .unwrap()
            .starts_with("RemoteCoder recovery notice:")
    );
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn antigravity_job_message_steers_only_the_exact_turn_and_records_its_receipt() {
    let host = Host::start().await;
    let id = host.start_job("live-message", "steer hold").await;
    let job = host
        .until(&id, |state| matches!(state, ExecutionState::Running { .. }))
        .await;
    let binding = job.execution.binding().unwrap();
    host.until_prompted(1).await;

    let response = host
        .gateway
        .jobs
        .gateway()
        .unwrap()
        .deliver_job_input(
            &binding.conversation,
            "delivery",
            "steered prompt",
            Some("wrong"),
        )
        .await
        .unwrap();
    assert_eq!(response["deliveryState"]["kind"], "blocked");
    let gateway = host.gateway.jobs.gateway().unwrap();
    let response = gateway
        .deliver_job_input(
            &binding.conversation,
            "delivery",
            "steered prompt",
            Some(&binding.turn_id),
        )
        .await
        .unwrap();
    assert_eq!(response["deliveryState"]["kind"], "accepted");
    let terminal = host.terminal(&id).await;
    assert_eq!(terminal.execution.as_ref(), Some(binding));
    assert!(reply(&terminal).ends_with("steered reply"));
    let retried = gateway
        .deliver_job_input(
            &binding.conversation,
            "delivery",
            "steered prompt",
            Some(&binding.turn_id),
        )
        .await
        .unwrap();
    assert_eq!(retried["deliveryState"]["kind"], "recorded");
    assert_eq!(host.acp("session/prompt").len(), 2);
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn a_turn_that_ended_before_running_was_saved_keeps_its_exact_turn() {
    let host = Host::start().await;
    let id = host.start_job("unsaved-running", "slow").await;
    let running = host
        .until(&id, |execution| {
            matches!(execution, ExecutionState::Running { .. })
        })
        .await;
    let binding = running.execution.binding().unwrap().clone();
    host.until_prompted(1).await;

    let host = host
        .restart_with(|root| {
            let path = root.join(format!("agent-jobs/v1/jobs/{}.json", id.as_str()));
            let mut job: JobRecord =
                serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            job.execution = ExecutionState::Dispatching {
                conversation: binding.conversation.clone(),
                input_id: binding.input_id.clone(),
            };
            std::fs::write(&path, serde_json::to_vec(&job).unwrap()).unwrap();
        })
        .await;
    let terminal = host.terminal(&id).await;

    assert_eq!(terminal.execution.as_ref(), Some(&binding));
    assert_eq!(
        terminal.outcome,
        JobOutcome::Stopped {
            effects: EffectEvidence::MayHaveRun
        }
    );
    assert_eq!(host.acp("session/prompt").len(), 1);
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn stop_cancels_the_jobs_response_and_continue_resumes_the_same_session() {
    let host = Host::start().await;
    let parent = host
        .gateway
        .agent_conversation("6e76341f-f81c-5418-b4cb-ebefa71be1c2")
        .unwrap();
    let id = host
        .start_job_from(
            "stop",
            "slow",
            Origin::Parent {
                conversation: parent.clone(),
            },
        )
        .await;
    let running = host
        .until(&id, |execution| {
            matches!(execution, ExecutionState::Running { .. })
        })
        .await;
    host.until_prompted(1).await;
    let pid = host.acp("session/prompt")[0]["_pid"].as_i64().unwrap() as i32;
    let process = crate::platform::process::identify_instance(pid)
        .unwrap()
        .unwrap();
    let proven = host.gateway.job_process_context(process).await.unwrap();
    let binding = running.execution.binding().unwrap();
    assert_eq!(proven.conversation, binding.conversation);
    assert_eq!(proven.turn_id.as_deref(), Some(binding.turn_id.as_str()));
    let captured = host.gateway.jobs.contexts.capture(proven).await;
    let caller = Caller::Captured {
        context_id: captured.context_id,
    };
    assert!(
        matches!(host.gateway.resolve_job_caller(&caller).await.unwrap(),
        Origin::Parent { conversation } if conversation == binding.conversation)
    );

    let page = host
        .gateway
        .cluster_agents_rpc(
            "conversation/agents/list",
            json!({"threadId": parent.thread_id}),
        )
        .await
        .unwrap();
    let row = page["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["jobId"] == id.as_str())
        .expect("the parent does not list its Antigravity child")
        .clone();
    assert_eq!(row["provider"], "antigravity");
    assert_eq!(row["model"], LEGACY_MODEL);
    assert_eq!(row["capabilities"]["message"], true);
    assert_eq!(row["capabilities"]["askParent"], true);
    assert_eq!(row["capabilities"]["stop"], true);
    assert_eq!(row["capabilities"]["openConversation"], true);
    let legacy = crate::gateway::rpc_methods::withhold_antigravity_conversations(page, false);
    let legacy_row = legacy["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["jobId"] == id.as_str())
        .unwrap();
    assert_eq!(legacy_row["capabilities"]["openConversation"], false);
    let read = host
        .gateway
        .cluster_agents_rpc(
            "conversation/agents/read",
            json!({"agentId": row["id"], "threadId": parent.thread_id}),
        )
        .await
        .unwrap();
    assert!(
        read.to_string().contains("slow"),
        "a running job's read must come from its Antigravity conversation: {read}"
    );
    host.gateway
        .jobs
        .stop(StopParams {
            job_id: id.clone(),
            mutation_id: "stop-1".into(),
        })
        .await
        .unwrap();
    let terminal = host.terminal(&id).await;
    assert!(matches!(
        terminal.outcome,
        JobOutcome::Stopped {
            effects: EffectEvidence::MayHaveRun
        }
    ));
    assert_eq!(host.acp("session/cancel").len(), 1);
    assert!(host.gateway.resolve_job_caller(&caller).await.is_err());

    let next = JobId::for_mutation(Provider::Antigravity, "continue").unwrap();
    host.gateway
        .jobs
        .continue_job(
            ContinueParams {
                job_id: next.clone(),
                agent_id: running.agent_id.clone(),
                prompt: "Reply with exactly: pong".into(),
                settings: None,
                expected_previous_job_id: Some(id.clone()),
                intent: ContinueIntent::Explicit,
                recipient: ContinueRecipient::Current,
                caller: Caller::Operator,
            },
            Origin::TopLevel,
        )
        .await
        .unwrap();
    let continued = host.terminal(&next).await;
    assert_eq!(continued.outcome, JobOutcome::Completed);
    assert_eq!(reply(&continued), "pong");
    assert_eq!(
        continued.execution.unwrap().conversation.thread_id,
        Antigravity::job_thread_id(id.as_str()),
        "Continue moved to another conversation"
    );
    assert_eq!(host.acp("session/prompt").len(), 2);
    let resumed = host.acp("session/resume");
    assert_eq!(resumed.len(), 1);
    assert_eq!(resumed[0]["params"]["sessionId"], "fake-session");
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn a_host_without_agy_refuses_the_job_before_storing_it() {
    let directory = tempfile::tempdir_in("/tmp").unwrap();
    let root = directory.path().canonicalize().unwrap();
    let gateway = TestGateway::with_native_runtime(&root);
    let id = JobId::for_mutation(Provider::Antigravity, "absent").unwrap();
    let error = gateway
        .jobs
        .start(
            StartParams {
                job_id: id.clone(),
                spec: JobSpec {
                    prompt: "Reply with exactly: pong".into(),
                    cwd: root.clone(),
                    settings: ExecutionSettings::Antigravity {
                        model: LEGACY_MODEL.into(),
                        effort: None,
                        route: None,
                    },
                    tool_scope: ToolScope::Full,
                    title: None,
                },
                caller: Caller::Operator,
            },
            Origin::TopLevel,
        )
        .await
        .unwrap_err();
    assert!(
        format!("{error:#}").contains("--host"),
        "the refusal must name the remote-owner route: {error:#}"
    );
    assert!(gateway.jobs.store().await.unwrap().read(id).await.is_err());
}

#[tokio::test]
async fn a_message_to_a_gemini_chat_starts_its_next_turn_once_or_steers_the_running_one() {
    let host = Host::start().await;
    let gateway = host.gateway.jobs.gateway().unwrap();
    let queue = tokio::spawn(std::sync::Arc::clone(&gateway).thread_queue_loop());
    let provider = host.provider();
    let thread = provider
        .start_thread(&json!({"cwd": host.root.join("work")}))
        .await
        .unwrap()["thread"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let message = |id: &str, text: &str| {
        let request = json!({
            "threadId": thread, "caller": {"kind": "operator"}, "action": "message",
            "input": {"deliveryId": id, "text": text},
        });
        let gateway = std::sync::Arc::clone(&gateway);
        async move {
            let record = gateway
                .cluster_rpc(
                    &crate::auth::installation_credentials::Grant::Operator,
                    "agent/conversation/operate",
                    request,
                )
                .await
                .unwrap();
            record["deliveryState"]["kind"].as_str().unwrap().to_owned()
        }
    };
    let read = gateway
        .cluster_rpc(
            &crate::auth::installation_credentials::Grant::Operator,
            "agent/conversation/operate",
            json!({"threadId": thread, "caller": {"kind": "operator"}, "action": "read"}),
        )
        .await
        .unwrap();
    assert_eq!(read["thread"]["id"], thread);
    let conversation = gateway.agent_conversation(&thread).unwrap();
    let redeliver = |id: &'static str, text: &'static str| {
        let gateway = std::sync::Arc::clone(&gateway);
        let conversation = conversation.clone();
        async move {
            let response = gateway
                .deliver_job_input(&conversation, id, text, None)
                .await
                .unwrap();
            response["deliveryState"]["kind"]
                .as_str()
                .unwrap()
                .to_owned()
        }
    };
    let until_idle = || async {
        tokio::time::timeout(Duration::from_secs(30), async {
            while provider.active_turn_id(&thread).is_some() {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("the turn never ended");
    };

    assert_eq!(message("idle", "steer hold").await, "accepted");
    host.until_prompted(1).await;
    assert_eq!(redeliver("idle", "steer hold").await, "recorded");
    assert_eq!(message("running", "steered prompt").await, "accepted");
    until_idle().await;
    assert_eq!(redeliver("idle", "steer hold").await, "recorded");
    assert_eq!(redeliver("idle", "other text").await, "blocked");
    assert_eq!(redeliver("running", "steered prompt").await, "recorded");
    assert_eq!(host.acp("session/prompt").len(), 2);
    queue.abort();
    host.gateway.stop().await.unwrap();
}

#[tokio::test]
async fn a_gemini_fork_keeps_the_agent_that_wrote_a_message() {
    let host = Host::start().await;
    let parent = host
        .gateway
        .agent_conversation("6e76341f-f81c-5418-b4cb-ebefa71be1c2")
        .unwrap();
    let id = host
        .start_job_from(
            "sender",
            "Reply with exactly: pong",
            Origin::Parent {
                conversation: parent.clone(),
            },
        )
        .await;
    let binding = host.terminal(&id).await.execution.unwrap();
    let source = binding.conversation.thread_id;
    let gateway = host.gateway.jobs.gateway().unwrap();
    let items = async |thread: &str| {
        gateway
            .chat_items(thread, None, "asc", None, 50)
            .await
            .unwrap()["data"]
            .take()
    };
    let original = items(&source).await;
    let sender = &original[0]["item"]["rcInput"];
    assert_eq!(sender["agent"]["sender"]["threadId"], parent.thread_id);
    let reply = &original.as_array().unwrap().last().unwrap()["item"]["id"];
    for params in [
        json!({"lastTurnId":binding.turn_id}),
        json!({"lastTurnId":binding.turn_id,"lastItemId":reply}),
    ] {
        let fork = gateway.fork_chat(&source, params).await.unwrap();
        let copied = items(fork["thread"]["id"].as_str().unwrap()).await;
        assert_eq!(&copied[0]["item"]["rcInput"], sender);
    }
    host.gateway.stop().await.unwrap();
}
