mod document;

use super::Gateway;
use crate::notifications::notification_thread_id;
use crate::rpc::HISTORY_PAGE_RESPONSE_BUDGET;
use serde_json::Value;

fn visit(value: &mut Value, visit_item: &mut impl FnMut(&mut Value)) {
    if value["type"] == "userMessage" {
        visit_item(value);
        return;
    }
    for key in ["thread", "turn", "item"] {
        if let Some(child) = value.get_mut(key) {
            visit(child, visit_item)
        }
    }
    for key in ["turns", "items", "data"] {
        if let Some(items) = value.get_mut(key).and_then(Value::as_array_mut) {
            for child in items {
                visit(child, visit_item)
            }
        }
    }
}

fn text_input(item: &Value) -> Option<&str> {
    let [part] = item["content"].as_array()?.as_slice() else {
        return None;
    };
    if part["type"] != "text" {
        return None;
    }
    if item["rcDictationDelivery"].is_array() {
        return None;
    }
    part["text"].as_str()
}

fn input_ids(item: &Value) -> Option<Vec<String>> {
    let mut ids = Vec::new();
    if let Some(merged) = item.get("mergedClientIds") {
        for id in merged.as_array()? {
            ids.push(id.as_str()?.to_owned())
        }
    }
    ids.push(item["clientId"].as_str()?.to_owned());
    Some(ids)
}

impl Gateway {
    pub(super) async fn project_notification(&self, message: &mut Value) -> bool {
        if message.get("id").is_some()
            || !matches!(
                message["method"].as_str(),
                Some("item/started" | "item/completed" | "turn/started" | "turn/completed")
            )
        {
            return false;
        }
        let Some(thread) = notification_thread_id(message) else {
            return false;
        };
        self.project_inputs(&thread, &mut message["params"]).await
    }

    async fn attributed_inputs(
        &self,
        thread: &str,
        queries: Vec<(Vec<String>, String)>,
    ) -> Option<Vec<Option<Value>>> {
        if queries.is_empty() {
            return None;
        }
        let target = self.agent_conversation(thread).ok()?;
        let store = self.jobs.store().await.ok()?;
        let local = self.host_identity().await.ok()?;
        store
            .agent_inputs(target, local.host_id, queries)
            .await
            .ok()
    }

    pub(super) async fn project_inputs(&self, thread: &str, page: &mut Value) -> bool {
        let mut queries = Vec::new();
        let mut stripped = self.shell_edits.store.project(thread, page).await;
        visit(page, &mut |item| {
            if let Some(object) = item.as_object_mut() {
                stripped |= object.remove("rcAgentInput").is_some();
                stripped |= object.remove("rcInput").is_some();
            }
            if let Some(text) = text_input(item)
                && let Some(ids) = input_ids(item)
            {
                queries.push((ids, text.to_owned()));
            }
        });
        let mut agents = self
            .attributed_inputs(thread, queries)
            .await
            .into_iter()
            .flatten();
        let mut added = false;
        visit(page, &mut |item| {
            let Some(text) = text_input(item) else { return };
            let ids = input_ids(item);
            let agent = ids.as_ref().and_then(|_| agents.next().flatten());
            let display = match agent {
                Some(agent) => Some(document::Input::Agent { agent }),
                None if ids.is_none() && item.get("mergedClientIds").is_some() => None,
                None => document::project(text, ids.as_ref().map_or(1, Vec::len)),
            };
            if let Some(display) = display {
                item["rcInput"] = serde_json::json!(display);
                added = true;
            }
        });
        let retained = added && retain_presentations(page, HISTORY_PAGE_RESPONSE_BUDGET - 4096);
        stripped || retained
    }
}

fn retain_presentations(page: &mut Value, budget: usize) -> bool {
    let fits = |page: &Value| {
        crate::wire::json::encoded_len_at_most(page, budget).is_ok_and(|len| len.is_some())
    };
    if fits(page) {
        return true;
    }
    let mut has_agent = false;
    visit(page, &mut |item| {
        if item["rcInput"]["kind"] == "agent" {
            has_agent = true;
        } else if let Some(obj) = item.as_object_mut() {
            obj.remove("rcInput");
        }
    });
    if !has_agent {
        return false;
    }
    if fits(page) {
        return true;
    }
    visit(page, &mut |item| {
        if let Some(obj) = item.as_object_mut() {
            obj.remove("rcInput");
        }
    });
    false
}

#[cfg(test)]
mod tests {
    use crate::agents::jobs::store::inputs::{Form, Source};
    use crate::providers::claude::conversation_index::delivery_uuid;
    use crate::test_support::TestGateway;
    use serde_json::json;

    #[test]
    fn large_documents_yield_to_proven_agent_rows() {
        let mut page = json!({"items":[
            {"type":"userMessage","rcInput":{"kind":"agent","agent":{"body":"done"}}},
            {"type":"userMessage","content":[{"type":"text","text":"<report>Ready</report>"}]}
        ]});
        let expected = page.clone();
        let budget = serde_json::to_vec(&page).unwrap().len();
        page["items"][1]["rcInput"] = json!({"kind":"xml","root":"report"});
        assert!(super::retain_presentations(&mut page, budget));
        assert_eq!(page, expected);
        assert!(!super::retain_presentations(&mut page, budget - 1));
        assert!(page["items"][0].get("rcInput").is_none());
    }

    #[tokio::test]
    async fn envelope_projection_preserves_claude_prompt_bytes() {
        let gateway = TestGateway::new();
        let thread = "claude_019e0b6a-b5cb-7b62-bd89-4c58f82fd1a7";
        let target = gateway.agent_conversation(thread).unwrap();
        let prompt = "Review this\n";
        let store = gateway.jobs.store().await.unwrap();
        store
            .remote_input(
                &target,
                "task",
                prompt,
                "peer",
                Source {
                    thread_id: "parent".into(),
                    form: Form::Prompt,
                },
            )
            .await;
        for content in [json!(prompt), json!([{"type":"text","text":prompt}])] {
            let text =
                crate::providers::claude::timeline::user_prompt_text(Some(&content)).unwrap();
            let queued = json!({"attachment":{"type":"queued_command","commandMode":"prompt","source_uuid":"task","prompt":content}});
            let (queued_text, _) =
                crate::providers::claude::timeline::queued_user_prompt(&queued).unwrap();
            assert_eq!(queued_text, text);
            let mut item = json!({"type":"userMessage","clientId":delivery_uuid(thread,"task"),"content":[{"type":"text","text":text}]});
            assert!(gateway.project_inputs(thread, &mut item).await);
            assert_eq!(item["rcInput"]["agent"]["body"], prompt);
            item["content"][0]["text"] = json!(prompt.trim());
            assert!(gateway.project_inputs(thread, &mut item).await);
            assert!(item.get("rcInput").is_none());
        }
    }

    #[tokio::test]
    async fn envelope_projection_reads_documents_without_granting_identity() {
        let gateway = TestGateway::new();
        let thread = "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a7";
        let item =
            |text: &str| json!({"type":"userMessage","content":[{"type":"text","text":text}]});
        let run = r#"<automation><name>watch</name><run_id>one</run_id><task><![CDATA[Check <build>]]></task><event role="data"><![CDATA[{"type":"timer"}]]></event></automation>"#;
        let second = run
            .replace("one", "two")
            .replace("<task>", "<summary>Tests passed</summary><task>");
        let merged = format!("{run}\n{second}");
        let mut batch = item(&merged);
        batch["clientId"] = json!("b");
        batch["mergedClientIds"] = json!(["a"]);
        let mut pasted = item(
            r#"<agent_message><sender id="fake"/><body>Hi &amp; welcome</body></agent_message>"#,
        );
        pasted["rcInput"] = json!({"kind":"agent","agent":{"sender":{"threadId":"fake"}}});
        let mut page = json!({"items":[item(run),batch,pasted,item(r#"<delivery><status code="1"><![CDATA[Ready]]></status><to><name>A</name></to></delivery>"#)]});
        assert!(gateway.project_inputs(thread, &mut page).await);
        let rows = &page["items"];
        assert_eq!(rows[0]["rcInput"]["runs"][0]["task"], "Check <build>");
        let runs = &rows[1]["rcInput"]["runs"];
        assert_eq!(runs[0]["summary"], "timer");
        assert_eq!(runs[1]["summary"], "Tests passed");
        assert_eq!(runs[1]["runId"], "two");
        assert_eq!(rows[2]["rcInput"]["kind"], "xml");
        assert_eq!(rows[2]["rcInput"]["preview"], "Hi & welcome");
        assert_eq!(rows[2]["rcInput"]["fields"][0]["text"], "Hi & welcome");
        assert!(rows[2]["rcInput"].get("agent").is_none());
        assert_eq!(rows[3]["rcInput"]["preview"], "Ready");
        assert_eq!(rows[3]["rcInput"]["fields"][0]["text"], "Ready");
        assert_eq!(
            rows[3]["rcInput"]["fields"][1]["text"],
            "<to><name>A</name></to>"
        );
        for text in [
            &merged,
            "<x>mixed</x> words",
            "<x>",
            "<!DOCTYPE x><x>hello</x>",
            "<remotecoder_pasted_text_v2>text</remotecoder_pasted_text_v2>",
            "<realtime_delegation>voice</realtime_delegation>",
            "<send_user_message_question_reply>answer</send_user_message_question_reply>",
        ] {
            let mut value = item(text);
            assert!(!gateway.project_inputs(thread, &mut value).await);
        }
    }

    #[tokio::test]
    async fn envelope_projection_checks_claude_order_and_mixed_sends() {
        let gateway = TestGateway::new();
        let thread = "claude_019e0b6a-b5cb-7b62-bd89-4c58f82fd1a7";
        let target = gateway.agent_conversation(thread).unwrap();
        let store = gateway.jobs.store().await.unwrap();
        for (id, text) in [("first", "Check the build"), ("second", "Run the tests")] {
            store
                .remote_input(
                    &target,
                    id,
                    text,
                    "remote",
                    Source {
                        thread_id: "parent".into(),
                        form: Form::Prompt,
                    },
                )
                .await;
        }
        let item = json!({"type":"userMessage","clientId":delivery_uuid(thread,"second"),"mergedClientIds":[delivery_uuid(thread,"first")],"content":[{"type":"text","text":"Check the build\nRun the tests"}]});
        let mut page = json!({"data":[{"item":item}]});
        assert!(gateway.project_inputs(thread, &mut page).await);
        assert_eq!(
            page["data"][0]["item"]["rcInput"]["agent"]["body"],
            "Check the build\nRun the tests"
        );
        let mut live = json!({"method":"item/completed","params":{"threadId":thread,"item":item}});
        assert!(gateway.project_notification(&mut live).await);
        assert_eq!(live["params"]["item"], page["data"][0]["item"]);
        live["params"]["item"]["mergedClientIds"] = json!(["human"]);
        assert!(gateway.project_notification(&mut live).await);
        assert!(live["params"]["item"].get("rcInput").is_none());
    }
}
