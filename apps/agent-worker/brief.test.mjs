import { once } from "node:events";
import assert from "node:assert/strict";
import test from "node:test";
import { createOpenAISelector } from "./openai-selector.mjs";
import { createBriefServer } from "./server.mjs";

const token = "synthetic-test-token-32-chars-long";
const requestBody = {
  localDate: "2026-11-29",
  timeZone: "Asia/Shanghai",
  destination: "黄浦",
  footprintCoverage: "partial",
  visitCount: 1,
  cafes: [
    {
      id: "place:a",
      name: "甲咖啡馆",
      source: "fixture",
      attributionURL: "https://example.invalid/attribution",
    },
    { id: "place:b", name: "乙咖啡馆", source: "fixture" },
  ],
};

async function runServer(t, select, options = {}) {
  const server = createBriefServer({ token, select, ...options });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });
  const baseURL = "http://127.0.0.1:" + server.address().port;
  return (input = requestBody, authorization = token) =>
    fetch(baseURL + "/v1/brief-suggestions", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + authorization,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(input),
    });
}

test("ranks projected public candidates and returns the canonical cafe ID", async (t) => {
  const request = await runServer(t, async (input) => {
    const prompt = JSON.stringify(input);
    assert.doesNotMatch(prompt, /place:[ab]|mapsURL|attribution|source|visits/);
    assert.equal(input.cafes[0].name, "甲咖啡馆");
    assert.equal(input.footprintCoverage, "partial");
    return JSON.stringify({ pick: input.cafes[1].pick });
  });
  const response = await request();
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { cafeId: "place:b" });
});

test("rejects a request with the wrong credentials before asking the model", async (t) => {
  const request = await runServer(t, () => assert.fail("unexpected model call"));
  assert.equal((await request(requestBody, "invalid")).status, 401);
});

test("rejects invalid evidence and unsupported private input", async (t) => {
  const request = await runServer(t, () => assert.fail("unexpected model call"));
  const input = { ...requestBody, privateCoordinates: [1, 2] };
  assert.equal((await request(input)).status, 400);
  const oversized = { ...requestBody, destination: "z".repeat(40_000) };
  assert.equal((await request(oversized)).status, 413);
});

test("rejects unknown selections and never reflects unverified model text", async (t) => {
  const request = await runServer(
    t,
    async () => '{"pick":999,"text":"It opens at 6:00"}',
  );
  const response = await request();
  assert.equal(response.status, 502);
  assert.doesNotMatch(await response.text(), /999|6:00/);
});

test("aborts timed-out work and returns a fallback response", async (t) => {
  let aborted = false;
  const request = await runServer(
    t,
    (_, signal) =>
      new Promise((_, reject) => {
        signal.addEventListener("abort", () => {
          aborted = true;
          reject(signal.reason);
        });
      }),
    { timeoutMs: 25 },
  );
  assert.equal((await request()).status, 504);
  assert.ok(aborted);
});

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
