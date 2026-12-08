import assert from "node:assert/strict";
import { mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import test from "node:test";
import { createBridge } from "./acp-bridge.mjs";

test("authenticates localhost clients and carries ACP messages over stdio", async () => {
  const workspace = await realpath(await mkdtemp(join(tmpdir(), "roamorrow-acp-")));
  const executable = join(workspace, "fixture");
  await writeFile(
    executable,
    `#!/usr/bin/env node
    const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const message = JSON.parse(line);
      console.log(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: {
        method: message.method, cwd: process.cwd(), profile: process.env.INITIAL_AGENT_MODE
      }}));
    });`,
    { mode: 0o700 },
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
    assert.equal(JSON.parse((await stream.next()).value).result.method, "session/new");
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
