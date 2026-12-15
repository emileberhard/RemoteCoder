use super::Gateway;
use crate::notifications::notification_thread_id;
use crate::providers::codex::daemon::MAX_WEBSOCKET_BYTES;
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
    let mut ids = vec![item["clientId"].as_str()?.to_owned()];
    if let Some(merged) = item.get("mergedClientIds") {
        for id in merged.as_array()? {
            ids.push(id.as_str()?.to_owned())
        }
    }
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
        let mut stripped = false;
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
        if serde_json::to_vec(page).is_ok_and(|bytes| bytes.len() <= MAX_WEBSOCKET_BYTES - 4096) {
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
