import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DeepSeekHarness } from "@deepseek-ai/dsh-sdk-client";
import { disabledMinimalProfilePlugins } from "./dsh-selector.mjs";

const model = "deepseek-flash";
const toolName = "mcp__roamorrow__search_places";

function encodeTurn(block, id) {
  const isTool = block.type === "tool_use";
  const events = [
    [
      "message_start",
      {
        message: {
          id,
          type: "message",
          role: "assistant",
          model,
          content: [],
          stop_reason: null,
          usage: { input_tokens: 0, output_tokens: 0 },
        },
      },
    ],
    [
      "content_block_start",
      {
        index: 0,
        content_block: isTool
          ? { type: "tool_use", id: block.id, name: block.name, input: {} }
          : { type: "text", text: "" },
      },
    ],
    [
      "content_block_delta",
      {
        index: 0,
        delta: isTool
          ? { type: "input_json_delta", partial_json: JSON.stringify(block.input) }
          : { type: "text_delta", text: block.text },
      },
    ],
    ["content_block_stop", { index: 0 }],
    [
      "message_delta",
      { delta: { stop_reason: isTool ? "tool_use" : "end_turn" }, usage: { output_tokens: 0 } },
    ],
    ["message_stop", {}],
  ];
  return events
    .map(([type, data]) => `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`)
    .join("");
}

// The synthetic provider returns exactly the read-only product evidence exposed to the model.
// The constrained scenario carries prior visits and walking-provider measurements independently.
function search(scenario, measurements) {
  measurements.placeProviderCalls++;
  const constraints = scenario.constraints ?? {};
  let candidates = scenario.candidates;
  if (constraints.excludeVisitedYesterday) {
    measurements.footprintReads++;
    const visits = new Set(
      candidates.filter((record) => record.visitedYesterday).map((record) => record.id),
    );
    candidates = candidates.filter((record) => !visits.has(record.id));
  }
  if (constraints.maxWalkingSeconds !== undefined) {
    candidates = candidates.filter((record) => {
      measurements.routeProviderCalls++;
      return (
        Number.isFinite(record.walkingSeconds) &&
        record.walkingSeconds >= 0 &&
        record.walkingSeconds <= constraints.maxWalkingSeconds
      );
    });
  }
  return {
    provider: "fixture",
    origin_source: "authorized_location",
    found_count: scenario.candidates.length,
    eligible_count: candidates.length,
    footprint_coverage: scenario.coverage ?? null,
    actual_experience_records: candidates.map(({ id, name }) => ({ id, name })),
  };
}

function mcpResponse(request, scenario, tool, calls, readSearchReceipt) {
  let result;
  switch (request.method) {
    case "initialize":
      result = {
        protocolVersion: "2025-11-25",
        capabilities: { tools: {} },
        serverInfo: { name: "roamorrow-synthetic-search", version: "1.0" },
      };
      break;
    case "tools/list":
      result = {
        tools: [{ name: tool.name, description: tool.description, inputSchema: tool.parameters }],
      };
      break;
    case "tools/call":
      assert.equal(request.params.name, tool.name);
      assert.deepEqual(request.params.arguments, scenario.arguments);
      assert.equal(calls.length, 0);
      calls.push(tool.name);
      result = {
        content: [{ type: "text", text: JSON.stringify(readSearchReceipt()) }],
      };
      break;
    default:
      return {
        jsonrpc: "2.0",
        id: request.id,
        error: { code: -32601, message: "Method not found" },
      };
  }
  return { jsonrpc: "2.0", id: request.id, result };
}

function modelResponse(request, scenario, tool, modelCalls) {
  assert.equal(request.model, model);
  assert.deepEqual(
    request.tools.map((t) => t.name),
    [toolName],
  );
  assert.deepEqual(request.tools[0].input_schema, tool.parameters);
  assert.ok(request.stream);
  assert.ok(JSON.stringify(request.messages).includes(scenario.prompt));
  const callId = "synthetic_search_1";
  if (modelCalls === 1) {
    return encodeTurn(
      { type: "tool_use", name: toolName, id: callId, input: scenario.arguments },
      "first",
    );
  }
  assert.equal(modelCalls, 2);
  const result = request.messages.at(-1).content.find((block) => block.type === "tool_result");
  assert.equal(result.tool_use_id, callId);
  assert.ok(!result.is_error);
  const text =
    typeof result.content === "string"
      ? result.content
      : result.content.map((block) => block.text).join("");
  const receipt = JSON.parse(text);
  const candidateIds = receipt.actual_experience_records.map((record) => record.id);
  return encodeTurn(
    {
      type: "text",
      text: JSON.stringify({
        candidateIds,
        origin: receipt.origin_source,
        footprintCoverage: receipt.footprint_coverage ?? null,
      }),
    },
    "second",
  );
}

export async function runPairedScenario(scenario, tool, nativeReceipt) {
  const directory = await mkdtemp(join(tmpdir(), "roamorrow-x03-"));
  const token = randomBytes(24).toString("hex");
  const toolCalls = [];
  const measurements = { placeProviderCalls: 0, routeProviderCalls: 0, footprintReads: 0 };
  let modelCalls = 0;
  let routeError;
  let harness;
  const endpoint = createServer(async (request, reply) => {
    try {
      if (request.method !== "POST") return reply.writeHead(405).end();
      const isToolEndpoint =
        request.url === "/mcp" && request.headers.authorization === `Bearer ${token}`;
      const isModelEndpoint =
        request.url === "/v1/messages" && request.headers["x-api-key"] === token;
      if (!isToolEndpoint && !isModelEndpoint) return reply.writeHead(404).end();
      const chunks = [];
      let size = 0;
      for await (const chunk of request) {
        size += chunk.length;
        if (size > 256 * 1024) return reply.writeHead(413).end();
        chunks.push(chunk);
      }
      const body = JSON.parse(Buffer.concat(chunks).toString());
      if (isToolEndpoint) {
        if (body.id === undefined) return reply.writeHead(202).end();
        const data = mcpResponse(
          body,
          scenario,
          tool,
          toolCalls,
          () => nativeReceipt ?? search(scenario, measurements),
        );
        return reply
          .writeHead(200, { "Content-Type": "application/json" })
          .end(JSON.stringify(data));
      }
      const turn = modelResponse(body, scenario, tool, ++modelCalls);
      reply.writeHead(200, { "Content-Type": "text/event-stream" }).end(turn);
    } catch (error) {
      routeError = error;
      reply.writeHead(422).end();
    }
  });
  try {
    endpoint.listen(0, "127.0.0.1");
    await once(endpoint, "listening");
    const origin = `http://127.0.0.1:${endpoint.address().port}`;
    const profile = join(directory, "tools.json");
    await writeFile(
      profile,
      JSON.stringify([
        ...disabledMinimalProfilePlugins.map((id) => ({ id, disabled: true })),
        {
          id: "llm-deepseek",
          config: { baseURL: origin, apiKeyEnv: "DEEPSEEK_API_KEY", thinking: "disabled" },
        },
        {
          insert: [
            {
              id: "x03-search",
              name: "@deepseek-ai/dsh-mcp-client",
              config: {
                serverName: "roamorrow",
                transport: "streamable-http",
                url: origin + "/mcp",
                headers: { Authorization: `Bearer ${token}` },
                failOnStartupError: true,
                startupTimeoutMs: 4000,
                toolCallTimeoutMs: 4000,
                reconnect: { enabled: false },
              },
            },
          ],
        },
      ]),
      { mode: 0o600 },
    );
    harness = new DeepSeekHarness({
      profile: "sdk-minimal",
      patches: [profile],
      cwd: directory,
      dshHome: directory,
      processCwd: directory,
      provider: "deepseek-official",
      model,
      maxTokens: 200,
      initializeTimeoutMs: 45_000,
      requestTimeoutMs: 15_000,
      env: {
        PATH: "/usr/bin:/bin",
        TMPDIR: directory,
        DEEPSEEK_API_KEY: token,
        DSH_SYSTEM_PROMPT:
          "Use the supplied read-only search tool and return the grounded candidate IDs.",
      },
    });
    const start = performance.now();
    const result = await harness.run(scenario.prompt);
    if (routeError) throw routeError;
    const {
      candidateIds,
      origin: originSource,
      footprintCoverage,
    } = JSON.parse(result.finalResponse);
    const elapsedMs = Math.round(performance.now() - start);
    return {
      scenario: scenario.id,
      runtime: "dsh-mcp",
      toolEvidence: nativeReceipt ? "swift-enhanced-receipt-replay" : "synthetic-search-provider",
      candidateIds,
      modelCalls,
      toolCalls: toolCalls.length,
      toolNames: toolCalls,
      ...measurements,
      origin: originSource,
      footprintCoverage,
      completed: true,
      correct: JSON.stringify(candidateIds) === JSON.stringify(scenario.expectedIds),
      elapsedMs,
      firstCardMs: elapsedMs,
      firstCardBoundary: "SDK returned card IDs (cold launch included)",
      inputTokens: null,
      outputTokens: null,
      tokenReason: "scripted provider has no tokenizer",
      costUSD: 0,
    };
  } finally {
    try {
      await harness?.close();
    } finally {
      const closed = new Promise((resolve) => endpoint.close(resolve));
      endpoint.closeAllConnections();
      await closed;
      await rm(directory, { recursive: true, force: true });
    }
  }
}
