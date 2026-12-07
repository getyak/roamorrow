import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp, readFile, realpath, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { createBridge } from "./acp-bridge.mjs";

function writeFixtureAdapter(path, source) {
  // Hosted CI can install Node under a directory the bridge deliberately
  // excludes from PATH. Run fixtures with the same interpreter as the tests.
  const quote = (value) => "'" + value.replaceAll("'", "'\"'\"'") + "'";
  return writeFile(path, `#!/bin/sh\nexec ${quote(process.execPath)} -e ${quote(source)} "$0"\n`, { mode: 0o700 });
}

test("authenticates localhost clients and carries ACP messages over stdio", async () => {
  const workspace = await realpath(await mkdtemp(join(tmpdir(), "roamorrow-acp-")));
  const executable = join(workspace, "fixture");
  await writeFixtureAdapter(
    executable,
    `const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const message = JSON.parse(line);
      console.log(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: {
        method: message.method, cwd: process.cwd(), profile: process.env.INITIAL_AGENT_MODE,
        mcpServers: message.params?.mcpServers
      }}));
    });`,
  );
  const token = "x".repeat(43);
  const bridge = createBridge({ workspace, agents: { codex: executable }, token });
  await new Promise((resolve) => bridge.listen(0, "127.0.0.1", resolve));
  const base = `http://127.0.0.1:${bridge.address().port}`;
  const connection = "/v1/connections/9ce85709-04e4-418f-92d7-b4984488359a";
  const headers = { Authorization: `Bearer ${token}` };
  const controller = new AbortController();
  try {
    assert.equal((await fetch(base + connection + "/codex", { method: "POST" })).status, 401);
    assert.equal(
      (await fetch(base + connection + "/codex", {
        method: "POST", headers: { ...headers, Origin: "http://localhost" },
      })).status,
      403,
    );
    assert.equal(
      (await fetch(base + connection + "/pi", { method: "POST", headers })).status,
      404,
    );
    const response = await fetch(base + connection + "/codex", {
      method: "POST", headers, signal: controller.signal,
    });
    assert.equal(response.status, 200);
    const lines = createInterface({ input: Readable.fromWeb(response.body) });
    const stream = lines[Symbol.asyncIterator]();
    assert.deepEqual(JSON.parse((await stream.next()).value), { workspace });

    const message = { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } };
    const send = (body) => fetch(base + connection, {
      method: "POST", headers: { ...headers, "Content-Type": "application/json" }, body,
    });
    assert.equal((await send("invalid")).status, 400);
    assert.equal((await send(JSON.stringify(message))).status, 204);
    assert.deepEqual(JSON.parse((await stream.next()).value), {
      jsonrpc: "2.0", id: 1, result: { method: "initialize", cwd: workspace, profile: "read-only" },
    });
    assert.equal((await send(JSON.stringify({
      jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: "/", mcpServers: [] },
    }))).status, 400);
    assert.equal((await send(JSON.stringify({
      jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: workspace, mcpServers: [], _meta: {} },
    }))).status, 400);
    assert.equal((await send(JSON.stringify({
      jsonrpc: "2.0", id: 2, method: "session/set_mode", params: { modeId: "agent-full-access" },
    }))).status, 400);
    assert.equal((await send(JSON.stringify({
      jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: workspace, mcpServers: [] },
    }))).status, 204);
    const session = JSON.parse((await stream.next()).value);
    assert.equal(session.result.method, "session/new");
    assert.deepEqual(session.result.mcpServers, []);
    assert.equal((await fetch(base + connection, { method: "DELETE", headers })).status, 204);
    assert.equal((await stream.next()).done, true);
    assert.equal((await send(JSON.stringify(message))).status, 404);
  } finally {
    controller.abort();
    bridge.closeAllConnections();
    await new Promise((resolve) => bridge.close(resolve));
    await rm(workspace, { recursive: true, force: true });
  }
});

const connectionPaths = [
  "/v1/connections/9ce85709-04e4-418f-92d7-b4984488359a",
  "/v1/connections/9ce85709-04e4-418f-92d7-b4984488359b",
];
const syntheticAdapter = `const path = require("node:path");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  let promptID;
  const reply = (id, result) => console.log(JSON.stringify({ jsonrpc: "2.0", id, result }));
  rl.on("line", (line) => {
    const { id, method, params } = JSON.parse(line);
    if (method === "initialize") {
      reply(id, {
        agentInfo: { name: path.basename(process.argv[1]) },
        agentCapabilities: { mcpCapabilities: { http: !path.basename(process.argv[1]).endsWith("legacy") } },
      });
    }
    if (method === "session/new") reply(id, { sessionId: "test-session", mcpServers: params.mcpServers });
    if (method === "session/prompt") promptID = id;
    if (method === "session/cancel") reply(promptID, { stopReason: "cancelled" });
  });`;

function authorization(token) {
  return { Authorization: `Bearer ${token}` };
}

function rpcRequest(id, method, params) {
  return { jsonrpc: "2.0", id, method, params };
}

function post(url, headers, payload, signal) {
  return fetch(url, {
    method: "POST",
    headers: { ...headers, "Content-Type": "application/json; charset=utf-8" },
    body: JSON.stringify(payload),
    signal,
  });
}

async function openClient(base, path, headers, controller, provider = "codex") {
  const response = await fetch(base + path + "/" + provider, {
    method: "POST", headers, signal: controller.signal,
  });
  assert.equal(response.status, 200);
  const lines = createInterface({ input: Readable.fromWeb(response.body) })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  const send = (payload) => post(base + path, headers, payload);
  const { workspace } = await next();
  assert.equal((await send(rpcRequest(1, "initialize", { protocolVersion: 1 }))).status, 204);
  const initialize = await next();
  return { workspace, initialize, next, send };
}

const catalog = [{ name: "place_detail", description: "Read a place", inputSchema: { type: "object" } }];
const configure = rpcRequest(undefined, "roamorrow/configure_tools", { tools: catalog });
const newSession = (workspace) => rpcRequest(2, "session/new", { cwd: workspace, mcpServers: [] });
const prompt = (id) => rpcRequest(id, "session/prompt", {
  sessionId: "test-session", prompt: [{ type: "text", text: "Show me a place." }],
});

test("serves the native app catalog and pairs MCP results with the current ACP turn", { timeout: 20_000 }, async (t) => {
  const workspace = await realpath(await mkdtemp(join(tmpdir(), "roamorrow-acp-mcp-")));
  const executable = join(workspace, "fixture");
  await writeFixtureAdapter(executable, syntheticAdapter);
  const token = "test-app-token";
  const headers = authorization(token);
  const bridge = createBridge({ workspace, agents: { codex: executable }, token });
  const controller = new AbortController();
  t.after(async () => {
    controller.abort();
    bridge.closeAllConnections();
    await new Promise((resolve) => bridge.close(resolve));
    await rm(workspace, { recursive: true, force: true });
  });
  await new Promise((resolve) => bridge.listen(0, "127.0.0.1", resolve));
  const base = `http://127.0.0.1:${bridge.address().port}`;
  assert.equal((await fetch(base + "/v1/agents")).status, 401);
  assert.deepEqual(await (await fetch(base + "/v1/agents", { headers })).json(), { agents: ["codex"] });
  const client = await openClient(base, connectionPaths[0], headers, controller);
  const other = await openClient(base, connectionPaths[1], headers, controller);
  assert.equal((await client.send(rpcRequest(2, "roamorrow/configure_tools", { tools: catalog }))).status, 400);
  assert.equal((await client.send(rpcRequest(undefined, "roamorrow/configure_tools", {
    tools: [...catalog, ...catalog],
  }))).status, 400);
  assert.equal((await client.send(configure)).status, 204);
  assert.equal((await other.send(configure)).status, 204);
  assert.equal((await client.send(newSession(workspace))).status, 204);
  assert.equal((await other.send(newSession(workspace))).status, 204);
  const [descriptor] = (await client.next()).result.mcpServers;
  const [otherDescriptor] = (await other.next()).result.mcpServers;
  assert.equal(descriptor.name, "roamorrow");
  assert.equal(descriptor.type, "http");
  assert.equal(descriptor.url, base + connectionPaths[0] + "/mcp");
  assert.equal(descriptor.headers[0].name, "Authorization");
  const mcpHeaders = {
    Authorization: descriptor.headers[0].value,
    Accept: "application/json, text/event-stream",
  };
  assert.ok(mcpHeaders.Authorization !== headers.Authorization);
  assert.ok(mcpHeaders.Authorization !== otherDescriptor.headers[0].value);
  assert.equal((await client.send(configure)).status, 409);
  assert.equal((await fetch(descriptor.url, { headers })).status, 401);
  assert.equal((await fetch(otherDescriptor.url, { headers: mcpHeaders })).status, 401);
  assert.equal((await fetch(descriptor.url, {
    headers: { ...mcpHeaders, Origin: "https://example.invalid" },
  })).status, 403);
  assert.equal((await fetch(descriptor.url, { headers: mcpHeaders })).status, 405);
  const mcp = (id, method, params) => post(descriptor.url, mcpHeaders, rpcRequest(id, method, params));
  const initialized = await mcp(1, "initialize", { protocolVersion: "2025-06-18" });
  assert.equal((await initialized.json()).result.protocolVersion, "2025-06-18");
  assert.equal((await mcp(undefined, "notifications/initialized")).status, 202);
  assert.deepEqual((await (await mcp(2, "ping")).json()).result, {});
  assert.deepEqual((await (await mcp(3, "tools/list")).json()).result, { tools: catalog });
  assert.equal((await (await mcp(4, "tools/call", { name: "other" })).json()).error.code, -32602);
  const details = { name: "place_detail", arguments: { placeId: "test-place" } };
  assert.equal((await (await mcp(5, "tools/call", details)).json()).result.isError, true);

  assert.equal((await client.send(prompt(10))).status, 204);
  assert.equal((await client.send(prompt(11))).status, 409);
  const result = mcp(6, "tools/call", details);
  const { mcpCall } = await client.next();
  assert.equal(typeof mcpCall.id, "string");
  assert.deepEqual({ name: mcpCall.name, arguments: mcpCall.arguments }, details);
  const completion = rpcRequest(undefined, "roamorrow/tool_result", {
    callId: mcpCall.id, result: "Roamorrow returned local place details.", isError: false,
  });
  assert.equal((await other.send(completion)).status, 404);
  assert.equal((await client.send(completion)).status, 204);
  assert.deepEqual((await (await result).json()).result, {
    content: [{ type: "text", text: "Roamorrow returned local place details." }],
    isError: false,
  });
  assert.equal((await client.send(completion)).status, 404);

  const toolSocket = new AbortController();
  const closedSocket = assert.rejects(post(
    descriptor.url, mcpHeaders, rpcRequest(6, "tools/call", details), toolSocket.signal,
  ), { name: "AbortError" });
  const disconnectedSocketCall = (await client.next()).mcpCall.id;
  toolSocket.abort();
  await closedSocket;
  assert.deepEqual(await client.next(), { mcpCancel: { id: disconnectedSocketCall } });

  const cancelledByMcp = mcp(7, "tools/call", details);
  const mcpCallToCancel = (await client.next()).mcpCall.id;
  assert.equal((await mcp(undefined, "notifications/cancelled", { requestId: 7 })).status, 202);
  assert.deepEqual(await client.next(), { mcpCancel: { id: mcpCallToCancel } });
  assert.equal((await (await cancelledByMcp).json()).result.isError, true);
  const cancelledByApp = mcp(8, "tools/call", details);
  const appCallToCancel = (await client.next()).mcpCall.id;
  assert.equal((await client.send(rpcRequest(undefined, "session/cancel", { sessionId: "test-session" }))).status, 204);
  assert.deepEqual(await client.next(), { mcpCancel: { id: appCallToCancel } });
  assert.equal((await (await cancelledByApp).json()).result.isError, true);
  assert.equal((await client.next()).result.stopReason, "cancelled");
  assert.equal((await (await mcp(9, "tools/call", details)).json()).result.isError, true);

  assert.equal((await client.send(prompt(12))).status, 204);
  const disconnected = mcp(11, "tools/call", details);
  const pendingCall = (await client.next()).mcpCall.id;
  assert.equal((await fetch(base + connectionPaths[0], { method: "DELETE", headers })).status, 204);
  assert.deepEqual(await client.next(), { mcpCancel: { id: pendingCall } });
  assert.equal((await (await disconnected).json()).result.isError, true);
  assert.equal((await fetch(descriptor.url, { headers: mcpHeaders })).status, 404);
});

test("discovers trusted executables and writes an automatic owner-only registration", { timeout: 20_000 }, async (t) => {
  const root = await realpath(await mkdtemp(join(tmpdir(), "roamorrow-acp-registration-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  const support = join(root, "Application Support");
  const trusted = join(root, "trusted");
  const untrusted = join(root, "untrusted");
  await mkdir(trusted);
  await mkdir(untrusted);
  await chmod(untrusted, 0o777);
  const untrustedAdapter = syntheticAdapter.replace("name: path.basename(process.argv[1])", 'name: "untrusted"');
  await writeFixtureAdapter(join(untrusted, "codex-acp"), untrustedAdapter);
  await writeFixtureAdapter(join(trusted, "codex-acp"), syntheticAdapter);
  await writeFixtureAdapter(join(trusted, "openma-pi-acp"), syntheticAdapter);
  await writeFixtureAdapter(join(trusted, "pi-acp"), syntheticAdapter);
  const mcpConfig = join(root, "mcp.json");
  const external = { name: "local_fixture", command: process.execPath, args: [], env: [] };
  await writeFile(mcpConfig, JSON.stringify([{ ...external, type: "stdio" }]), { mode: 0o600 });
  const child = spawn(process.execPath, [
    fileURLToPath(new URL("./acp-bridge.mjs", import.meta.url)),
    "--workspace", root, "--port", "0", "--app-support", support, "--mcp-config", mcpConfig,
  ], {
    env: {
      ...process.env,
      PATH: [untrusted, trusted, dirname(process.execPath), "/usr/bin", "/bin"].join(delimiter),
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const terminated = once(child, "close");
  const controller = new AbortController();
  t.after(async () => {
    controller.abort();
    child.kill("SIGTERM");
    await terminated;
  });
  let stdout = "";
  child.stdout.setEncoding("utf8").on("data", (chunk) => { stdout += chunk; });
  const stderr = createInterface({ input: child.stderr });
  const [line] = await Promise.race([
    once(stderr, "line"),
    terminated.then(() => { throw new Error("Bridge closed before registration"); }),
  ]);
  assert.match(line, /^Roamorrow ACP bridge listening on localhost:\d+$/);
  const registrationPath = join(support, "Roamorrow ACP", "bridge.json");
  assert.equal((await stat(registrationPath)).mode & 0o777, 0o600);
  const registration = JSON.parse(await readFile(registrationPath, "utf8"));
  assert.deepEqual(registration.agents, ["codex", "pi"]);
  assert.ok(registration.port > 0);
  assert.match(registration.token, /^[A-Za-z0-9_-]{43}$/);
  const base = `http://127.0.0.1:${registration.port}`;
  const headers = authorization(registration.token);
  assert.deepEqual(await (await fetch(base + "/v1/agents", { headers })).json(), {
    agents: registration.agents,
  });
  const client = await openClient(base, connectionPaths[0], headers, controller, "pi");
  assert.equal(client.initialize.result.agentInfo.name, "openma-pi-acp");
  const codex = await openClient(base, connectionPaths[1], headers, controller, "codex");
  assert.equal(codex.initialize.result.agentInfo.name, "codex-acp");
  assert.equal((await client.send(newSession(root))).status, 204);
  assert.deepEqual((await client.next()).result.mcpServers, [external]);
  assert.equal(stdout, "");
});
