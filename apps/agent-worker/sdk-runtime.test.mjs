import assert from "node:assert/strict";
import { mkdtemp, readdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createDshSelector } from "./dsh-selector.mjs";

function modelResponse(text) {
  const events = [
    [
      "message_start",
      {
        message: {
          id: "synthetic-cafe-ranking",
          type: "message",
          role: "assistant",
          model: "deepseek-flash",
          content: [],
          stop_reason: null,
          usage: { input_tokens: 1, output_tokens: 0 },
        },
      },
    ],
    ["content_block_start", { index: 0, content_block: { type: "text", text: "" } }],
    ["content_block_delta", { index: 0, delta: { type: "text_delta", text } }],
    ["content_block_stop", { index: 0 }],
    ["message_delta", { delta: { stop_reason: "end_turn" }, usage: { output_tokens: 5 } }],
    ["message_stop", {}],
  ];
  return new Response(
    events.map(([type, data]) => `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`).join(""),
    { headers: { "Content-Type": "text/event-stream" } },
  );
}

test("the pinned SDK launches its tool-less runtime and completes a synthetic model turn", { timeout: 20_000 }, async (t) => {
  const root = await mkdtemp(join(tmpdir(), "roamorrow-ranker-runtime-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  let requests = 0;
  const select = createDshSelector({
    root,
    apiKey: "synthetic-unused-upstream-key",
    dispatch: async (request) => {
      requests += 1;
      assert.equal(request.tools, undefined);
      assert.equal(request.max_tokens, 120);
      assert.match(request.messages[0].content, /Fixture Cafe/u);
      const attemptFiles = await readdir(root, { recursive: true });
      assert.equal(attemptFiles.some((path) => /\.(?:jsonl|ndjson)(?:\.|$)/u.test(path)), false);
      return modelResponse('{"pick":1}');
    },
  });
  const result = await select(
    {
      localDate: "2026-11-29",
      timeZone: "Asia/Shanghai",
      destination: "Fixture City",
      footprintCoverage: "unknown",
      visitCount: 0,
      cafes: [{ pick: 1, name: "Fixture Cafe", address: "" }],
    },
    AbortSignal.timeout(15_000),
  );
  assert.deepEqual(JSON.parse(result), { pick: 1 });
  assert.equal(requests, 1);
  assert.deepEqual(await readdir(root), []);
});
