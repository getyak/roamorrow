import assert from "node:assert/strict";
import test from "node:test";
import { createOpenAISelector } from "./openai-selector.mjs";
import { runServer } from "./brief-test-support.mjs";

test("uses a short-lived OpenAI agent with only public candidates", async (t) => {
  const session = { id: "sess_synthetic" };
  const turn = { id: "turn_synthetic", session_id: session.id, subagent_id: null };
  const providerEvents = [
    { type: "agent.session.created", session },
    { type: "agent.session.turn.created", turn, turn_id: turn.id },
    {
      type: "agent.session.turn.item.done",
      output_index: 0,
      item: {
        id: "message_synthetic",
        type: "message",
        role: "assistant",
        phase: "final_answer",
        status: "completed",
        turn_id: turn.id,
        content: [{ type: "output_text", text: '{"pick":2}' }],
      },
    },
    {
      type: "agent.session.turn.completed",
      turn_id: turn.id,
      turn: { ...turn, status: "completed" },
    },
    { type: "agent.session.idle", session },
  ];
  const methods = [];
  const select = createOpenAISelector({
    apiKey: "synthetic-project-key",
    fetch: async (url, options) => {
      methods.push(options.method);
      const headers = new Headers(options.headers);
      assert.equal(headers.get("openai-beta"), "agents=v1");
      if (options.method === "DELETE") {
        assert.equal(String(url), `https://api.openai.com/v1/agents/sessions/${session.id}`);
        return Response.json({ id: session.id, deleted: true, object: "agent.session.deleted" });
      }
      assert.equal(String(url), "https://api.openai.com/v1/agents/sessions");
      assert.equal(options.redirect, "error");
      const body = JSON.parse(options.body);
      assert.deepEqual(body.environment, { type: "none" });
      assert.deepEqual(body.agent.tools, []);
      assert.deepEqual(body.spend_control, { limit: 1 });
      assert.deepEqual(body.agent.text.format.schema.properties.pick.enum, [1, 2]);
      assert.deepEqual(JSON.parse(body.input), {
        cafes: [
          { pick: 1, name: "甲咖啡馆", address: "" },
          { pick: 2, name: "乙咖啡馆", address: "" },
        ],
      });
      return new Response(
        providerEvents.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""),
        { headers: { "Content-Type": "text/event-stream" } },
      );
    },
  });
  const request = await runServer(t, select);
  const response = await request();
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { cafeId: "place:b" });
  assert.deepEqual(methods, ["POST", "DELETE"]);
});

test("does not retry OpenAI when API credit is exhausted", async (t) => {
  let requests = 0;
  const select = createOpenAISelector({
    apiKey: "synthetic-project-key",
    fetch: async () => {
      requests++;
      return Response.json(
        { error: { code: "credit_balance_exhausted" } },
        { status: 429, headers: { "Retry-After": "1" } },
      );
    },
  });
  const request = await runServer(t, select);
  const response = await request();
  assert.equal(response.status, 502);
  assert.deepEqual(await response.json(), { error: "model_unavailable" });
  assert.equal(requests, 1);
});
