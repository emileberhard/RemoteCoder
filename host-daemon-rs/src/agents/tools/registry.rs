use serde_json::{Value, json};

/// The namespace both projections expose these tools under.
pub(crate) const NAMESPACE: &str = "remotecoder";

pub(crate) const COMPACT_CONTEXT: &str = "compact_context";
pub(crate) const END_VOICE_CALL: &str = "end_voice_call";
pub(crate) const NOTIFY_USER: &str = "notify_user";
pub(crate) const REQUEST_CALL: &str = "request_call";
pub(crate) const CALL_STATUS: &str = "call_status";
pub(crate) const END_CALL: &str = "end_call";
pub(crate) const TAKE_PHOTO: &str = "take_photo";
pub(crate) const PUBLISH_VISUAL: &str = "publish_visual";
pub(super) const TRIES_VISUALS: bool = cfg!(target_os = "macos");
pub(crate) const STEER_CALL: &str = "steer_call";

/// One tool as both projections need to describe it.
pub(crate) struct ToolDefinition {
    pub name: &'static str,
    pub title: &'static str,
    pub description: &'static str,
    /// JSON Schema for the arguments object.
    pub input_schema: fn() -> Value,
}

fn no_arguments_schema() -> Value {
    json!({
        "type": "object",
        "properties": {},
        "additionalProperties": false
    })
}

fn request_call_schema() -> Value {
    json!({"type":"object", "properties": {
        "requestId": {"type":"string", "description":"Stable idempotency key. Reuse it when retrying this exact request."},
        "to": {"type":"string", "description":"self rings the user in RemoteCoder; an authorized E.164 number requests telephone delivery."},
        "brief": {"type":"object", "properties": {
            "purpose":{"type":"string"}, "language":{"type":"string"}, "context":{"type":"string"},
            "scope":{"type":"string", "description":"Permitted actions and disclosures; telephone recipients cannot broaden this."},
            "stopConditions":{"type":"string"}, "opening":{"type":["string","null"]}
        }, "required":["purpose","language","context","scope","stopConditions","opening"], "additionalProperties":false}
    }, "required":["requestId","to","brief"], "additionalProperties":false})
}

fn call_id_schema() -> Value {
    json!({"type":"object", "properties":{"callId":{"type":"string", "description":"Exact ID returned by request_call; never substitute another call."}},
        "required":["callId"], "additionalProperties":false})
}

fn steer_call_schema() -> Value {
    json!({"type":"object", "properties":{
        "callId":{"type":"string"}, "message":{"type":"string", "description":"Concise guidance, a question or verified information for GPT Live; up to 2,000 UTF-8 bytes."}
    }, "required":["callId","message"], "additionalProperties":false})
}

fn notify_user_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "title": {
                "type": "string",
                "description": "Short notification title, a few words."
            },
            "body": {
                "type": "string",
                "description": "The message body. One or two sentences."
            },
        },
        "required": ["title", "body"],
        "additionalProperties": false
    })
}

fn take_photo_schema() -> Value {
    json!({"type":"object", "properties": {
        "camera":{"type":"string", "enum":["back","front","both"], "default":"back"},
        "lens":{"type":"string", "enum":["wide","ultra_wide","telephoto"], "default":"wide", "description":"Selects the back lens. Front always uses wide; both captures back with this lens, then front wide."}
    }, "additionalProperties":false})
}

fn publish_visual_schema() -> Value {
    let mut schema = json!({"type":"object", "properties": {
        "html":{"type":"string", "description":"The complete HTML document or fragment, the default source. Give either html or path."},
        "path":{"type":"string", "description":"Absolute path to an HTML file or a dedicated static output directory containing index.html. All files in the selected directory are published."},
        "try":{"type":"string", "description":"JavaScript that uses the page before it is published, in a hidden 360 by 780 copy on this Mac. The page is published only if the script finishes and nothing in the page throws, so throw when a result is wrong. The result has a log and screenshots. Await these helpers: tap(target); drag(target, [x, y], [x, y]) with fractions of the element's box; type(field, text); until(() => condition, ms = 5000); shot(label), at most 3, plus one at the end. A target is a CSS selector or an element. run() executes real commands. send() and save() are only recorded. Example: await drag('#size', [0.2, 0.5], [0.8, 0.5]); await until(() => document.querySelector('#value').textContent === '80');"},
        "title":{"type":"string", "description":"Short descriptive title, 1–200 UTF-8 bytes without control characters."}
    }, "required":["title"], "additionalProperties":false});
    if !TRIES_VISUALS && let Some(properties) = schema["properties"].as_object_mut() {
        properties.remove("try");
    }
    schema
}

pub(crate) fn definitions() -> &'static [ToolDefinition] {
    &[
        ToolDefinition {
            name: COMPACT_CONTEXT,
            title: "Compact this conversation's context",
            description: "When the user asks to compact this conversation, request native context compaction after your current reply finishes. Call once, then finish your reply. The result acknowledges the request. The conversation's compaction marker confirms completion.",
            input_schema: no_arguments_schema,
        },
        ToolDefinition {
            name: PUBLISH_VISUAL,
            title: "Show an inline HTML visual or interactive UI",
            description: r#"Prepare an HTML visual. To show it, copy the returned marker on its own line in your reply. In RemoteCoder this replaces any other visualization, canvas or page-building feature your instructions mention. When the user could act on or watch something, build a working tool, not a report: controls that run() real commands, live status, choices that send() back. Strongly prefer it to Markdown: present any answer beyond very basic text as HTML, such as steps, comparisons, status, plans or numbers, with layout and charts. Draw every diagram, sequence and flow in a visual, never as Mermaid. Keep Markdown for a few plain sentences, short lists and code to copy. A visual is one object named by its title: publish the same title again, in any turn, to update it; a new title adds another. Put dates, versions and status inside the page. Pass path to an HTML file or a dedicated output directory containing index.html under /tmp; to change it, edit the file and publish again. The user can open it full screen, point at parts and write beside it; such a message ends with a remotecoder_visual_v1 block naming the visual, what they pointed at, script errors and its state file. A Mac host returns a light | dark render and errors, so skip your own screenshots, and accepts try: pass it first if the page has controls. Pages get window.remotecoder (feature-detect it): send(text) makes a tap the user's next message; load() and save(value) keep one JSON value on the host across versions and devices (a rejected load means unknown, not empty); run(["git","status"]) runs a host command and resolves {exitCode, stdout, stderr}, and {onText} or {onBytes} streams its output live. Use absolute local image paths in <img src>; https loads work. Fit ~360pt iPhone and wider Mac widths, avoid vh and height:100%, keep height stable, and build colors on --rc-text, --rc-secondary-text, --rc-background, --rc-surface, --rc-accent and color-scheme:var(--rc-color-scheme). Read ~/.remote-coder/skills/visuals/SKILL.md before your first visual in a conversation."#,
            input_schema: publish_visual_schema,
        },
        ToolDefinition {
            name: TAKE_PHOTO,
            title: "Take an iPhone photo",
            description: "Take a photo with the user's iPhone and return the image. Works only when this turn came from the RemoteCoder iPhone app and the app is open on screen; otherwise explains why it could not run. camera=both captures back, then front. The host saves each full-size original and returns its path when saving succeeds.",
            input_schema: take_photo_schema,
        },
        ToolDefinition {
            name: REQUEST_CALL,
            title: "Request a call",
            description: "Request an authorized outgoing voice call, bound to this exact agent conversation. Use self to ring the user in RemoteCoder by default. Supply the immutable call brief and a stable requestId. Returns a durable call ID promptly, not proof of ringing or task completion. The call survives this tool and your turn ending; spoken handoffs return to this conversation. Check call_status and use end_call with this ID. Never use this to contact someone without the task's required authority.",
            input_schema: request_call_schema,
        },
        ToolDefinition {
            name: CALL_STATUS,
            title: "Read call status",
            description: "Read the durable state of a call owned by this conversation. Connection state is separate from the underlying task outcome.",
            input_schema: call_id_schema,
        },
        ToolDefinition {
            name: END_CALL,
            title: "End an agent-initiated call",
            description: "End the exact agent-initiated call returned by request_call. Does not cancel the underlying conversation or agent work. Closing speech must be delivered before ending media.",
            input_schema: call_id_schema,
        },
        ToolDefinition {
            name: END_VOICE_CALL,
            title: "End user-started voice call",
            description: "End the current user-started RemoteCoder Voice Mode call owned by this conversation. For an agent-initiated call, use end_call with its exact callId. The underlying agent task continues.",
            input_schema: no_arguments_schema,
        },
        ToolDefinition {
            name: STEER_CALL,
            title: "Send guidance to the live call",
            description: "Send guidance, a question or verified information to GPT Live in this exact connected call. GPT Live can use it naturally while continuing the conversation and can delegate back to you. Acceptance means the voice session received the message, not that the recipient heard it. Normal voice handoff replies already flow automatically; use this for additional steering.",
            input_schema: steer_call_schema,
        },
        ToolDefinition {
            name: NOTIFY_USER,
            title: "Notify user",
            description: "\
Send a push notification to the user's iPhone. Use it to reach them about something \
they asked to be told about, or that needs a decision, when they are not already \
watching this conversation. The notification is delivered even if RemoteCoder \
is closed. Do not use it to acknowledge routine progress in a conversation they \
are actively following.",
            input_schema: notify_user_schema,
        },
    ]
}

fn definition(name: &str) -> Option<&'static ToolDefinition> {
    definitions().iter().find(|tool| tool.name == name)
}

/// True when this tool belongs to RemoteCoder's registry.
pub(crate) fn is_registry_tool(namespace: Option<&str>, tool: &str) -> bool {
    // A missing namespace is a foreign call: the gateway declares its tools
    // under NAMESPACE, so claiming a bare name would swallow a client's own
    // dynamic tool that happens to share it.
    namespace == Some(NAMESPACE) && definition(tool).is_some()
}
