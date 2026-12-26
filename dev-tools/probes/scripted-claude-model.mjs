const MARKER = /RCSTEPS:([A-Za-z0-9_-]+)/;

export const asks = steps => `RCSTEPS:${Buffer.from(JSON.stringify(steps)).toString("base64url")}`;

const texts = message => typeof message.content === "string" ? [message.content]
    : message.content.filter(block => block.type === "text").map(block => block.text);

function next(messages) {
    const asked = messages.findLastIndex(message => message.role === "user" && texts(message).some(text => MARKER.test(text)));
    if (asked < 0) return [];
    const [, encoded] = texts(messages[asked]).findLast(text => MARKER.test(text)).match(MARKER);
    const steps = JSON.parse(Buffer.from(encoded, "base64url"));
    const taken = messages.slice(asked).filter(message => message.role === "assistant"
        && Array.isArray(message.content) && message.content.some(block => block.type === "tool_use"));
    return steps[taken.length] ?? [];
}

function reply({ model, messages }) {
    const calls = next(messages);
    const blocks = calls.length
        ? calls.map(call => [{ type: "tool_use", id: `toolu_${crypto.randomUUID().replaceAll("-", "")}`, name: call.name, input: {} },
            { type: "input_json_delta", partial_json: JSON.stringify(call.input) }])
        : [[{ type: "text", text: "" }, { type: "text_delta", text: "done" }]];
    const usage = { input_tokens: 1, output_tokens: 1, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 };
    const events = [
        { type: "message_start", message: { id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model,
            content: [], stop_reason: null, stop_sequence: null, usage } },
        ...blocks.flatMap(([content_block, delta], index) => [
            { type: "content_block_start", index, content_block },
            { type: "content_block_delta", index, delta },
            { type: "content_block_stop", index },
        ]),
        { type: "message_delta", delta: { stop_reason: calls.length ? "tool_use" : "end_turn", stop_sequence: null }, usage },
        { type: "message_stop" },
    ];
    return new Response(events.map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""),
        { headers: { "Content-Type": "text/event-stream" } });
}

export function startScriptedClaudeModel(model) {
    const server = Bun.serve({
        hostname: "127.0.0.1", port: 0, idleTimeout: 0,
        fetch: async request => {
            const { pathname } = new URL(request.url);
            if (pathname === "/v1/models") return Response.json({ has_more: false,
                data: [{ id: model, line: "scripted", lifecycle: "active", created_at: "2026-01-01T00:00:00Z" }] });
            if (!pathname.endsWith("/v1/messages")) return Response.json({ error: { type: "not_found_error" } }, { status: 404 });
            return reply(await request.json());
        },
    });
    return { url: `http://127.0.0.1:${server.port}`, stop: () => server.stop(true) };
}
