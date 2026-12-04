use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::hash::{DefaultHasher, Hash, Hasher};

use serde_json::{Map, Value, json};

use super::Source;
use crate::time::rfc3339_millis;

const MAX_ACTIVE_TURNS: usize = 128;
const MAX_TURN_ITEMS: usize = 16_384;
const RECENT_TERMINALS: usize = 16_384;

type TurnKey = (String, String);

pub(super) struct TurnRecords {
    host: Option<String>,
    active: HashMap<TurnKey, Turn>,
    terminals: HashSet<u64>,
    terminal_order: VecDeque<u64>,
    generation: u64,
}

impl TurnRecords {
    pub(super) fn new(host: Option<String>) -> Self {
        Self {
            host,
            active: HashMap::new(),
            terminals: HashSet::new(),
            terminal_order: VecDeque::new(),
            generation: 0,
        }
    }

    pub(super) fn note_loss(&mut self) {
        for turn in self.active.values_mut() {
            turn.covered = false;
        }
    }

    pub(super) fn observe(&mut self, source: Source, payload: &Value, at: f64) -> Option<Value> {
        let method = payload["method"].as_str()?;
        if !matches!(
            method,
            "turn/started"
                | "turn/completed"
                | "item/completed"
                | "thread/tokenUsage/updated"
                | "model/rerouted"
        ) {
            return None;
        }
        let params = &payload["params"];
        let wire_turn = &params["turn"];
        let thread_id = params["threadId"].as_str()?;
        let turn_id = params["turnId"]
            .as_str()
            .or_else(|| wire_turn["id"].as_str())?;
        let provider = match source {
            Source::Codex => "codex",
            Source::Claude => "claude",
            Source::Gateway if thread_id.starts_with("antigravity_") => "antigravity",
            Source::Gateway => return None,
        };
        let key = (thread_id.to_owned(), turn_id.to_owned());
        if method == "turn/completed" {
            let outcome = wire_turn["status"].as_str()?;
            if !matches!(outcome, "completed" | "failed" | "interrupted") {
                return None;
            }
            let terminal_key = fingerprint(&key);
            if !self.terminals.insert(terminal_key) {
                return None;
            }
            self.terminal_order.push_back(terminal_key);
            if self.terminal_order.len() > RECENT_TERMINALS
                && let Some(expired) = self.terminal_order.pop_front()
            {
                self.terminals.remove(&expired);
            }
            let active = self.active.remove(&key);
            let mut observed = active.unwrap_or_default();
            if let Some(items) = wire_turn["items"].as_array() {
                for item in items {
                    observed.item(item);
                }
            }
            observed.metadata(wire_turn);
            return Some(observed.finish(
                self.host.as_deref(),
                key,
                provider,
                outcome,
                wire_turn,
                at,
            ));
        }

        if method == "turn/started" && !self.active.contains_key(&key) {
            if self.active.len() == MAX_ACTIVE_TURNS
                && let Some(oldest) = self
                    .active
                    .iter()
                    .min_by_key(|(_, turn)| turn.generation)
                    .map(|(key, _)| key.clone())
            {
                self.active.remove(&oldest);
            }
            self.generation += 1;
            self.active.insert(
                key.clone(),
                Turn {
                    started_at: Some(
                        wire_seconds(wire_turn, "startedAtMs", "startedAt").unwrap_or(at),
                    ),
                    covered: wire_turn["rcResumed"] != true,
                    generation: self.generation,
                    ..Turn::default()
                },
            );
        }
        let observed = self.active.get_mut(&key)?;
        match method {
            "turn/started" => observed.metadata(wire_turn),
            "item/completed" => observed.item(&params["item"]),
            "thread/tokenUsage/updated" => observed.usage(&params["tokenUsage"]),
            "model/rerouted" => remember(&mut observed.model, &params["toModel"]),
            _ => {}
        }
        None
    }
}

#[derive(Default)]
struct Turn {
    generation: u64,
    covered: bool,
    started_at: Option<f64>,
    model: Option<String>,
    effort: Option<String>,
    inference_route: Option<String>,
    serving_provider: Option<String>,
    items: ItemCounts,
    min_context: Option<u64>,
    max_context: Option<u64>,
    context_window: Option<u64>,
    last_usage: Map<String, Value>,
}

impl Turn {
    fn metadata(&mut self, turn: &Value) {
        let diagnostics = &turn["rcTurnDiagnostics"];
        remember(&mut self.model, &diagnostics["model"]);
        remember(&mut self.effort, &diagnostics["effort"]);
        remember(
            &mut self.inference_route,
            diagnostics
                .get("inferenceRoute")
                .filter(|value| !value.is_null())
                .unwrap_or(&turn["rcInferenceRoute"]["id"]),
        );
        remember(&mut self.serving_provider, &diagnostics["servingProvider"]);
    }

    fn item(&mut self, item: &Value) {
        if self.items.ids.len() >= MAX_TURN_ITEMS {
            self.items.overflowed = true;
            return;
        }
        let (Some(id), Some(kind)) = (item["id"].as_str(), item["type"].as_str()) else {
            return;
        };
        let kind = match kind {
            "commandExecution" => "commandExecution",
            "fileChange" => "fileChange",
            "dynamicToolCall" => "dynamicToolCall",
            "mcpToolCall" => "mcpToolCall",
            "collabAgentToolCall" => "collabAgentToolCall",
            "webSearch" => "webSearch",
            "imageView" => "imageView",
            "imageGeneration" => "imageGeneration",
            "userInputRequest" => "userInputRequest",
            "contextCompaction" => "contextCompaction",
            "agentMessage" => "agentMessage",
            "userMessage" => "userMessage",
            "reasoning" => "reasoning",
            "plan" => "plan",
            "subAgentActivity" => "subAgentActivity",
            "agentWork" => "agentWork",
            "guardianAssessment" => "guardianAssessment",
            "sleep" => "sleep",
            "enteredReviewMode" => "enteredReviewMode",
            "exitedReviewMode" => "exitedReviewMode",
            _ => "other",
        };
        if !self.items.ids.insert(fingerprint(&id)) {
            return;
        }
        *self.items.by_type.entry(kind).or_default() += 1;
        if item["rcActivityLimit"] == true {
            return;
        }
        if let Some(input) = tool_input(kind, item) {
            self.items.tools += 1;
            self.items.distinct_tools.insert(input);
        }
    }

    fn usage(&mut self, usage: &Value) {
        if let Some(used) = usage["last"]["totalTokens"].as_u64() {
            self.min_context = Some(self.min_context.map_or(used, |old| used.min(old)));
            self.max_context = Some(self.max_context.map_or(used, |old| used.max(old)));
        }
        if let Some(window) = usage["modelContextWindow"]
            .as_u64()
            .filter(|size| *size > 0)
        {
            self.context_window = Some(window);
        }
        let last = [
            "totalTokens",
            "inputTokens",
            "cachedInputTokens",
            "outputTokens",
            "reasoningOutputTokens",
        ]
        .into_iter()
        .filter_map(|field| {
            usage["last"][field]
                .as_u64()
                .map(|count| (field.to_owned(), json!(count)))
        })
        .collect::<Map<_, _>>();
        if !last.is_empty() {
            self.last_usage = last;
        }
    }

    fn finish(
        self,
        host: Option<&str>,
        key: TurnKey,
        provider: &str,
        outcome: &str,
        wire: &Value,
        at: f64,
    ) -> Value {
        let ended = wire_seconds(wire, "completedAtMs", "completedAt").unwrap_or(at);
        let started = wire_seconds(wire, "startedAtMs", "startedAt").or(self.started_at);
        let diagnostics = &wire["rcTurnDiagnostics"];
        let hidden = diagnostics["hiddenSteps"].as_u64();
        let item_counts_known = self.covered && !self.items.overflowed;
        let compactions = if provider == "antigravity" {
            diagnostics["compactions"].as_u64()
        } else if item_counts_known {
            Some(
                self.items
                    .by_type
                    .get("contextCompaction")
                    .copied()
                    .unwrap_or(0),
            )
        } else {
            None
        };
        let failure = &wire["error"]["codexErrorInfo"];
        let failure_class = diagnostic_label(&diagnostics["failureClass"]).or_else(|| {
            diagnostic_label(failure).or_else(|| {
                let object = failure.as_object()?;
                (object.len() == 1)
                    .then(|| object.keys().next())
                    .flatten()
                    .map(String::as_str)
                    .filter(|label| valid_label(label))
            })
        });
        let mut record = json!({
            "host": host,
            "threadId": key.0,
            "turnId": key.1,
            "provider": provider,
            "outcome": outcome,
            "startedAt": started.map(rfc3339_millis),
            "endedAt": rfc3339_millis(ended),
            "model": self.model,
            "effort": self.effort,
            "inferenceRoute": self.inference_route,
            "servingProvider": self.serving_provider,
            "failureClass": failure_class,
            "items": item_counts_known.then_some(self.items.by_type),
            "toolCalls": item_counts_known.then_some(self.items.tools),
            "distinctToolCalls": item_counts_known.then_some(self.items.distinct_tools.len()),
            "compactions": compactions,
            "minContext": self.covered.then_some(self.min_context).flatten(),
            "maxContext": self.covered.then_some(self.max_context).flatten(),
            "contextWindow": self.context_window,
            "lastTokenUsage": (!self.last_usage.is_empty()).then_some(self.last_usage),
            "activityHidden": hidden.map(|count| count > 0 || diagnostics["activityHidden"] == true),
            "hiddenSteps": hidden,
        });
        if let Some(fields) = record.as_object_mut() {
            fields.retain(|_, value| !value.is_null());
        }
        record
    }
}

#[derive(Default)]
struct ItemCounts {
    ids: HashSet<u64>,
    distinct_tools: HashSet<u64>,
    by_type: BTreeMap<&'static str, u64>,
    tools: u64,
    overflowed: bool,
}

fn remember(target: &mut Option<String>, value: &Value) {
    if let Some(label) = diagnostic_label(value) {
        *target = Some(label.to_owned());
    }
}

fn diagnostic_label(value: &Value) -> Option<&str> {
    value.as_str().filter(|label| valid_label(label))
}

fn valid_label(label: &str) -> bool {
    !label.is_empty()
        && label.len() <= 96
        && label.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'/' | b':')
        })
}

fn wire_seconds(value: &Value, millis: &str, seconds: &str) -> Option<f64> {
    value[millis]
        .as_i64()
        .map(|time| time as f64 / 1000.0)
        .or_else(|| value[seconds].as_i64().map(|time| time as f64))
        .filter(|time| (0.0..253_402_300_800.0).contains(time))
}

fn fingerprint(value: &impl Hash) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

fn tool_input(kind: &str, item: &Value) -> Option<u64> {
    let arguments = &item["arguments"];
    Some(match kind {
        "commandExecution" => fingerprint(&(kind, item["command"].as_str())),
        "fileChange" => {
            let mut paths: Vec<_> = item["changes"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|change| change["path"].as_str())
                .collect();
            paths.sort_unstable();
            paths.dedup();
            fingerprint(&(kind, paths))
        }
        "imageView" => fingerprint(&(kind, item["path"].as_str())),
        "webSearch" => fingerprint(&(
            kind,
            item["query"]
                .as_str()
                .or_else(|| item["action"]["query"].as_str()),
        )),
        "dynamicToolCall" => {
            let path = ["Path", "path", "file_path", "filePath", "TargetFile"]
                .into_iter()
                .find_map(|field| arguments[field].as_str());
            if let Some(path) = path {
                fingerprint(&(kind, path))
            } else {
                fingerprint(&(kind, &item["namespace"], item["tool"].as_str(), arguments))
            }
        }
        "mcpToolCall" => fingerprint(&(kind, &item["server"], &item["tool"], arguments)),
        "collabAgentToolCall" => fingerprint(&(
            kind,
            &item["tool"],
            &item["receiverThreadIds"],
            &item["prompt"],
        )),
        "imageGeneration" => fingerprint(&(kind, &item["revisedPrompt"])),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finished_turn_counts_exact_items_and_targets_without_retaining_their_content() {
        let mut records = TurnRecords::new(Some("sample-host".into()));
        let mut send = |method: &str, members: Value| {
            let mut params = json!({"threadId":"antigravity_fixture","turnId":"sample-turn"});
            params
                .as_object_mut()
                .unwrap()
                .extend(members.as_object().unwrap().clone());
            records.observe(
                Source::Gateway,
                &json!({"method":method,"params":params}),
                1.0,
            )
        };
        send(
            "turn/started",
            json!({"turn":{"rcTurnDiagnostics":{"model":"gemini-example"},"startedAtMs":1000}}),
        );
        for (index, (path, line)) in [("private-a", 1), ("private-a", 8), ("private-b", 1)]
            .into_iter()
            .enumerate()
        {
            send(
                "item/completed",
                json!({"item":{
                    "id": index.to_string(), "type":"dynamicToolCall", "tool":"read_file",
                    "arguments":{"Path":path,"StartLine":line}, "contentItems":[{"text":"private output"}],
                }}),
            );
        }
        for (index, tag) in ["a", "a", "b"].into_iter().enumerate() {
            send(
                "item/completed",
                json!({"item":{
                    "id": format!("search-{index}"), "type":"dynamicToolCall", "tool":"lookup",
                    "arguments":{"tag":tag},
                }}),
            );
        }
        for used in [800, 230, 300] {
            send(
                "thread/tokenUsage/updated",
                json!({"tokenUsage":{
                    "last":{"totalTokens":used}, "modelContextWindow":1000,
                }}),
            );
        }
        send(
            "item/completed",
            json!({"item":{"id":"marker","type":"dynamicToolCall","rcActivityLimit":true}}),
        );
        let terminal = json!({"turn":{
            "status":"failed","completedAtMs":2000,"model":"reserved-model","reasoningEffort":"reserved-effort",
            "error":{"message":"private reason","codexErrorInfo":null},
            "rcTurnDiagnostics":{"effort":"high","inferenceRoute":"auto","servingProvider":"sample-provider",
                "failureClass":"http429","compactions":1,"hiddenSteps":2},
        }});
        let record = send("turn/completed", terminal.clone()).unwrap();
        assert_eq!(record["model"], "gemini-example");
        assert_eq!(record["effort"], "high");
        assert_eq!(record["toolCalls"], 6);
        assert_eq!(record["distinctToolCalls"], 4);
        assert_eq!(record["items"], json!({"dynamicToolCall":7}));
        assert_eq!(record["compactions"], 1);
        assert_eq!(record["activityHidden"], true);
        assert_eq!(record["hiddenSteps"], 2);
        assert_eq!(record["minContext"], 230);
        assert_eq!(record["maxContext"], 800);
        assert_eq!(record["lastTokenUsage"], json!({"totalTokens":300}));
        assert_eq!(record["failureClass"], "http429");
        assert_eq!(record["inferenceRoute"], "auto");
        assert_eq!(record["servingProvider"], "sample-provider");
        assert!(!record.to_string().contains("private"));
        assert!(send("turn/completed", terminal).is_none());
    }

    #[test]
    fn absent_start_and_old_gemini_diagnostics_remain_unknown() {
        let mut records = TurnRecords::new(None);
        let record = records.observe(Source::Gateway, &json!({
            "method":"turn/completed","params":{"threadId":"antigravity_fixture","turn":{"id":"sample","status":"interrupted"}},
        }), 2.0).unwrap();
        assert_eq!(record["outcome"], "interrupted");
        for field in [
            "startedAt",
            "compactions",
            "toolCalls",
            "activityHidden",
            "contextWindow",
        ] {
            assert!(record.get(field).is_none(), "{field} is unknown");
        }
    }
}
