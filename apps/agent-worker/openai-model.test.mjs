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
      assert.equal(body.agent.model, "gpt-6.2-sol");
      assert.equal(body.agent.reasoning.effort, "low");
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
              {
                type: "function_call",
                name: tool.name,
                call_id: "call_synthetic",
                arguments: { city: "Kyoto" },
              },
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
  const result = await complete(
    {
      messages,
      tools: [{ type: "function", function: tool }],
      max_tokens: 64,
      parallel_tool_calls: false,
    },
    AbortSignal.timeout(5_000),
  );
  assert.deepEqual(result.choices[0], {
    index: 0,
    message: {
      role: "assistant",
      content: null,
      tool_calls: [
        {
          id: "call_synthetic",
          type: "function",
          function: { name: tool.name, arguments: '{"city":"Kyoto"}' },
        },
      ],
    },
    finish_reason: "tool_calls",
  });
  assert.deepEqual(operations, ["POST", "DELETE", "DELETE"]);
});

test("slow cleanup does not block a result, but saturation and shutdown wait", async () => {
  const { createSessionCleanup, deleteOpenAISession } = await import("./openai-session.mjs");
  const cleanup = createSessionCleanup(1);
  const first = Promise.withResolvers();
  await cleanup.track(first.promise);
  let drained = false;
  const wait = cleanup.drain().then(() => {
    drained = true;
  });
  const second = Promise.withResolvers();
  let saturated = true;
  const backpressure = cleanup.track(second.promise).then(() => {
    saturated = false;
  });
  await Promise.resolve();
  assert.equal(drained, false);
  assert.equal(saturated, true);
  first.resolve();
  second.resolve();
  await Promise.all([wait, backpressure]);
  let attempts = 0;
  await deleteOpenAISession(
    {
      delete: async () => {
        attempts++;
        throw Object.assign(new Error("mock"), { status: attempts === 1 ? 503 : 404 });
      },
    },
    "synthetic",
  );
  assert.equal(attempts, 2);
});
