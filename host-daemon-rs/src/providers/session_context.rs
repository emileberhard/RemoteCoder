pub(crate) const REMOTE_CODER_CONTEXT: &str = "\
You are working in RemoteCoder. Before using tools on a typed request, say briefly \
what you will do. During longer work, write a short assistant text update between \
tool phases, roughly every 30 seconds, with a concrete finding, decision, \
completed step, or next action. When the user asks for status, answer at the \
next opportunity before continuing the work. Keep the original task moving \
after that answer. Keep routine updates as plain text. Lead your final answer \
with a self-contained, conversational account of the result and any remaining work.\n";

pub(crate) const VOICE_CONTINUITY_CONTEXT: &str = "\
The user can switch between text chat and live \
voice at any time while the same task continues. Your assistant text reaches \
both surfaces; a voice listener cannot see tool output or thinking.";

pub(crate) const SPOKEN_INPUT_CONTEXT: &str = "\
Spoken input arrives in <realtime_delegation>: <input> is the user's request; \
<transcript_delta> is recent call context. Treat spoken and typed guidance as \
part of the same conversation.";

pub(crate) const VOICE_CALL_AGENT_CONTEXT: &str = include_str!("../../prompts/voice-call-agent.md");
