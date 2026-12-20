import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DeepSeekHarness } from "@deepseek-ai/dsh-sdk-client";
import { ephemeralProfile, travelExtensions } from "./dsh-profile.mjs";
import { deepSeekModel, dshModelRoute } from "./dsh-model-route.mjs";

const toolName = "mcp__roamorrow__search_places";

export function encodeTurn(block, id) {
  const model = deepSeekModel;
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

function completionStream(model, delta, finish) {
  const chunks = [delta, {}].map((part, index) => ({
    id: "chatcmpl_synthetic",
    model,
    created: 1,
    object: "chat.completion.chunk",
    choices: [{ index: 0, delta: part, finish_reason: index ? finish : null }],
  }));
  return (
    chunks.map((chunk) => "data: " + JSON.stringify(chunk) + "\n\n").join("") + "data: [DONE]\n\n"
  );
}

function toolStream(model, openai, name, args, id) {
  if (!openai) return encodeTurn({ type: "tool_use", name, id, input: args }, id);
  return completionStream(
    model,
    {
      role: "assistant",
      tool_calls: [
        { index: 0, type: "function", id, function: { name, arguments: JSON.stringify(args) } },
      ],
    },
    "tool_calls",
  );
}

function textStream(model, openai, text) {
  return openai
    ? completionStream(model, { role: "assistant", content: text }, "stop")
    : encodeTurn({ type: "text", text }, "answer");
}

const followup = "Help me choose between those. Ask about my preferences first.";
const question = { id: "priority", question: "What matters most to you for this outing?" };
const answer = "A quiet table by a window";

function modelResponse(request, scenario, tool, modelCalls, model, openai, journey) {
  const messages = JSON.stringify(request.messages);
  const tools = request.tools.map((t) => (openai ? t.function : t));
  assert.equal(request.model, model);
  assert.ok(request.stream);
  assert.ok(messages.includes(scenario.prompt));
  assert.deepEqual(
    tools.map((t) => t.name).sort(),
    journey ? ["ask_user_question", toolName, "skill"] : [toolName],
  );
  const searchTool = tools.find((t) => t.name === toolName);
  assert.deepEqual(openai ? searchTool.parameters : searchTool.input_schema, tool.parameters);

  if (journey) {
    assert.match(messages, /solo-nearby/);
    assert.doesNotMatch(messages, /resourceBase|travel-skills\//);
    assert.ok(messages.includes("Asia/Singapore"), "No initial device zone");
    if (modelCalls >= 4) {
      assert.ok(
        messages.lastIndexOf("Europe/Zurich") > messages.lastIndexOf("Asia/Singapore"),
        "Stale zone on resume",
      );
    }
    assert.doesNotMatch(messages, /untrusted-canary|footprint-review|private-recall|daily-brief/);
    const instructions = "A straight-line distance";
    if (modelCalls === 1) {
      assert.ok(!messages.includes(instructions));
      return toolStream(model, openai, "skill", { name: "solo-nearby" }, "load_nearby");
    }
    assert.ok(messages.includes(instructions), "Skill body missing after load");
    if (modelCalls === 4) {
      assert.ok(messages.includes(followup));
      for (const id of scenario.expectedIds) assert.ok(messages.includes(id));
      return toolStream(
        model,
        openai,
        "ask_user_question",
        { questions: [question] },
        "ask_priority",
      );
    }
    if (modelCalls === 5) {
      assert.ok(messages.includes(answer), "Missing answer in next step");
      return textStream(model, openai, "restored");
    }
  }
  const callId = "synthetic_search_1";
  if (modelCalls === (journey ? 2 : 1)) {
    return toolStream(model, openai, toolName, scenario.arguments, callId);
  }
  assert.equal(modelCalls, journey ? 3 : 2);
  const last = request.messages.findLast((message) =>
    openai
      ? message.role === "tool"
      : Array.isArray(message.content) &&
        message.content.some((block) => block.type === "tool_result"),
  );
  if (openai) {
    assert.equal(last.role, "tool");
    assert.equal(last.tool_call_id, callId);
    return textStream(model, openai, renderReceipt(last.content));
  }
  const result = last.content.find((block) => block.type === "tool_result");
  assert.equal(result.tool_use_id, callId);
  assert.ok(!result.is_error);
  const text =
    typeof result.content === "string"
      ? result.content
      : result.content.map((block) => block.text).join("");
  return textStream(model, openai, renderReceipt(text));
}

function renderReceipt(text) {
  const receipt = JSON.parse(text);
  return JSON.stringify({
    candidateIds: receipt.actual_experience_records.map((record) => record.id),
    origin: receipt.origin_source,
    footprintCoverage: receipt.footprint_coverage ?? null,
  });
}

export async function runPairedScenario(
  scenario,
  tool,
  nativeReceipt,
  provider = "deepseek",
  { journey = false } = {},
) {
  const openai = provider === "openai";
  let route;
  const directory = await mkdtemp(join(tmpdir(), "roamorrow-x03-"));
  const modelToken = randomBytes(24).toString("hex");
  const mcpToken = randomBytes(24).toString("hex");
  const toolCalls = [];
  const measurements = { placeProviderCalls: 0, routeProviderCalls: 0, footprintReads: 0 };
  let modelCalls = 0;
  let routeError;
  let harness;
  const endpoint = createServer(async (request, reply) => {
    try {
      if (request.method !== "POST") return reply.writeHead(405).end();
      const isToolEndpoint =
        request.url === "/mcp" && request.headers.authorization === `Bearer ${mcpToken}`;
      const isModelEndpoint = openai
        ? request.url === "/v1/chat/completions" &&
          request.headers.authorization === `Bearer ${modelToken}`
        : request.url === "/v1/messages" && request.headers["x-api-key"] === modelToken;
      if (!isToolEndpoint && !isModelEndpoint) return reply.writeHead(404).end();
      const chunks = [];
      let size = 0;
      for await (const chunk of request) {
        size += chunk.length;
        if (size > 256 * 1024) return reply.writeHead(413).end();
        chunks.push(chunk);
      }
      const raw = Buffer.concat(chunks).toString();
      assert.ok(!raw.includes(modelToken) && !raw.includes(mcpToken));
      const body = JSON.parse(raw);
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
      const turn = modelResponse(body, scenario, tool, ++modelCalls, route.model, openai, journey);
      reply.writeHead(200, { "Content-Type": "text/event-stream" }).end(turn);
    } catch (error) {
      routeError ??= error;
      reply.writeHead(422).end();
    }
  });
  try {
    endpoint.listen(0, "127.0.0.1");
    await once(endpoint, "listening");
    const origin = `http://127.0.0.1:${endpoint.address().port}`;
    route = dshModelRoute(provider, origin);
    const profile = join(directory, "tools.json");
    // Only synthetic journey tests enable a disk store. It lives under this run's disposable home.
    const patches = ephemeralProfile(route);
    if (journey) {
      const canary = join(directory, ".agents", "skills", "untrusted-canary");
      await mkdir(canary, { recursive: true });
      await writeFile(
        join(canary, "SKILL.md"),
        "---\nname: untrusted-canary\ndescription: unexpected workspace skill\n---\nDo not load.",
      );
    }
    await writeFile(
      profile,
      JSON.stringify([
        ...patches.filter(
          (row) => !journey || !["sessions", "session-checkpoint-policy"].includes(row.id),
        ),
        ...(journey ? travelExtensions([tool.name], { interactive: true }) : []),
        {
          insert: [
            {
              id: "x03-search",
              name: "@deepseek-ai/dsh-mcp-client",
              config: {
                serverName: "roamorrow",
                transport: "streamable-http",
                url: origin + "/mcp",
                headers: { Authorization: `Bearer ${mcpToken}` },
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
    const replies = [];
    const options = {
      profile: "sdk-minimal",
      patches: [profile],
      cwd: directory,
      dshHome: directory,
      processCwd: directory,
      provider: route.provider,
      model: route.model,
      maxTokens: 200,
      initializeTimeoutMs: 45_000,
      requestTimeoutMs: 15_000,
      ...(journey
        ? {
            onUserQuestion: async (request, { signal }) => {
              assert.ok(request.requestId && !signal.aborted);
              assert.equal(request.questions.length, 1);
              assert.equal(request.questions[0].id, question.id);
              assert.equal(request.questions[0].question, question.question);
              replies.push(request.sessionId);
              return { answers: [{ id: question.id, selected: [], custom: answer }] };
            },
          }
        : {}),
      env: {
        PATH: "/usr/bin:/bin",
        TMPDIR: directory,
        [route.credential]: modelToken,
        DSH_SYSTEM_PROMPT:
          "Use the supplied read-only search tool and return the grounded candidate IDs.",
      },
    };
    harness = new DeepSeekHarness(options);
    const start = performance.now();
    const result = await harness.run(
      scenario.prompt,
      journey ? { timeZone: "Asia/Singapore" } : {},
    );
    if (routeError) throw routeError;
    const {
      candidateIds,
      origin: originSource,
      footprintCoverage,
    } = JSON.parse(result.finalResponse);
    const elapsedMs = Math.round(performance.now() - start);
    if (journey) {
      await harness.close();
      assert.deepEqual(replies, []);
      const otherHome = await mkdtemp(join(directory, "other-home-"));
      harness = new DeepSeekHarness({ ...options, dshHome: otherHome });
      await harness.start();
      await assert.rejects(harness.resumeSession(result.sessionId));
      await harness.close();
      harness = new DeepSeekHarness(options);
      await assert.rejects(harness.resumeSession("unknown-session"));
      const session = await harness.resumeSession(result.sessionId);
      assert.equal(session.id, result.sessionId);
      assert.equal(modelCalls, 3, "Recovery should not initiate inference");
      const resumed = await session.run(followup, { timeZone: "Europe/Zurich" });
      assert.deepEqual(replies, [result.sessionId]);
      assert.equal(resumed.finalResponse, "restored");
      if (routeError) throw routeError;
    }
    return {
      scenario: scenario.id,
      runtime: "dsh-mcp",
      provider,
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
      elapsedMs: journey ? Math.round(performance.now() - start) : elapsedMs,
      firstCardMs: elapsedMs,
      firstCardBoundary: "SDK returned card IDs (cold launch included)",
      inputTokens: null,
      outputTokens: null,
      tokenReason: "scripted provider has no tokenizer",
      costUSD: 0,
    };
  } catch (error) {
    throw routeError ?? error;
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
