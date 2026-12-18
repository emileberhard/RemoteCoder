use roxmltree::{Document, Node, ParsingOptions};
use serde::Serialize;
use serde_json::Value;

const MAX_BYTES: usize = 128 * 1024;
const MAX_NODES: u32 = 2048;
const MAX_DEPTH: usize = 32;
const MAX_FIELDS: usize = 24;
const MAX_RUNS: usize = 32;

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub(super) enum Input {
    Agent {
        agent: Value,
    },
    Automation {
        runs: Vec<Run>,
    },
    Xml {
        root: String,
        preview: String,
        fields: Vec<Field>,
    },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Run {
    name: String,
    run_id: String,
    summary: String,
    task: String,
    event: String,
}

#[derive(Serialize)]
pub(super) struct Field {
    label: String,
    text: String,
}

fn parse(text: &str) -> Option<Document<'_>> {
    let doc = Document::parse_with_options(
        text,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: MAX_NODES,
            entity_resolver: None,
        },
    )
    .ok()?;
    doc.descendants()
        .all(|node| node.ancestors().nth(MAX_DEPTH).is_none())
        .then_some(doc)
}

fn line(text: &str) -> String {
    text.trim()
        .lines()
        .next()
        .unwrap_or_default()
        .chars()
        .take(200)
        .collect()
}

fn run(node: Node<'_, '_>) -> Option<Run> {
    if !node.has_tag_name("automation") || node.tag_name().namespace().is_some() {
        return None;
    }
    let field = |key: &str| {
        let mut matches = node
            .children()
            .filter(|n| n.has_tag_name(key) && n.tag_name().namespace().is_none());
        let child = matches.next()?;
        if matches.next().is_some() || child.children().any(|n| n.is_element()) {
            return None;
        }
        child.text().map(str::trim).filter(|s| !s.is_empty())
    };
    let task = field("task")?;
    let event = field("event")?;
    let summary = field("summary")
        .map(line)
        .or_else(|| {
            let value: Value = serde_json::from_str(event).ok()?;
            let kind = value["type"].as_str()?.trim();
            if kind.is_empty() {
                return None;
            }
            Some(match value["time"].as_str() {
                Some(time) => line(&format!("{kind} · {time}")),
                None => line(kind),
            })
        })
        .unwrap_or_else(|| line(task));
    Some(Run {
        name: field("name")?.to_owned(),
        run_id: field("run_id")?.to_owned(),
        summary,
        task: task.to_owned(),
        event: event.to_owned(),
    })
}

pub(super) fn project(text: &str, count: usize) -> Option<Input> {
    if text.len() > MAX_BYTES || count > MAX_RUNS {
        return None;
    }
    let text = text.trim();
    if !text.starts_with('<') || !text.ends_with('>') {
        return None;
    }
    if count > 1 {
        let wrapped = format!("<batch>{text}</batch>");
        let doc = parse(&wrapped)?;
        let runs = doc
            .root_element()
            .children()
            .filter(|n| !n.is_text() || !n.text().unwrap_or_default().trim().is_empty())
            .map(run)
            .collect::<Option<Vec<_>>>()?;
        return (runs.len() == count).then_some(Input::Automation { runs });
    }
    let doc = parse(text)?;
    let root = doc.root_element();
    let name = root.tag_name().name();
    if name.starts_with("remotecoder_")
        || matches!(
            name,
            "realtime_delegation" | "send_user_message_question_reply"
        )
    {
        return None;
    }
    if let Some(run) = run(root) {
        return Some(Input::Automation { runs: vec![run] });
    }
    let mut fields = Vec::new();
    let mut preview = None;
    for child in root.children() {
        let (label, value) = if child.is_text() {
            ("Text", child.text()?)
        } else if child.is_element() {
            let value = if child.children().any(|n| n.is_element()) {
                &text[child.range()]
            } else {
                child.text().unwrap_or_default()
            };
            (child.tag_name().name(), value)
        } else {
            continue;
        };
        let value = value.trim();
        if value.is_empty() {
            continue;
        }
        if fields.len() == MAX_FIELDS {
            return None;
        }
        let field = Field {
            label: label.to_owned(),
            text: value.to_owned(),
        };
        if name == "agent_message" && matches!(label, "body" | "result") {
            preview = Some(line(value));
            fields.insert(0, field);
        } else {
            if preview.is_none() && !value.starts_with('<') {
                preview = Some(line(value));
            }
            fields.push(field);
        }
    }
    for attr in root.attributes() {
        if fields.len() == MAX_FIELDS {
            return None;
        }
        fields.push(Field {
            label: format!("@{}", attr.name()),
            text: attr.value().to_owned(),
        });
    }
    let preview = preview
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| line(fields.first().map_or("", |field| field.text.as_str())));
    if fields.is_empty() {
        return None;
    }
    Some(Input::Xml {
        root: name.to_owned(),
        preview,
        fields,
    })
}
