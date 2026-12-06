import { spawn } from "node:child_process";
import { randomBytes, timingSafeEqual } from "node:crypto";
import { accessSync, constants, realpathSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { isAbsolute } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const port = 47321;
const frameLimit = 1024 * 1024;
const route = /^\/v1\/connections\/([0-9a-f-]{36})(?:\/(codex|pi))?$/;

function authorized(header, token) {
  const expected = Buffer.from("Bearer " + token);
  const actual = Buffer.from(header ?? "");
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

function onlyKeys(object, keys) {
  return object !== null && typeof object === "object" && !Array.isArray(object) &&
    Object.keys(object).every((key) => keys.includes(key));
}

function isClientMessage(message, workspace) {
  if (message?.jsonrpc !== "2.0") return false;
  const { method, params, id, result, error } = message;
  const requestID = typeof id === "string" || Number.isSafeInteger(id);
  if (method === undefined) {
    if (!requestID || !onlyKeys(message, ["jsonrpc", "id", "result", "error"])) return false;
    if (error) return result === undefined && error.code === -32601;
    const outcome = result?.outcome;
    return onlyKeys(result, ["outcome"]) && onlyKeys(outcome, ["outcome", "optionId"]) &&
      (outcome.outcome === "selected" && typeof outcome.optionId === "string" ||
        outcome.outcome === "cancelled" && outcome.optionId === undefined);
  }
  if (!onlyKeys(message, ["jsonrpc", "id", "method", "params"])) return false;
  if (method === "session/cancel") {
    return id === undefined && onlyKeys(params, ["sessionId"]) && typeof params.sessionId === "string";
  }
  if (!requestID) return false;
  switch (method) {
    case "initialize":
      return onlyKeys(params, ["protocolVersion", "clientCapabilities", "clientInfo"]) &&
        params.protocolVersion === 1 &&
        (params.clientCapabilities === undefined || onlyKeys(params.clientCapabilities, [])) &&
        (params.clientInfo === undefined || onlyKeys(params.clientInfo, ["name", "title", "version"]));
    case "session/new":
      return onlyKeys(params, ["cwd", "mcpServers"]) && params.cwd === workspace &&
        Array.isArray(params.mcpServers) && params.mcpServers.length === 0;
    case "session/prompt": {
      if (!onlyKeys(params, ["sessionId", "prompt"]) || typeof params.sessionId !== "string" ||
          !Array.isArray(params.prompt) || params.prompt.length !== 1) return false;
      const [part] = params.prompt;
      return onlyKeys(part, ["type", "text"]) && part.type === "text" && typeof part.text === "string" &&
        Buffer.byteLength(part.text) <= 32_768;
    }
    default:
      return false;
  }
}

function adapterEnvironment(provider) {
  const common = ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "LC_ALL"];
  const variables = provider === "codex"
    ? ["CODEX_HOME", "CODEX_PATH", "CODEX_API_KEY", "OPENAI_API_KEY"]
    : ["PI_ACP_PI_COMMAND", "PI_CODING_AGENT_DIR", "DEEPSEEK_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY"];
  const env = Object.fromEntries([...common, ...variables].flatMap((key) =>
    process.env[key] === undefined ? [] : [[key, process.env[key]]],
  ));
  if (provider === "codex") env.INITIAL_AGENT_MODE = "read-only";
  return env;
}

function signalGroup(child, signal) {
  if (!child.pid) return;
  try {
    process.kill(-child.pid, signal);
  } catch (error) {
    if (error.code !== "ESRCH") throw error;
  }
}

function pipeAdapter(executable, provider, workspace, response, onClose) {
  const child = spawn(executable, [], {
    cwd: workspace,
    env: adapterEnvironment(provider),
    stdio: ["pipe", "pipe", "ignore"],
    detached: true,
  });
  let buffered = Buffer.alloc(0);
  let closed = false;
  const heartbeat = setInterval(() => response.write("\n"), 15_000);
  const close = (reason) => {
    if (closed) return;
    closed = true;
    clearInterval(heartbeat);
    onClose();
    child.stdin.destroy();
    signalGroup(child, "SIGTERM");
    // Adapters can start their own engine and tools in the same process group.
    setTimeout(() => signalGroup(child, "SIGKILL"), 1500).unref();
    if (!response.destroyed) {
      response.end(reason ? JSON.stringify({ bridgeError: reason }) + "\n" : undefined);
    }
  };

  response.writeHead(200, {
    "Content-Type": "application/x-ndjson; charset=utf-8",
    "Cache-Control": "no-store",
  });
  response.write(JSON.stringify({ workspace }) + "\n");
  response.on("close", closeWithoutReason);
  child.on("error", () => close("adapterUnavailable"));
  child.on("close", () => close("adapterExited"));
  child.stdin.on("error", () => close("adapterExited"));
  child.stdout.on("error", () => close("adapterExited"));
  child.stdout.on("data", (chunk) => {
    const data = Buffer.concat([buffered, chunk]);
    let start = 0;
    for (let end = data.indexOf(10); end >= 0; end = data.indexOf(10, start)) {
      if (end - start > frameLimit) return close("invalidOutput");
      if (!response.write(data.subarray(start, end + 1))) child.stdout.pause();
      start = end + 1;
    }
    buffered = data.subarray(start);
    if (buffered.length > frameLimit) close("invalidOutput");
  });
  response.on("drain", () => child.stdout.resume());
  return { child, close };

  function closeWithoutReason() {
    close();
  }
}

export function createBridge({ workspace, agents, token }) {
  const connections = new Map();
  const server = createServer((request, response) => {
    void handle(request, response).catch(() => {
      if (!response.headersSent) response.writeHead(500);
      response.end();
    });
  });

  async function handle(request, response) {
    const finish = (status) => response.writeHead(status, { "Cache-Control": "no-store" }).end();
    if (request.headers.origin !== undefined ||
        !/^(localhost|127\.0\.0\.1):\d+$/.test(request.headers.host ?? "")) return finish(403);
    if (!authorized(request.headers.authorization, token)) return finish(401);

    const match = route.exec(request.url);
    if (!match) return finish(404);
    const [, id, provider] = match;
    const connection = connections.get(id);
    if (provider) {
      if (request.method !== "POST") return finish(405);
      if (!agents[provider]) return finish(404);
      if (connection) return finish(409);
      if (connections.size >= 4) return finish(503);
      const adapter = pipeAdapter(agents[provider], provider, workspace, response, () => connections.delete(id));
      connections.set(id, adapter);
      return;
    }

    if (!connection) return finish(404);
    if (request.method === "DELETE") {
      connection.close();
      return finish(204);
    }
    if (request.method !== "POST") return finish(405);
    if (request.headers["content-type"] !== "application/json") return finish(415);
    if (Number(request.headers["content-length"]) > frameLimit) return finish(413);

    const chunks = [];
    let size = 0;
    for await (const chunk of request) {
      size += chunk.length;
      if (size > frameLimit) {
        finish(413);
        return;
      }
      chunks.push(chunk);
    }
    let message;
    try {
      message = JSON.parse(Buffer.concat(chunks));
    } catch {
      return finish(400);
    }
    if (!isClientMessage(message, workspace)) return finish(400);
    if (connections.get(id) !== connection || !connection.child.stdin.writable) return finish(404);
    if (connection.child.stdin.writableNeedDrain) return finish(503);
    await new Promise((resolve, reject) => {
      connection.child.stdin.write(JSON.stringify(message) + "\n", (error) => error ? reject(error) : resolve());
    });
    return finish(204);
  }

  return server;
}

function run() {
  const { values } = parseArgs({
    options: {
      workspace: { type: "string" },
      codex: { type: "string" },
      pi: { type: "string" },
      "token-file": { type: "string" },
    },
  });
  if (!values.workspace || !isAbsolute(values.workspace) || (!values.codex && !values.pi)) {
    throw new Error("Usage: node acp-bridge.mjs --workspace /absolute/folder [--codex /absolute/codex-acp] [--pi /absolute/pi-acp] [--token-file /absolute/new-file]");
  }
  const workspace = realpathSync(values.workspace);
  if (!statSync(workspace).isDirectory()) throw new Error("Workspace must be a folder.");
  const agents = {};
  for (const provider of ["codex", "pi"]) {
    const executable = values[provider];
    if (!executable) continue;
    if (!isAbsolute(executable) || !statSync(executable).isFile()) {
      throw new Error(provider + " adapter must be an absolute path to an executable file.");
    }
    accessSync(executable, constants.X_OK);
    agents[provider] = executable;
  }

  const tokenFile = values["token-file"];
  if (tokenFile ? !isAbsolute(tokenFile) : !process.stdout.isTTY) {
    throw new Error("Use an interactive terminal or pass --token-file with an absolute path to a new file.");
  }
  const token = randomBytes(32).toString("base64url");
  const bridge = createBridge({ workspace, agents, token });
  bridge.listen(port, "127.0.0.1", () => {
    try {
      if (tokenFile) writeFileSync(tokenFile, token + "\n", { mode: 0o600, flag: "wx" });
      else console.log("Roamorrow connection code: " + token);
    } catch (error) {
      console.error(error.message);
      bridge.close();
      process.exitCode = 1;
      return;
    }
    console.error("Roamorrow ACP bridge listening on localhost:" + port);
  });
  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.once(signal, () => {
      bridge.close();
      bridge.closeAllConnections();
      // Keep the process alive while adapter groups finish shutting down.
      setTimeout(() => {}, 1600);
    });
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    run();
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
