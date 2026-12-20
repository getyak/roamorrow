import test from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { setTimeout as delay } from "node:timers/promises";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import { companionTurn, createCompanionBridge } from "./companion-runtime.mjs";
import { createBriefServer } from "./server.mjs";
import { encodeTurn } from "./x03-runtime.mjs";
import { compatibleModel } from "./compatible-model.mjs";
import { agentModel } from "./agent-model.mjs";

const question = "Research Kyoto, then verify my route.";
const tool = "mcp__roamorrow__search_travel_posts";
const tools = [
  {
    type: "function",
    function: {
      name: "search_travel_posts",
      description: "Search for experiences",
      parameters: {
        type: "object",
        properties: { destination: { type: "string" }, cursor: { type: "string" } },
        required: ["destination"],
      },
    },
  },
];
const system = "Use only supplied evidence for the travel guide.";
const history = [
  { role: "user", content: "I am visiting Japan." },
  { role: "assistant", content: "Which city?" },
];
const messages = [...history, { role: "user", content: question }];
test("device resume retains evidence and keeps the traveler request readable", () => {
  const steps = [
    { role: "assistant", tool_calls: [{ id: "id1", function: { name: "read_route" } }] },
    { role: "tool", tool_call_id: "id1", content: "device receipt" },
  ];
  const turn = companionTurn([...messages, ...steps]);
  assert.deepEqual(turn.history, history);
  assert.ok(turn.prompt.includes(JSON.stringify(steps)));
  assert.ok(turn.prompt.endsWith(question));
  assert.throws(() => companionTurn([{ role: "system", content: "bad" }, ...messages]));
  assert.throws(() => companionTurn(steps));
});
function responsesStream(call) {
  const item = call
    ? {
        type: "function_call",
        id: "fc_1",
        call_id: "call_1",
        name: tool,
        arguments: '{"destination":"Kyoto"}',
        status: "completed",
      }
    : {
        type: "message",
        id: "msg_1",
        role: "assistant",
        status: "completed",
        content: [{ type: "output_text", text: "verified", annotations: [] }],
      };
  const response = {
    id: "resp_1",
    model: agentModel,
    object: "response",
    status: "in_progress",
    output: [],
  };
  const events = [
    { type: "response.created", response },
    {
      type: "response.output_item.added",
      output_index: 0,
      item: call ? { ...item, arguments: "" } : { ...item, content: [] },
    },
    ...(call
      ? [
          {
            type: "response.function_call_arguments.delta",
            item_id: item.id,
            output_index: 0,
            delta: item.arguments,
          },
        ]
      : [
          {
            type: "response.content_part.added",
            item_id: item.id,
            output_index: 0,
            content_index: 0,
            part: { type: "output_text", text: "", annotations: [] },
          },
          {
            type: "response.output_text.delta",
            item_id: item.id,
            output_index: 0,
            content_index: 0,
            delta: "verified",
          },
        ]),
    { type: "response.output_item.done", output_index: 0, item },
    {
      type: "response.completed",
      response: {
        ...response,
        status: "completed",
        output: [item],
        usage: { input_tokens: 10, output_tokens: 3, total_tokens: 13 },
      },
    },
  ];
  return events.map((e) => "event: " + e.type + "\ndata: " + JSON.stringify(e) + "\n\n").join("");
}
for (const mode of ["deepseek", "openai", "private-openai", "private-hosted-model"])
  test(
    "Go peer wire, DSH and " + mode + " return a verified MCP receipt",
    { timeout: 220000 },
    async (t) => {
      const custom = mode.startsWith("private-");
      const provider = custom ? "openai" : mode;
      const compatible = custom
        ? compatibleModel({
            apiKey: "fake-openai-key",
            baseURL: "https://api.openai.com/v1/",
            model: mode === "private-hosted-model" ? agentModel : "selected-model",
          })
        : undefined;
      const token = randomBytes(32).toString("hex");
      let calls = 0;
      let failure;
      const long = !!process.env.ROAMORROW_LONG_TEST && provider === "deepseek";
      const bridge = createCompanionBridge({
        compatible,
        deepseek: "fake-deep-key",
        openai: "fake-openai-key",
        dispatch: async (url, options) => {
          try {
            const body = JSON.parse(options.body);
            const open = provider === "openai";
            const transcript = open ? body.input : body.messages;
            const start = transcript.findIndex((m) => m.role === "user");
            assert.deepEqual(transcript.slice(start, start + history.length), history);
            assert.equal(transcript[start + history.length].content[0].text, question);
            assert.ok(options.body.includes("social-research"));
            assert.ok(options.body.includes(tool));
            assert.ok(!options.body.includes(token));
            assert.equal(
              url,
              open
                ? "https://api.openai.com/v1/responses"
                : "https://api.deepseek.com/anthropic/v1/messages",
            );
            if (open) {
              assert.equal(body.model, compatible?.model ?? agentModel);
              const lookup = body.tools.find((item) => item.name === tool);
              assert.equal(lookup.strict, false);
              assert.deepEqual(lookup.parameters.required, ["destination"]);
              assert.ok(lookup.parameters.properties.cursor);
              assert.equal(body.reasoning?.effort, mode === "private-openai" ? undefined : "high");
              assert.equal(body.store, false);
            }
            calls++;
            if (calls === 1 && long) await delay(125000, undefined, { signal: options.signal });
            if (calls === 2) assert.ok(options.body.includes("evidence-42"));
            assert.ok(calls <= 2);
            return new Response(
              open
                ? responsesStream(calls === 1)
                : encodeTurn(
                    calls === 1
                      ? {
                          type: "tool_use",
                          name: tool,
                          id: "call_1",
                          input: { destination: "Kyoto" },
                        }
                      : { type: "text", text: "verified" },
                    "m" + calls,
                  ),
              { headers: { "Content-Type": "text/event-stream" } },
            );
          } catch (e) {
            failure = e;
            throw e;
          }
        },
      });
      const server = createBriefServer({ token, companion: bridge });
      server.listen(0, "127.0.0.1");
      await once(server, "listening");
      t.after(() => {
        server.closeAllConnections();
        server.close();
      });
      const post = (path, data) =>
        fetch("http://127.0.0.1:" + server.address().port + "/v1/companion/" + path, {
          method: "POST",
          headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
          body: JSON.stringify(data),
        });
      const start = performance.now();
      const res = await post("run", {
        system,
        tools,
        messages,
        provider,
        timeZone: "Asia/Singapore",
      });
      assert.equal(res.status, 200);
      let reply = "",
        receipts = 0,
        beats = 0;
      for await (const line of createInterface({ input: Readable.fromWeb(res.body) })) {
        const e = JSON.parse(line);
        if (e.type === "running") {
          beats++;
          continue;
        }
        if (e.type === "tool") {
          assert.equal(e.name, "search_travel_posts");
          assert.deepEqual(e.arguments, { destination: "Kyoto" });
          const payload = { id: e.id, content: '{"status":"ok","data":"evidence-42"}' };
          assert.equal((await post("receipt", payload)).status, 200);
          assert.equal((await post("receipt", payload)).status, 409);
          receipts++;
        } else if (e.type === "complete") reply = e.text;
      }
      if (failure) throw failure;
      assert.equal(calls, 2);
      assert.equal(receipts, 1);
      assert.equal(reply, "verified");
      if (long) {
        assert.ok(performance.now() - start > 120000);
        assert.ok(beats >= 8);
      }
    },
  );
