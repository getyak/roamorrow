import test from "node:test";
import assert from "node:assert/strict";
import { compatibleModel } from "./compatible-model.mjs";
import { createCompanionBridge } from "./companion-runtime.mjs";

const settings = {
  model: "org/fixture:fast",
  apiKey: "fixture-key",
  baseURL: "https://models.example.test/openai/v1/",
};
const url = "https://models.example.test/openai/v1/chat/completions";
test("private model configuration rejects ambiguous or insecure targets", () => {
  assert.equal(compatibleModel({}), undefined);
  for (const baseURL of [
    "http://example.test",
    "https://a:b@example.test",
    "https://example.test?key=abc",
    "https://example.test#fragment",
    url,
  ]) {
    assert.throws(() => compatibleModel({ ...settings, baseURL }));
  }
  assert.throws(() => compatibleModel({ ...settings, model: "not an id" }));
});
test("brief and tool completions use the configured model and server, never a client override", async () => {
  let calls = 0;
  const compatible = compatibleModel({
    ...settings,
    dispatch: async (endpoint, options) => {
      assert.equal(endpoint, url);
      assert.equal(options.redirect, "error");
      assert.equal(options.headers.Authorization, "Bearer fixture-key");
      const body = JSON.parse(options.body);
      assert.equal(body.model, settings.model);
      assert.equal(body.stream, false);
      assert.equal(body.baseURL, undefined);
      calls++;
      return Response.json({
        choices: [{ message: { role: "assistant", content: '{"pick":1}' } }],
      });
    },
  });
  await compatible.complete({ model: "other", baseURL: "https://wrong.test", messages: [] });
  assert.equal(await compatible.select({ cafes: [{ pick: 1 }] }), '{"pick":1}');
  assert.equal(calls, 2);
});
test(
  "private DSH relay streams chat completions from a custom base URL",
  { timeout: 100000 },
  async () => {
    const compatible = compatibleModel(settings);
    const results = [];
    const bridge = createCompanionBridge({
      compatible,
      openai: settings.apiKey,
      dispatch: async (endpoint, options) => {
        assert.equal(endpoint, url);
        assert.equal(options.redirect, "error");
        assert.equal(options.headers.Authorization, "Bearer fixture-key");
        const input = JSON.parse(options.body);
        assert.equal(input.model, settings.model);
        assert.equal(input.stream, true);
        const response =
          [{ role: "assistant", content: "verified" }, {}]
            .map(
              (delta, i) =>
                "data: " +
                JSON.stringify({
                  id: "chatcmpl-1",
                  model: settings.model,
                  object: "chat.completion.chunk",
                  created: 123456,
                  choices: [{ index: 0, delta, finish_reason: i ? "stop" : null }],
                }) +
                "\n\n",
            )
            .join("") + "data: [DONE]\n\n";
        return new Response(response, { headers: { "content-type": "text/event-stream" } });
      },
    });
    await bridge.run(
      {
        provider: "openai",
        system: "Return the answer",
        messages: [{ role: "user", content: "Hello" }],
      },
      (event) => results.push(event),
      AbortSignal.timeout(90000),
    );
    assert.deepEqual(results, [{ type: "complete", text: "verified" }]);
  },
);

test("OpenAI Responses preserves the configured model, function calls and their receipts", async () => {
  const calls = [];
  const fn = { name: "lookup", parameters: { type: "object", properties: {} } };
  const service = compatibleModel({
    ...settings,
    baseURL: "https://api.openai.com/v1",
    dispatch: async (endpoint, options) => {
      assert.equal(endpoint, "https://api.openai.com/v1/responses");
      const params = JSON.parse(options.body);
      assert.equal(params.model, settings.model);
      assert.equal(params.store, false);
      assert.equal(params.temperature, undefined);
      assert.equal(params.reasoning, undefined);
      assert.equal(params.max_tokens, undefined);
      calls.push(params);
      return Response.json({
        status: "completed",
        output:
          calls.length === 1
            ? [{ type: "function_call", call_id: "call_1", name: "lookup", arguments: "{}" }]
            : [
                { type: "reasoning" },
                {
                  type: "message",
                  role: "assistant",
                  content: [{ type: "output_text", text: "verified" }],
                },
              ],
      });
    },
  });
  const messages = [{ role: "user", content: "Check the schedule" }];
  const tools = [{ type: "function", function: fn }];
  const first = await service.complete({
    model: "wrong",
    messages,
    tools,
    parallel_tool_calls: false,
    max_tokens: 400,
    temperature: 1,
  });
  assert.equal(first.choices[0].finish_reason, "tool_calls");
  assert.equal(calls[0].tools[0].strict, false);
  assert.equal(calls[0].parallel_tool_calls, false);
  assert.equal(calls[0].max_output_tokens, 400);
  const second = await service.complete({
    messages: [
      ...messages,
      first.choices[0].message,
      { role: "tool", tool_call_id: "call_1", content: "ok" },
    ],
    tools,
    tool_choice: "none",
  });
  assert.equal(calls[1].tools, undefined);
  assert.deepEqual(calls[1].input.slice(1), [
    { type: "function_call", call_id: "call_1", name: "lookup", arguments: "{}" },
    { type: "function_call_output", call_id: "call_1", output: "ok" },
  ]);
  assert.equal(second.choices[0].message.content, "verified");
});
test("an incomplete response cannot become an executable tool call", async () => {
  const client = compatibleModel({
    ...settings,
    baseURL: "https://api.openai.com/v1",
    dispatch: async () =>
      Response.json({
        status: "incomplete",
        output: [{ type: "function_call", name: "lookup", call_id: "x", arguments: "{}" }],
      }),
  });
  await assert.rejects(client.complete({ messages: [] }), /Incomplete/);
});
