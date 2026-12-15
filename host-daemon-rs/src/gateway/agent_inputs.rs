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

fn input(item: &Value) -> Option<(Vec<String>, String)> {
    let [part] = item["content"].as_array()?.as_slice() else {
        return None;
    };
    if part["type"] != "text" {
        return None;
    }
    let mut ids = Vec::new();
    if let Some(merged) = item.get("mergedClientIds") {
        for id in merged.as_array()? {
            ids.push(id.as_str()?.to_owned())
        }
    }
    ids.push(item["clientId"].as_str()?.to_owned());
    Some((ids, part["text"].as_str()?.to_owned()))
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

    pub(super) async fn project_inputs(&self, thread: &str, page: &mut Value) -> bool {
        let mut queries = Vec::new();
        let mut stripped = self.shell_edits.store.project(thread, page).await;
        visit(page, &mut |item| {
            if let Some(object) = item.as_object_mut() {
                stripped |= object.remove("rcAgentInput").is_some();
            }
            if let Some(query) = input(item) {
                queries.push(query)
            }
        });
        if queries.is_empty() {
            return stripped;
        }
        let Ok(target) = self.agent_conversation(thread) else {
            return stripped;
        };
        let Ok(store) = self.jobs.store().await else {
            return stripped;
        };
        let Ok(local) = self.host_identity().await else {
            return stripped;
        };
        let Ok(values) = store.agent_inputs(target, local.host_id, queries).await else {
            return stripped;
        };
        if values.iter().all(Option::is_none) {
            return stripped;
        }
        let mut iter = values.into_iter();
        visit(page, &mut |item| {
            if input(item).is_some()
                && let Some(Some(value)) = iter.next()
            {
                item["rcAgentInput"] = value
            }
        });
        if crate::wire::json::encoded_len_at_most(page, HISTORY_PAGE_RESPONSE_BUDGET - 4096)
            .is_ok_and(|len| len.is_some())
        {
            return true;
        }
        visit(page, &mut |item| {
            if let Some(obj) = item.as_object_mut() {
                obj.remove("rcAgentInput");
            }
        });
        stripped
    }
}

#[cfg(test)]
mod tests {
    use crate::agents::jobs::store::inputs::{Form, Source};
    use crate::providers::claude::conversation_index::delivery_uuid;
    use crate::test_support::TestGateway;
    use serde_json::json;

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
            page["data"][0]["item"]["rcAgentInput"]["body"],
            "Check the build\nRun the tests"
        );
        let mut live = json!({"method":"item/completed","params":{"threadId":thread,"item":item}});
        assert!(gateway.project_notification(&mut live).await);
        assert_eq!(live["params"]["item"], page["data"][0]["item"]);
        live["params"]["item"]["mergedClientIds"] = json!(["human"]);
        assert!(gateway.project_notification(&mut live).await);
        assert!(live["params"]["item"].get("rcAgentInput").is_none());
    }
}
