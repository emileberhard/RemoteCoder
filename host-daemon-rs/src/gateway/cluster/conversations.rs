use super::*;
use crate::agents::jobs::model::Provider;
use crate::providers::claude::projection::SortDirection;
use crate::rpc::error::ErrorKind;

#[derive(Clone, Copy)]
pub(super) enum PlainConversationAction {
    Items,
    Stop,
}

impl PlainConversationAction {
    pub(super) fn for_method(method: &str) -> Option<Self> {
        match method {
            "agent/conversation/items" => Some(Self::Items),
            "agent/conversation/stop" => Some(Self::Stop),
            _ => None,
        }
    }
}

impl Gateway {
    pub(super) async fn plain_conversation_operation(
        &self,
        action: PlainConversationAction,
        request: Value,
        caller: Caller,
    ) -> Result<Value> {
        let thread = request["threadId"]
            .as_str()
            .context("threadId is required")?;
        let conversation = self.agent_conversation(thread)?;
        let origin = self.resolve_job_caller(&caller).await?;
        match &origin {
            Origin::TopLevel => {}
            Origin::Parent { conversation: own } if *own == conversation => {}
            _ => {
                return Err(cluster_error(
                    ErrorClass::Refused,
                    "Inspecting or stopping another plain conversation requires operator access",
                )
                .into());
            }
        }
        match action {
            PlainConversationAction::Items => {
                let page = self
                    .agent_items_page(
                        thread,
                        decode(request["input"]["sortDirection"].clone())?,
                        request["input"]["cursor"].clone(),
                    )
                    .await?;
                Ok(json!({"conversation": conversation, "page": page}))
            }
            PlainConversationAction::Stop => {
                self.authorize_conversation(&caller, &conversation).await?;
                self.stop_native_conversation(&conversation).await
            }
        }
    }

    pub(in crate::gateway) async fn agent_items_page(
        &self,
        thread: &str,
        direction: Option<SortDirection>,
        cursor: Value,
    ) -> Result<Value> {
        let direction = direction.unwrap_or(SortDirection::Asc);
        let mut params =
            json!({"threadId":thread,"limit":100,"sortDirection":direction,"cursor":cursor});
        match self.switched_chat(thread) {
            Some(chat) => {
                params["threadId"] = json!(chat);
                Ok(self.chat_items_page(&chat, &params).await?)
            }
            None => self.cluster_history_page("thread/items/list", params).await,
        }
    }

    pub(super) async fn native_conversation_operation(
        &self,
        request: Value,
        caller: Caller,
    ) -> Result<Value> {
        let thread = request["threadId"]
            .as_str()
            .context("threadId is required")?;
        let conversation = self.agent_conversation(thread)?;
        let origin = self.resolve_job_caller(&caller).await?;
        ensure!(
            !matches!(origin, Origin::Unknown { .. }),
            "caller is unproven"
        );
        let action = request["action"].as_str().context("action is required")?;
        if matches!(action, "message" | "continue") {
            self.authorize_conversation(&caller, &conversation).await?;
        }
        match action {
            "read"=> {
                let mut result = match conversation.provider {
                    Provider::Claude => self.claude_thread_response(&json!({"threadId":thread})).await?,
                    Provider::Codex => self.job_native_call("thread/read",json!({"threadId":thread,"includeTurns":false})).await?,
                    Provider::Antigravity => self.job_antigravity()?.read_thread(&json!({"threadId":thread,"includeTurns":false})).await?,
                };
                self.apply_parent_tags(&mut result).await?;
                Ok(result)
            }
            "message"=> {
                let delivery_id=request["input"]["deliveryId"].as_str().context("deliveryId is required")?.to_owned();
                let text=request["input"]["text"].as_str().context("text is required")?.to_owned();
                self.job_message(agent_jobs::MessageParams {target:agent_jobs::MessageTarget::Conversation {conversation},caller,delivery_id,text}).await.map_err(Into::into)
            }
            "continue"=>Err(cluster_error(ErrorClass::Unsupported,"native conversation permission evidence is unavailable; continue through its owning native client").into()),
            _=>Err(cluster_error(ErrorClass::Usage,"unsupported native conversation action").into()),
        }
    }

    async fn stop_native_conversation(&self, conversation: &ConversationIdentity) -> Result<Value> {
        let thread = conversation.thread_id.as_str();
        let turn = match conversation.provider {
            Provider::Codex => self
                .latest_codex_turn(thread, Some(std::time::Duration::from_secs(3)))
                .await?
                .filter(|turn| turn["status"] == "inProgress")
                .map(|turn| {
                    turn["id"]
                        .as_str()
                        .map(str::to_owned)
                        .context("active turn has no identity")
                })
                .transpose()?,
            Provider::Claude => self.claude_active_turn_id(thread).await,
            Provider::Antigravity => self.job_antigravity()?.interruptible_turn_id(thread),
        };
        let idle = || json!({"stopped":false,"threadId":thread,"state":"no_running_turn"});
        let Some(turn) = turn else {
            return Ok(idle());
        };
        let result = match conversation.provider {
            Provider::Codex => self
                .interrupt_codex_turn(json!({"threadId":thread,"turnId":turn}))
                .await
                .map(|_| ()),
            Provider::Claude => self.stop_claude_turn(thread, &turn).await,
            Provider::Antigravity => self.job_antigravity()?.interrupt(thread, &turn).await,
        };
        match result {
            Ok(()) => Ok(json!({"stopped":true,"threadId":thread,"turnId":turn})),
            Err(error) if matches!(error.data, RpcData::Kind(ErrorKind::TurnNotRunning { .. })) => {
                Ok(idle())
            }
            Err(error) => Err(error.into()),
        }
    }

    pub(crate) async fn cluster_history_page(&self, method: &str, params: Value) -> Result<Value> {
        let thread = params["threadId"]
            .as_str()
            .context("threadId is required")?
            .to_owned();
        let provider = self.agent_conversation(&thread)?.provider;
        if provider == crate::agents::jobs::model::Provider::Codex {
            return self.job_native_call(method, params).await;
        }
        let request = if method == "thread/items/list" {
            crate::rpc::HistoryPageRequest::Items(decode(params)?)
        } else {
            crate::rpc::HistoryPageRequest::Turns(decode(params)?)
        };
        if provider == crate::agents::jobs::model::Provider::Antigravity {
            let antigravity = self.job_antigravity()?;
            return Ok(match request {
                crate::rpc::HistoryPageRequest::Items(params) => {
                    antigravity.items_page(params).await?
                }
                crate::rpc::HistoryPageRequest::Turns(params) => {
                    antigravity.turns_page(params).await?
                }
            });
        }
        let active = self.claude_active_turn_id(&thread).await;
        let (page, _) = self
            .claude_history
            .read_projection(&thread, active, move |projection, file, _| match &request {
                crate::rpc::HistoryPageRequest::Items(params) => {
                    projection.items_page(file, params)
                }
                crate::rpc::HistoryPageRequest::Turns(params) => {
                    projection.turns_page(file, params)
                }
            })
            .await
            .map_err(crate::gateway::rpc_methods::claude_history_error)?;
        Ok(page)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{FakeControl, TestGateway};

    #[tokio::test]
    async fn plain_conversation_operator_items_page_and_idle_stop() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = TestGateway::with_native_runtime(directory.path());
        let mut native = FakeControl::attach(&gateway, 4).await;
        let thread_id = "11111111-2222-4333-8444-555555555555";
        let params = json!({"threadId":thread_id,"caller":{"kind":"operator"}});
        let installation = Grant::Installation {
            id: "fixture".into(),
            digest: "fixture".into(),
        };
        let refused = gateway
            .cluster_rpc(&installation, "agent/conversation/items", params.clone())
            .await;
        assert!(
            refused
                .unwrap_err()
                .message
                .contains("operator credential required")
        );

        let items = gateway.cluster_rpc(
            &Grant::Operator,
            "agent/conversation/items",
            json!({"threadId":thread_id,"caller":{"kind":"operator"},"input":{"cursor":"next"}}),
        );
        let answer = async {
            let frame: Value =
                serde_json::from_str(&native.requests.recv().await.unwrap()).unwrap();
            assert_eq!(frame["method"], "thread/items/list");
            assert_eq!(frame["params"]["threadId"], thread_id);
            assert_eq!(frame["params"]["cursor"], "next");
            gateway
                .handle_control_text(
                    json!({"id":frame["id"],"result":{"data":[],"nextCursor":null}}).to_string(),
                    crate::gateway::tests::CONTROL,
                )
                .await;
        };
        let (items, ()) = tokio::join!(items, answer);
        let items = items.unwrap();
        assert_eq!(items["conversation"]["threadId"], thread_id);
        assert_eq!(items["page"]["data"], json!([]));

        for action in ["items", "stop"] {
            let removed = gateway
                .cluster_rpc(
                    &Grant::Operator,
                    "agent/conversation/operate",
                    json!({"threadId":thread_id,"caller":{"kind":"operator"},"action":action}),
                )
                .await
                .unwrap_err();
            assert_eq!(removed.message, "unsupported native conversation action");
        }

        let stop = async {
            let expected = json!({"stopped":false,"threadId":thread_id,"state":"no_running_turn"});
            assert_eq!(
                gateway
                    .cluster_rpc(&Grant::Operator, "agent/conversation/stop", params)
                    .await
                    .unwrap(),
                expected
            );
            let roster = gateway.cluster_agents_rpc(
                "conversation/agents/action",
                json!({"threadId":thread_id,"agentId":format!("thread:{thread_id}"),"action":"stop"}),
            ).await.unwrap_err();
            assert!(matches!(
                roster.data,
                RpcData::Kind(ErrorKind::TurnNotRunning { .. })
            ));
        };
        let answer = async {
            for _ in 0..2 {
                let frame: Value =
                    serde_json::from_str(&native.requests.recv().await.unwrap()).unwrap();
                assert_eq!(frame["method"], "thread/turns/list");
                assert_eq!(frame["params"]["threadId"], thread_id);
                gateway
                    .handle_control_text(
                        json!({"id":frame["id"],"result":{"data":[{"id":"old","status":"completed"}]}})
                            .to_string(),
                        crate::gateway::tests::CONTROL,
                    )
                    .await;
            }
        };
        tokio::join!(stop, answer);
    }
    #[tokio::test]
    async fn operator_resolves_reads_and_stops_a_plain_antigravity_turn() {
        use crate::providers::antigravity::{AntigravitySettings, TurnRequest, tests::fake_agent};
        use std::time::Duration;

        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let gateway = TestGateway::new();
        gateway
            .install_antigravity(AntigravitySettings::for_test(
                &fake_agent(&root, "normal"),
                &root,
            ))
            .await
            .unwrap();
        let provider = gateway.job_antigravity().unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            while provider.health()["status"] == "unknown" {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        let opened = provider
            .start_thread(&json!({"cwd":root,"model":"antigravity/gemini-4-neon"}))
            .await
            .unwrap();
        let thread = opened["thread"]["id"].as_str().unwrap();
        let resolved = gateway
            .resolve_cluster_agent(json!({"target":thread,"local":true}), false)
            .await
            .unwrap();
        assert_eq!(resolved["threadId"], thread);
        assert_eq!(resolved["kind"], "native");

        let request = TurnRequest::from_params(
            &json!({"threadId":thread,"input":[{"type":"text","text":"slow"}]}),
        )
        .unwrap();
        let started = provider.start_turn(request, |_, _| {}).await.unwrap();
        let turn = started["turn"]["id"].as_str().unwrap();
        let params = json!({"threadId":thread,"caller":{"kind":"operator"}});
        let stopped = gateway
            .cluster_rpc(&Grant::Operator, "agent/conversation/stop", params.clone())
            .await
            .unwrap();
        assert_eq!(
            stopped,
            json!({"stopped":true,"threadId":thread,"turnId":turn})
        );
        let page = gateway
            .cluster_rpc(&Grant::Operator, "agent/conversation/items", params)
            .await
            .unwrap();
        assert_eq!(page["conversation"]["threadId"], thread);
        let entries = page["page"]["data"].as_array().unwrap();
        assert!(
            entries
                .iter()
                .any(|entry| entry["turnId"] == turn && entry["item"]["type"] == "userMessage")
        );
        assert_eq!(
            provider
                .read_thread(&json!({"threadId":thread,"includeTurns":true}))
                .await
                .unwrap()["thread"]["turns"][0]["status"],
            "interrupted"
        );
        let roster = gateway
            .cluster_agents_rpc(
                "conversation/agents/action",
                json!({"threadId":thread,"agentId":format!("thread:{thread}"),"action":"stop"}),
            )
            .await
            .unwrap_err();
        assert!(matches!(
            roster.data,
            RpcData::Kind(ErrorKind::TurnNotRunning { .. })
        ));
    }
}
