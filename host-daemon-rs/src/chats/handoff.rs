use std::collections::{BTreeSet, HashSet};
use std::fmt::Write as _;

use serde_json::{Map, Value, json};

use super::{Coverage, Harness};

pub(crate) const CARRIED_BYTES: usize = 450_000;
pub(crate) const SESSION_CONTEXT_BYTES: usize = 300_000;
pub(crate) const ITEMS_OPENING: &str =
    "[RemoteCoder: conversation carried over from another model starts here.]";
pub(crate) const ITEMS_CLOSING: &str =
    "[RemoteCoder: conversation carried over from another model ends here.]";
const LONGEST_MESSAGE_BYTES: usize = 100_000;
const FULL_TOOL_BYTES: usize = 100_000;
const LONGEST_FULL_SIDE_BYTES: usize = 32_000;
const CLIPPED_SIDE_BYTES: usize = 1_200;
const CLIP_MARK_BYTES: usize = 200;
const LABEL_BYTES: usize = 80;
const OPENING_BYTES: usize = 200;
const VISUAL_TEXT: &str = "<visual_text>";
const QUIET_MS: i64 = 60 * 60 * 1000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Author {
    pub model: Option<String>,
    pub harness: Harness,
}

impl std::fmt::Display for Author {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let harness = match self.harness {
            Harness::Codex => "Codex",
            Harness::Claude => "Claude Code",
            Harness::Antigravity => "Antigravity",
        };
        match &self.model {
            Some(model) => write!(formatter, "{model} (in {harness})"),
            None => write!(formatter, "another model (in {harness})"),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Sender {
    Person,
    Agent,
    Automation,
}

impl Sender {
    fn label(self) -> &'static str {
        match self {
            Self::Person => "User",
            Self::Agent => "Message from another agent, not typed by the user",
            Self::Automation => "Message from an automation, not typed by the user",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Tool {
    pub name: String,
    pub field: Option<&'static str>,
    pub input: String,
    pub output: String,
    pub cwd: Option<String>,
}

impl Tool {
    fn clip(&mut self, side: usize, id: &str) {
        clip(&mut self.input, side, id);
        clip(&mut self.output, side, id);
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Part {
    User { text: String, sender: Sender },
    Assistant { text: String, phase: Option<String> },
    Tool(Tool),
    Summary(String),
    Compacted,
    Stopped,
    Own { opening: String },
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Entry {
    pub at: Option<i64>,
    pub author: Author,
    pub id: String,
    pub part: Part,
}

pub(crate) struct Meter {
    limit: usize,
    messages: usize,
    tools: usize,
    clipping: bool,
}

impl Meter {
    pub(crate) fn new(budget: usize) -> Self {
        Self {
            limit: budget - budget / 9,
            messages: 0,
            tools: 0,
            clipping: false,
        }
    }

    pub(crate) fn admit(&mut self, entry: &mut Entry) -> bool {
        let id = &entry.id;
        match &mut entry.part {
            Part::User { text, .. } | Part::Assistant { text, .. } | Part::Summary(text) => {
                clip(text, LONGEST_MESSAGE_BYTES.min(self.limit / 2), id);
                self.messages += text.len() + LABEL_BYTES;
                return self.messages <= self.limit;
            }
            Part::Tool(tool) => {
                let size = |tool: &Tool| {
                    tool.input.len().min(LONGEST_FULL_SIDE_BYTES)
                        + tool.output.len().min(LONGEST_FULL_SIDE_BYTES)
                };
                self.clipping |= self.tools + size(tool) > FULL_TOOL_BYTES;
                if self.clipping {
                    tool.clip(CLIPPED_SIDE_BYTES, id);
                }
                self.tools += size(tool) + LABEL_BYTES;
            }
            Part::Compacted | Part::Stopped | Part::Own { .. } => {}
        }
        true
    }
}

fn clip(text: &mut String, limit: usize, id: &str) {
    if text.len() <= limit + CLIP_MARK_BYTES {
        return;
    }
    let head = text.floor_char_boundary(limit / 4);
    let tail = text.ceil_char_boundary(text.len() - (limit - limit / 4));
    *text = format!(
        "{}\n[… {} bytes left out here, item {id} …]\n{}",
        &text[..head],
        tail - head,
        &text[tail..]
    );
}

#[derive(Debug, Default)]
pub(crate) struct Carried {
    entries: Vec<Entry>,
    left_out_messages: bool,
    left_out_tools: bool,
}

pub(crate) fn select(
    newest_first: Vec<Entry>,
    budget: usize,
    visual_text: &dyn Fn(&str) -> Option<String>,
) -> Carried {
    let mut meter = Meter::new(budget);
    let mut carried = Carried::default();
    let mut compacted = false;
    let mut titles = HashSet::new();
    for mut entry in newest_first {
        match &mut entry.part {
            Part::Compacted => {
                compacted = true;
                continue;
            }
            Part::Summary(_) => compacted = true,
            Part::Tool(_) if compacted && meter.clipping => {
                carried.left_out_tools = true;
                continue;
            }
            Part::Assistant { text, .. } if text.contains("](rc-visual:") => {
                *text = with_visuals(text, &mut titles, visual_text);
            }
            _ => {}
        }
        if !meter.admit(&mut entry) {
            carried.left_out_messages = true;
            break;
        }
        if let Part::Tool(tool) = &mut entry.part {
            tool.clip(LONGEST_FULL_SIDE_BYTES, &entry.id);
        }
        carried.entries.push(entry);
    }
    let mut excess = (meter.messages + meter.tools).saturating_sub(budget);
    while excess > 0
        && let Some(oldest) = carried
            .entries
            .iter()
            .rposition(|entry| matches!(entry.part, Part::Tool(_)))
    {
        if let Part::Tool(tool) = carried.entries.remove(oldest).part {
            excess = excess.saturating_sub(tool.input.len() + tool.output.len() + LABEL_BYTES);
            carried.left_out_tools = true;
        }
    }
    carried.entries.reverse();
    carried
}

fn with_visuals(
    text: &str,
    titles: &mut HashSet<String>,
    visual_text: &dyn Fn(&str) -> Option<String>,
) -> String {
    let mut lines = Vec::new();
    for line in text.lines().rev() {
        let Some((title, digest)) = crate::storage::visuals::embed_parts(line) else {
            lines.push(line.to_owned());
            continue;
        };
        lines.push(if !titles.insert(title.to_owned()) {
            format!("{line} [an earlier version of this visual]")
        } else if let Some(shown) = visual_text(digest) {
            format!("{line}\n{VISUAL_TEXT}\n{shown}\n</visual_text>")
        } else {
            format!("{line} [its text is not available]")
        });
    }
    lines.reverse();
    lines.join("\n")
}

pub(crate) struct Takeover<'a> {
    pub chat: &'a str,
    pub model: Author,
    pub returning: bool,
    pub earlier: Vec<Author>,
    pub now: i64,
    pub cwd: &'a str,
    pub unreadable: bool,
    pub running: Vec<(String, String)>,
}

impl Takeover<'_> {
    pub(crate) fn without_history(&self) -> String {
        format!(
            "The user has just switched this chat to you, {}. Its earlier history could not be read just now. Read it with `agent items {}` before you continue.",
            self.model, self.chat
        )
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Place {
    Above,
    Below,
    SessionContext,
}

impl Carried {
    pub(crate) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub(crate) fn coverage(&self, unreadable: bool) -> Coverage {
        if self.entries.is_empty() {
            Coverage::Unavailable
        } else if unreadable || self.left_out_messages {
            Coverage::Partial
        } else {
            Coverage::Complete
        }
    }

    fn foreign(&self) -> impl DoubleEndedIterator<Item = &Entry> {
        self.entries
            .iter()
            .filter(|entry| !matches!(entry.part, Part::Own { .. }))
    }

    pub(crate) fn last_cwd(&self) -> Option<&str> {
        self.foreign().rev().find_map(|entry| match &entry.part {
            Part::Tool(tool) => tool.cwd.as_deref(),
            _ => None,
        })
    }

    pub(crate) fn note(
        &self,
        takeover: &Takeover<'_>,
        place: Place,
        branch: Option<&str>,
    ) -> String {
        let mut authors: Vec<&Author> = Vec::new();
        for entry in self.foreign() {
            if matches!(entry.part, Part::Assistant { .. } | Part::Tool(_))
                && !authors.contains(&&entry.author)
            {
                authors.push(&entry.author);
            }
        }
        let previous = self.foreign().next_back().map(|entry| &entry.author);
        let mut note = match previous {
            Some(previous) => format!(
                "The user has just switched this chat from {previous} to you, {}. ",
                takeover.model
            ),
            None => format!(
                "The user has just switched this chat to you, {}. ",
                takeover.model
            ),
        };
        note.push_str("You are taking over the same conversation, with the same user. ");
        note.push_str(match (place, takeover.returning) {
            (Place::Above, false) => "Everything above this message is that conversation",
            (Place::Above, true) => {
                "This session already holds the earlier part of it. What happened after that is above, between the two RemoteCoder markers"
            }
            (Place::Below, false) => "That conversation is quoted below",
            (Place::Below, true) => {
                "This session already holds the earlier part of it. What happened after that is quoted below"
            }
            (Place::SessionContext, false) => {
                "That conversation is quoted in your session context, under \"The conversation before you\""
            }
            (Place::SessionContext, true) => {
                "The whole conversation is quoted in your session context, under \"The conversation before you\", including what happened after this session's last turn, so it continues past your native history. Turns this session already holds are marked there"
            }
        });
        note.push_str(", in its original order: the user's messages");
        if !authors.is_empty() {
            let _ = write!(
                note,
                ", and the replies and tool calls by {}",
                names(authors)
            );
        }
        note.push_str(". You did not write those yourself, but the work and its commitments are now yours to continue.");
        if !takeover.earlier.is_empty() {
            let _ = write!(
                note,
                " Earlier replies in this session include some by {}.",
                names(&takeover.earlier)
            );
        }
        note.push_str(
            " The user knows they switched, so you can acknowledge it.\n\nWhat you have: ",
        );
        self.describe_contents(&mut note, takeover, place);
        self.describe_situation(&mut note, takeover, branch);
        let _ = write!(
            note,
            "\n\nAnything left out or shortened can be read with `agent items {chat} --item ITEM_ID`, or found with `agent items {chat} --search TEXT`.",
            chat = takeover.chat
        );
        note
    }

    fn describe_contents(&self, note: &mut String, takeover: &Takeover<'_>, place: Place) {
        let since = |entry: Option<&Entry>| {
            entry
                .and_then(|entry| entry.at)
                .map_or_else(String::new, |at| {
                    format!(" since {}", crate::time::local_minutes(at))
                })
        };
        if self.left_out_messages {
            let _ = write!(
                note,
                "every message{}. Older messages are left out",
                since(self.foreign().next())
            );
        } else if takeover.returning && place != Place::SessionContext {
            note.push_str("every message since this session's last turn");
        } else {
            note.push_str("every message in the chat");
        }
        let is_tool = |entry: &&Entry| matches!(entry.part, Part::Tool(_));
        let mut tools = self.foreign().filter(is_tool);
        let oldest = tools.next();
        if oldest.is_some() {
            if self.left_out_tools || self.left_out_messages {
                let _ = write!(
                    note,
                    ", and the tool calls{}. Earlier tool calls are left out",
                    since(oldest)
                );
            } else {
                note.push_str(", and every tool call");
            }
            note.push_str(". Long results are shortened in the middle, older ones more");
        } else if self.left_out_tools {
            note.push_str(". Tool calls are left out");
        }
        note.push_str(". The previous model's private reasoning is not included.");
        if takeover.unreadable {
            note.push_str(" Some of the history could not be read just now, so there may be gaps.");
        }
        let names: BTreeSet<&str> = self
            .foreign()
            .filter_map(|entry| match &entry.part {
                Part::Tool(tool) => Some(tool.name.as_str()),
                _ => None,
            })
            .collect();
        if !names.is_empty() {
            let names: Vec<&str> = names.into_iter().take(8).collect();
            let _ = write!(
                note,
                "\n\nThose tool calls already ran, and used another harness's tools ({}). Use your own tools for new work.",
                names.join(", ")
            );
        }
        if self.foreign().any(|entry| {
            matches!(&entry.part, Part::Assistant { text, .. } if text.contains(VISUAL_TEXT))
        }) {
            note.push_str(
                " Visuals shown to the user appear as the text they contained, in <visual_text>.",
            );
        }
    }

    fn describe_situation(&self, note: &mut String, takeover: &Takeover<'_>, branch: Option<&str>) {
        if let Some(entry) = self.foreign().next_back()
            && entry.part == Part::Stopped
        {
            note.push_str("\n\nThe previous model's last turn was stopped before it finished.");
        }
        if let Some(at) = self.foreign().rev().find_map(|entry| entry.at)
            && takeover.now - at >= QUIET_MS
        {
            let hours = (takeover.now - at) / QUIET_MS;
            let gap = match hours {
                0..=1 => "an hour".to_owned(),
                2..=35 => format!("{hours} hours"),
                _ => format!("{} days", (hours + 12) / 24),
            };
            let _ = write!(
                note,
                "\n\nThe last activity before the switch was at {}, about {gap} ago. Things may have changed since, so check anything current before you rely on it.",
                crate::time::local_minutes(at)
            );
        }
        if let Some(cwd) = self.last_cwd() {
            let branch = branch.map_or_else(String::new, |branch| format!(" (branch {branch})"));
            let _ = if cwd == takeover.cwd {
                write!(note, "\n\nIts last command ran in {cwd}{branch}.")
            } else {
                write!(
                    note,
                    "\n\nIts last command ran in {cwd}{branch}. The chat's working directory is {}.",
                    takeover.cwd
                )
            };
        }
        if !takeover.running.is_empty() {
            let agents: Vec<String> = takeover
                .running
                .iter()
                .map(|(id, title)| format!("{title} ({id})"))
                .collect();
            let _ = write!(
                note,
                "\n\nAgents started in this chat are still running, and their results will arrive here: {}.",
                agents.join("; ")
            );
        }
    }

    pub(crate) fn codex_items(&self, batch: &str, note: &str) -> Vec<Value> {
        let message = |role: &str, kind: &str, text: &str| json!({"type":"message","role":role,"content":[{"type":kind,"text":text}]});
        let mut items = vec![message("developer", "input_text", ITEMS_OPENING)];
        let mut author = None;
        let mut last = None;
        for (index, entry) in self.entries.iter().enumerate() {
            let written = matches!(entry.part, Part::Assistant { .. } | Part::Tool(_));
            let quiet = last
                .zip(entry.at)
                .is_none_or(|(last, at)| at - last >= QUIET_MS);
            let mut line = Vec::new();
            if quiet && let Some(at) = entry.at {
                line.push(crate::time::local_minutes(at));
            }
            if written && author != Some(&entry.author) {
                line.push(format!("the replies from here on are by {}", entry.author));
                author = Some(&entry.author);
            }
            if !line.is_empty() {
                items.push(message(
                    "developer",
                    "input_text",
                    &format!("[RemoteCoder: {}.]", line.join(", ")),
                ));
            }
            last = entry.at.or(last);
            match &entry.part {
                Part::User { text, sender } => {
                    let labelled;
                    let text = if *sender == Sender::Person {
                        text
                    } else {
                        labelled = format!("[{}]\n{text}", sender.label());
                        &labelled
                    };
                    items.push(message("user", "input_text", text));
                }
                Part::Assistant { text, phase } => {
                    let mut item = message("assistant", "output_text", text);
                    if let Some(phase) = phase {
                        item["phase"] = json!(phase);
                    }
                    items.push(item);
                }
                Part::Tool(tool) => {
                    let call = format!("rc_h_{batch}_{index}");
                    let arguments = match tool.field {
                        Some(field) => json!({field: tool.input}).to_string(),
                        None if serde_json::from_str::<Map<String, Value>>(&tool.input).is_ok() => {
                            tool.input.clone()
                        }
                        None => json!({"input": tool.input}).to_string(),
                    };
                    items.push(json!({"type":"function_call","name":native_name(&tool.name),"arguments":arguments,"call_id":call}));
                    items.push(
                        json!({"type":"function_call_output","call_id":call,"output":tool.output}),
                    );
                }
                Part::Summary(text) => items.push(message(
                    "developer",
                    "input_text",
                    &format!("[{SUMMARY_LABEL}]\n{text}"),
                )),
                Part::Stopped => items.push(message(
                    "developer",
                    "input_text",
                    &format!("[{STOPPED_LABEL}]"),
                )),
                Part::Compacted | Part::Own { .. } => {}
            }
        }
        items.push(message(
            "developer",
            "input_text",
            &format!("{ITEMS_CLOSING}\n\n{note}"),
        ));
        items
    }

    pub(crate) fn quoted(&self) -> String {
        let mut text = String::from("<conversation>\n");
        let mut own: Option<(&Entry, usize)> = None;
        for entry in &self.entries {
            if matches!(entry.part, Part::Own { .. }) {
                own = Some(own.map_or((entry, 1), |(first, count)| (first, count + 1)));
                continue;
            }
            if let Some(own) = own.take() {
                quote_own(&mut text, own);
            }
            let (label, body) = match &entry.part {
                Part::User { text, sender } => (sender.label().to_owned(), text.clone()),
                Part::Assistant { text, .. } => (entry.author.to_string(), text.clone()),
                Part::Tool(tool) => (
                    format!("Tool call {}", tool.name),
                    format!("{}\nResult:\n{}", tool.input, tool.output),
                ),
                Part::Summary(text) => (SUMMARY_LABEL.to_owned(), text.clone()),
                Part::Stopped => {
                    let _ = writeln!(text, "[{STOPPED_LABEL}]\n");
                    continue;
                }
                Part::Compacted | Part::Own { .. } => continue,
            };
            let at = entry.at.map_or_else(String::new, |at| {
                format!("[{}] ", crate::time::local_minutes(at))
            });
            let _ = writeln!(text, "{at}{label}:\n{body}\n");
        }
        if let Some(own) = own {
            quote_own(&mut text, own);
        }
        text.push_str("</conversation>");
        text
    }

    pub(crate) fn session_context(&self, chat: &str) -> String {
        format!(
            "# The conversation before you\n\nThis chat ran on other models before the user switched it to you. Below is that conversation, quoted in its original order. Its tool calls already ran. Turns this session already holds are marked, and are in your native history. Items left out or shortened can be read with `agent items {chat} --item ITEM_ID`.\n\n{}",
            self.quoted()
        )
    }
}

const SUMMARY_LABEL: &str = "Summary the previous model was given when its context was compacted";
const STOPPED_LABEL: &str = "This turn was stopped before it finished.";

fn quote_own(text: &mut String, (first, count): (&Entry, usize)) {
    let Part::Own { opening } = &first.part else {
        return;
    };
    let at = first.at.map_or_else(String::new, |at| {
        format!("[{}] ", crate::time::local_minutes(at))
    });
    let turns = if count == 1 {
        "A turn this session already holds".to_owned()
    } else {
        format!("{count} turns this session already holds")
    };
    let _ = writeln!(
        text,
        "{at}[{turns} happened here, starting with the user's message \"{opening}\".]\n"
    );
}

fn names<'a>(authors: impl IntoIterator<Item = &'a Author>) -> String {
    authors
        .into_iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(", ")
}

fn native_name(name: &str) -> String {
    name.chars()
        .take(64)
        .map(|character| {
            if character.is_ascii_alphanumeric() || matches!(character, '_' | '-') {
                character
            } else {
                '_'
            }
        })
        .collect()
}

pub(crate) fn opening(text: &str) -> String {
    let mut words = text.split_whitespace();
    let mut opening = words.by_ref().take(12).collect::<Vec<_>>().join(" ");
    let kept = opening.floor_char_boundary(OPENING_BYTES);
    if words.next().is_some() || kept < opening.len() {
        opening.truncate(kept);
        opening.push('…');
    }
    opening
}

pub(crate) fn part(item: &Value) -> Option<Part> {
    let text = |key: &str| item[key].as_str().unwrap_or_default().to_owned();
    let kind = item["type"].as_str().unwrap_or_default();
    let (name, field, input, output) = match kind {
        "" | "reasoning" | "rcHistoryUnavailable" => return None,
        "contextCompaction" => return Some(Part::Compacted),
        "userMessage" => {
            let text = item["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(user_content)
                .collect::<Vec<_>>()
                .join("\n");
            let sender = match item["rcInput"]["kind"].as_str() {
                Some("agent") => Sender::Agent,
                Some("automation") => Sender::Automation,
                _ => Sender::Person,
            };
            return (!text.trim().is_empty()).then_some(Part::User { text, sender });
        }
        "agentMessage" | "plan" => {
            let text = text("text");
            return (!text.trim().is_empty()).then(|| Part::Assistant {
                text,
                phase: item["phase"].as_str().map(str::to_owned),
            });
        }
        "commandExecution" => (
            "shell".to_owned(),
            Some("command"),
            text("command"),
            text("aggregatedOutput"),
        ),
        "fileChange" => (
            "apply_changes".to_owned(),
            Some("changes"),
            item["changes"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|change| {
                    format!(
                        "{} {}\n{}",
                        change["kind"]["type"]
                            .as_str()
                            .or(change["kind"].as_str())
                            .unwrap_or("change"),
                        change["path"].as_str().unwrap_or_default(),
                        change["diff"].as_str().unwrap_or_default()
                    )
                })
                .collect::<Vec<_>>()
                .join("\n"),
            String::new(),
        ),
        "mcpToolCall" => {
            let output = if item["error"].is_null() {
                content_text(&item["result"]["content"])
            } else {
                item["error"]["message"]
                    .as_str()
                    .map_or_else(|| item["error"].to_string(), str::to_owned)
            };
            (
                format!("{}__{}", text("server"), text("tool")),
                None,
                call_arguments(item),
                output,
            )
        }
        "dynamicToolCall" => (
            text("tool"),
            None,
            call_arguments(item),
            content_text(&item["contentItems"]),
        ),
        "webSearch" => (
            "web_search".to_owned(),
            Some("query"),
            text("query"),
            item["results"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|result| {
                    ["title", "url", "snippet"]
                        .iter()
                        .filter_map(|key| result[*key].as_str())
                        .collect::<Vec<_>>()
                        .join("\n")
                })
                .collect::<Vec<_>>()
                .join("\n\n"),
        ),
        "imageView" => (
            "view_image".to_owned(),
            Some("path"),
            text("path"),
            String::new(),
        ),
        _ => (
            kind.to_owned(),
            Some("item"),
            text("id"),
            "[RemoteCoder cannot show this kind of item here]".to_owned(),
        ),
    };
    Some(Part::Tool(Tool {
        name,
        field,
        input,
        output: outcome(item, output),
        cwd: item["cwd"].as_str().map(str::to_owned),
    }))
}

fn call_arguments(item: &Value) -> String {
    let mut arguments = item["arguments"].clone();
    if item["rcVisual"].is_object()
        && let Some(arguments) = arguments.as_object_mut()
    {
        arguments.remove("html");
    }
    if arguments.is_null() {
        arguments = json!({});
    }
    arguments.to_string()
}

fn user_content(part: &Value) -> Option<String> {
    match part["type"].as_str()? {
        "text" | "rcDictation" => part["text"].as_str().map(str::to_owned),
        "image" | "localImage" => Some(match part["path"].as_str() {
            Some(path) => format!("[attached image: {path}]"),
            None => "[attached image, no longer stored]".to_owned(),
        }),
        other => Some(format!(
            "[{other} {}]",
            part["name"]
                .as_str()
                .or(part["path"].as_str())
                .unwrap_or_default()
        )),
    }
}

fn content_text(content: &Value) -> String {
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|part| part["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn outcome(item: &Value, output: String) -> String {
    let mut lines = Vec::new();
    let failed = item["exitCode"].as_i64().filter(|code| *code != 0);
    match (item["status"].as_str(), failed) {
        (_, Some(code)) => lines.push(format!("[exit code {code}]")),
        (Some("failed"), None) => lines.push("[failed]".to_owned()),
        (Some("declined"), None) => lines.push("[declined, did not run]".to_owned()),
        (Some("inProgress"), None) => lines.push("[no result recorded]".to_owned()),
        _ => {}
    }
    if !output.is_empty() {
        lines.push(output);
    }
    for media in item["rcMedia"].as_array().into_iter().flatten() {
        if let Some(path) = media["path"].as_str() {
            lines.push(format!("[image: {path}]"));
        }
    }
    if lines.is_empty() {
        lines.push("(no output)".to_owned());
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOUR: i64 = 60 * 60 * 1000;
    const START: i64 = 1_798_000_000_000;

    fn author(model: &str, harness: Harness) -> Author {
        Author {
            model: Some(model.into()),
            harness,
        }
    }

    fn entry(id: &str, at: i64, item: Value) -> Entry {
        Entry {
            at: Some(at),
            author: author("gpt-6.2-sol", Harness::Codex),
            id: id.into(),
            part: part(&item).unwrap(),
        }
    }

    fn user(text: &str) -> Value {
        json!({"type":"userMessage","content":[{"type":"text","text":text}]})
    }

    fn reply(text: &str) -> Value {
        json!({"type":"agentMessage","text":text,"phase":"final_answer"})
    }

    fn command(output: &str) -> Value {
        json!({"type":"commandExecution","command":"cargo test","aggregatedOutput":output,"cwd":"/work/tree","status":"completed","exitCode":0})
    }

    fn carry(mut oldest_first: Vec<Entry>, budget: usize) -> Carried {
        oldest_first.reverse();
        select(oldest_first, budget, &|_| None)
    }

    fn takeover(harness: Harness) -> Takeover<'static> {
        Takeover {
            chat: "thread-a",
            model: author("claude-opus-5-6", harness),
            returning: false,
            earlier: Vec::new(),
            now: START + 60_000,
            cwd: "/work",
            unreadable: false,
            running: Vec::new(),
        }
    }

    #[test]
    fn a_short_chat_is_carried_whole_in_order_with_its_facts() {
        let carried = carry(
            vec![
                entry("u1", START, user("Fix the flaky test")),
                entry("c1", START + 1, command("1 failed")),
                entry("a1", START + 2, reply("Fixed it")),
            ],
            CARRIED_BYTES,
        );
        assert_eq!(carried.coverage(false), Coverage::Complete);
        assert_eq!(carried.coverage(true), Coverage::Partial);
        let mut takeover = takeover(Harness::Claude);
        takeover.running = vec![("job-1".into(), "Review".into())];
        let note = carried.note(&takeover, Place::Below, Some("fix/flaky"));
        for fact in [
            "from gpt-6.2-sol (in Codex) to you, claude-opus-5-6 (in Claude Code)",
            "quoted below",
            "every message in the chat, and every tool call",
            "Its last command ran in /work/tree (branch fix/flaky). The chat's working directory is /work.",
            "Review (job-1)",
            "`agent items thread-a --item ITEM_ID`",
        ] {
            assert!(note.contains(fact), "{fact}: {note}");
        }
        assert!(!note.contains("last activity before the switch"));
        let quoted = carried.quoted();
        let places = [
            "User:\nFix the flaky test",
            "Tool call shell:\ncargo test\nResult:\n1 failed",
            "gpt-6.2-sol (in Codex):\nFixed it",
        ]
        .map(|text| {
            quoted
                .find(text)
                .unwrap_or_else(|| panic!("{text}: {quoted}"))
        });
        assert!(places.is_sorted());
    }

    #[test]
    fn codex_items_are_native_and_every_call_has_one_valid_result() {
        let long = "x".repeat(200_000);
        let carried = carry(
            vec![
                entry("u1", START, user("Look")),
                entry(
                    "m1",
                    START,
                    json!({"type":"mcpToolCall","server":"remote coder","tool":"read","arguments":{"path":long},"result":{"content":[{"type":"text","text":"ok"}]},"error":null}),
                ),
                entry("c1", START, command(&long)),
                entry("a1", START, reply("Done")),
            ],
            CARRIED_BYTES,
        );
        let items = carried.codex_items("7", "The note");
        assert_eq!(items[0]["content"][0]["text"], ITEMS_OPENING);
        let closing = items.last().unwrap();
        assert_eq!(closing["role"], "developer");
        assert_eq!(
            closing["content"][0]["text"],
            format!("{ITEMS_CLOSING}\n\nThe note")
        );
        let assistant = items
            .iter()
            .find(|item| item["role"] == "assistant")
            .unwrap();
        assert_eq!(assistant["content"][0]["type"], "output_text");
        assert_eq!(assistant["phase"], "final_answer");
        let calls: Vec<_> = items
            .iter()
            .filter(|item| item["type"] == "function_call")
            .collect();
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[0]["name"], "remote_coder__read");
        for call in &calls {
            let arguments = call["arguments"].as_str().unwrap();
            assert!(
                serde_json::from_str::<Value>(arguments)
                    .unwrap()
                    .is_object()
            );
            assert!(call["call_id"].as_str().unwrap().starts_with("rc_h_7_"));
            assert_eq!(
                items
                    .iter()
                    .filter(|item| item["type"] == "function_call_output"
                        && item["call_id"] == call["call_id"])
                    .count(),
                1
            );
        }
        assert_ne!(calls[0]["call_id"], calls[1]["call_id"]);
        let output = items
            .iter()
            .find(|item| {
                item["type"] == "function_call_output" && item["call_id"] == calls[1]["call_id"]
            })
            .unwrap()["output"]
            .as_str()
            .unwrap();
        assert!(output.len() < LONGEST_FULL_SIDE_BYTES + CLIP_MARK_BYTES);
        assert!(output.contains("item c1"));
    }

    #[test]
    fn tools_give_way_to_messages_and_the_total_fits() {
        let budget = 90_000;
        let mut entries = Vec::new();
        for turn in 0..60 {
            entries.push(entry(
                &format!("u{turn}"),
                START + turn,
                user(&format!("ask {turn} {}", "é".repeat(500))),
            ));
            entries.push(entry(
                &format!("c{turn}"),
                START + turn,
                command(&"y".repeat(5_000)),
            ));
        }
        let carried = carry(entries, budget);
        let count = |wanted: fn(&Part) -> bool| {
            carried
                .entries
                .iter()
                .filter(|entry| wanted(&entry.part))
                .count()
        };
        assert_eq!(count(|part| matches!(part, Part::User { .. })), 60);
        let tools = count(|part| matches!(part, Part::Tool(_)));
        assert!(tools > 0 && tools < 60, "{tools}");
        assert!(matches!(
            &carried.entries.last().unwrap().part,
            Part::Tool(_)
        ));
        assert_eq!(carried.coverage(false), Coverage::Complete);
        let bytes: usize = carried
            .entries
            .iter()
            .map(|entry| match &entry.part {
                Part::User { text, .. } => text.len(),
                Part::Tool(tool) => tool.input.len() + tool.output.len(),
                _ => 0,
            })
            .sum();
        assert!(bytes <= budget, "{bytes}");
        let note = carried.note(&takeover(Harness::Claude), Place::Below, None);
        assert!(note.contains("Earlier tool calls are left out"), "{note}");

        let entries: Vec<_> = (0..60)
            .map(|turn| {
                entry(
                    &format!("u{turn}"),
                    START + turn * HOUR,
                    user(&"z".repeat(5_000)),
                )
            })
            .collect();
        let carried = carry(entries.clone(), budget);
        assert_eq!(carried.coverage(false), Coverage::Partial);
        assert_eq!(carried.entries.last(), entries.last());
        assert!(
            carried
                .note(&takeover(Harness::Claude), Place::Below, None)
                .contains("Older messages are left out")
        );
    }

    #[test]
    fn a_result_read_from_one_member_is_shortened_once() {
        let mut older = entry("c1", START, command(&"x".repeat(40_000)));
        assert!(Meter::new(CARRIED_BYTES).admit(&mut older));
        let mut entries = vec![older];
        entries.extend((0..4).map(|_| entry("c", START, command(&"y".repeat(30_000)))));
        let carried = carry(entries, CARRIED_BYTES);
        let Part::Tool(tool) = &carried.entries[0].part else {
            panic!("the oldest call is kept");
        };
        assert_eq!(tool.output.matches("bytes left out here").count(), 1);
        assert!(
            tool.output
                .contains("[… 38800 bytes left out here, item c1 …]")
        );
    }

    #[test]
    fn a_visuals_source_stays_out_and_absent_arguments_are_an_empty_object() {
        let call = |arguments: Value| {
            let Some(Part::Tool(tool)) = part(
                &json!({"type":"dynamicToolCall","tool":"publish_visual","arguments":arguments,"rcVisual":{}}),
            ) else {
                panic!("a dynamic call is a tool");
            };
            tool.input
        };
        assert_eq!(
            call(json!({"title":"Plan","html":"<p>"})),
            r#"{"title":"Plan"}"#
        );
        assert_eq!(call(Value::Null), "{}");
    }

    #[test]
    fn a_compaction_summary_replaces_only_the_older_tool_calls_that_no_longer_fit() {
        let summary = |text: &str| Entry {
            part: Part::Summary(text.into()),
            ..entry("s", START, user("x"))
        };
        let mut entries = vec![
            entry("u1", START, user("first")),
            entry("c1", START, command("old result")),
            summary("the summary"),
        ];
        let small = carry(entries.clone(), CARRIED_BYTES);
        assert_eq!(small.entries.len(), 3);
        assert!(!small.left_out_tools);
        entries.extend(
            (0..5).map(|call| entry("c", START, command(&call.to_string().repeat(30_000)))),
        );
        let large = carry(entries, CARRIED_BYTES);
        assert!(large.left_out_tools);
        let quoted = large.quoted();
        assert!(quoted.contains("the summary") && quoted.contains("first"));
        assert!(!quoted.contains("old result"));
    }

    #[test]
    fn visuals_carry_their_newest_text_once() {
        let digest = "a".repeat(64);
        let embed = format!("![Plan](rc-visual:{digest})");
        assert!(
            crate::storage::visuals::embed_parts(&embed).is_some(),
            "{embed}"
        );
        let mut entries = vec![
            entry("a1", START, reply(&embed)),
            entry("a2", START, reply(&format!("Updated:\n{embed}"))),
        ];
        entries.reverse();
        let quoted = select(entries, CARRIED_BYTES, &|_| Some("Step one".into())).quoted();
        assert_eq!(quoted.matches("Step one").count(), 1);
        assert!(quoted.find("an earlier version").unwrap() < quoted.find("Step one").unwrap());
    }

    #[test]
    fn a_returning_model_is_told_which_part_is_not_its_own() {
        let mut takeover = takeover(Harness::Antigravity);
        takeover.returning = true;
        takeover.earlier = vec![author("gpt-6.2-sol", Harness::Codex)];
        takeover.now = START + 5 * HOUR;
        let own = |text: &str| Entry {
            part: Part::Own {
                opening: opening(text),
            },
            ..entry("own", START, user("x"))
        };
        let carried = carry(
            vec![
                own("Draw the plan"),
                own("Again"),
                entry("u2", START, user("Now build it")),
                Entry {
                    part: Part::Stopped,
                    ..entry("stop", START, user("x"))
                },
            ],
            SESSION_CONTEXT_BYTES,
        );
        let context = carried.session_context("thread-a");
        assert!(context.contains("[2 turns this session already holds happened here, starting with the user's message \"Draw the plan\".]"), "{context}");
        let note = carried.note(&takeover, Place::SessionContext, None);
        for fact in [
            "Turns this session already holds are marked there",
            "Earlier replies in this session include some by gpt-6.2-sol (in Codex).",
            "stopped before it finished",
            "about 5 hours ago",
        ] {
            assert!(note.contains(fact), "{fact}: {note}");
        }
        takeover.model.harness = Harness::Codex;
        assert!(
            carried
                .note(&takeover, Place::Above, None)
                .contains("What happened after that is above")
        );
    }

    #[test]
    fn messages_the_user_did_not_type_and_attachments_say_so() {
        let agent = json!({"type":"userMessage","rcInput":{"kind":"agent"},"content":[
            {"type":"text","text":"Results"},{"type":"image","path":"/media/a.png"},{"type":"image"}]});
        let carried = carry(vec![entry("u1", START, agent)], CARRIED_BYTES);
        assert!(carried.quoted().contains("Message from another agent, not typed by the user:\nResults\n[attached image: /media/a.png]\n[attached image, no longer stored]"));
        assert!(part(&json!({"type":"reasoning","text":"secret"})).is_none());
        assert_eq!(
            part(&json!({"type":"commandExecution","command":"ls","status":"failed","exitCode":2})),
            part(
                &json!({"type":"commandExecution","command":"ls","aggregatedOutput":"","status":"completed","exitCode":2})
            )
        );
    }
}
