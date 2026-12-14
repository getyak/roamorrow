import assert from "node:assert/strict";
import test from "node:test";
import { createOpenAIModel } from "./openai-model.mjs";

test("translates an offered Agents function into a client-owned call and deletes the session", async () => {
  const session = { id: "sess_synthetic" };
  const messages = [{ role: "user", content: "Look up Kyoto." }];
  const tool = {
    name: "get_city_kit",
    description: "Read public city information",
    parameters: { type: "object", properties: { city: { type: "string" } } },
  };
  const operations = [];
  const complete = createOpenAIModel({
    apiKey: "synthetic-project-key",
    fetch: async (url, options) => {
      operations.push(options.method);
      if (options.method === "DELETE") {
        assert.equal(String(url), "https://api.openai.com/v1/agents/sessions/sess_synthetic");
        if (operations.length === 2) return Response.json({ error: {} }, { status: 503 });
        return Response.json({ id: session.id, deleted: true, object: "agent.session.deleted" });
      }
      assert.equal(String(url), "https://api.openai.com/v1/agents/sessions");
      assert.equal(options.redirect, "error");
      const body = JSON.parse(options.body);
      assert.deepEqual(JSON.parse(body.input), messages);
      assert.deepEqual(body.environment, { type: "none" });
      assert.deepEqual(body.agent.tools, [{ type: "function", ...tool }]);
      const events = [
        { type: "agent.session.created", session },
        {
          type: "agent.session.requires_action",
          session: {
            ...session,
            required_actions: [
              { type: "function_call", name: tool.name, call_id: "call_synthetic", arguments: { city: "Kyoto" } },
            ],
          },
        },
      ];
      return new Response(
        events.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""),
        { headers: { "Content-Type": "text/event-stream" } },
      );
    },
  });
  const result = await complete({
    messages, tools: [{ type: "function", function: tool }], max_tokens: 64, parallel_tool_calls: false,
  }, AbortSignal.timeout(5_000));
  assert.deepEqual(result.choices[0], {
    index: 0,
    message: {
      role: "assistant",
      content: null,
      tool_calls: [{
        id: "call_synthetic", type: "function", function: { name: tool.name, arguments: '{"city":"Kyoto"}' },
      }],
    },
    finish_reason: "tool_calls",
  });
  assert.deepEqual(operations, ["POST", "DELETE", "DELETE"]);
});
