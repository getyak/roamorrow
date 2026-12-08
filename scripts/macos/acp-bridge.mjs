import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  accessSync, constants, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync,
  statSync, writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { delimiter, dirname, isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import {
  authorized, createMcpConnection, finish, frameLimit, isRequestID, onlyKeys, readJSON, sendJSON,
} from "./acp-mcp.mjs";

const defaultPort = 47321;
const route = /^\/v1\/connections\/([0-9a-f-]{36})(?:\/(codex|pi|mcp))?$/;
const providers = { codex: ["codex-acp"], pi: ["openma-pi-acp", "pi-acp"] };

function isClientMessage(message, workspace) {
  if (message?.jsonrpc !== "2.0") return false;
  const { method, params, id, result, error } = message;
  const requestID = isRequestID(id);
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

function adapterEnvironment(provider, path) {
  const common = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL"];
  const variables = provider === "codex"
    ? ["CODEX_HOME", "CODEX_PATH", "CODEX_API_KEY", "OPENAI_API_KEY"]
    : [
      "PI_ACP_PI_COMMAND", "PI_ACP_PI_PACKAGE_DIR", "PI_ACP_MODEL", "PI_ACP_SESSION_DIR",
      "PI_CODING_AGENT_DIR",
      "DEEPSEEK_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY",
    ];
  const env = Object.fromEntries([...common, ...variables].flatMap((key) =>
    process.env[key] === undefined ? [] : [[key, process.env[key]]],
  ));
  env.PATH = path;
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

function pipeAdapter({ executable, provider, workspace, path, response, onClose, observe }) {
  const child = spawn(executable, [], {
    cwd: workspace,
    env: adapterEnvironment(provider, path),
    stdio: ["pipe", "pipe", "ignore"],
    detached: true,
  });
  let buffered = Buffer.alloc(0);
  let closed = false;
  const heartbeat = setInterval(() => {
    if (!response.writableNeedDrain) response.write("\n");
  }, 15_000);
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
      observe(data.subarray(start, end));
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

function openConnection({ agent, provider, workspace, path, response, port, mcpPath, onClose }) {
  let initializeID;
  let capabilities = {};
  let currentPrompt;
  const mcp = createMcpConnection({
    path: mcpPath,
    port,
    acceptsTools: () => currentPrompt?.acceptsTools === true,
    emit(frame, { allowBackpressure = false } = {}) {
      if (response.destroyed || response.writableEnded ||
          (response.writableNeedDrain && !allowBackpressure)) return false;
      response.write(JSON.stringify(frame) + "\n");
      return true;
    },
  });
  const adapter = pipeAdapter({
    executable: agent,
    provider,
    workspace,
    path,
    response,
    onClose() {
      mcp.close();
      onClose();
    },
    observe(frame) {
      if (initializeID === undefined && currentPrompt === undefined) return;
      let message;
      try {
        message = JSON.parse(frame);
      } catch {
        return;
      }
      if (message?.method !== undefined || !isRequestID(message?.id)) return;
      if (message.id === initializeID) {
        initializeID = undefined;
        capabilities = message.result?.agentCapabilities?.mcpCapabilities ?? {};
      }
      if (message.id === currentPrompt?.id) {
        currentPrompt = undefined;
        mcp.cancelCalls();
      }
    },
  });

  return {
    ...adapter,
    mcp,
    prepare(message, configuredServers) {
      switch (message.method) {
        case "initialize":
          initializeID = message.id;
          break;
        case "session/new": {
          if (currentPrompt) return 409;
          const servers = mcp.hasTools ? [mcp.descriptor, ...configuredServers] : configuredServers;
          const unsupported = servers.find(({ type }) =>
            (type === "http" || type === "sse") && capabilities[type] !== true);
          if (unsupported) {
            response.write(JSON.stringify({
              jsonrpc: "2.0",
              id: message.id,
              error: { code: -32603, message: `This agent does not support MCP ${unsupported.type.toUpperCase()} transport.` },
            }) + "\n");
            return;
          }
          mcp.lockCatalog();
          message.params.mcpServers = servers;
          break;
        }
        case "session/prompt":
          if (mcp.hasTools) {
            if (currentPrompt) return 409;
            currentPrompt = { id: message.id, sessionId: message.params.sessionId, acceptsTools: true };
          }
          break;
        case "session/cancel":
          if (currentPrompt?.sessionId === message.params.sessionId) {
            currentPrompt.acceptsTools = false;
            mcp.cancelCalls();
          }
          break;
        default:
          break;
      }
      return message;
    },
  };
}

export function createBridge({ workspace, agents, token, configuredServers = [], path = trustedPath() }) {
  const connections = new Map();
  const server = createServer((request, response) => {
    void handle(request, response).catch(() => {
      if (response.destroyed) return;
      if (!response.headersSent) finish(response, 500);
      else response.end();
    });
  });

  async function handle(request, response) {
    if (request.headers.origin !== undefined ||
        !/^(localhost|127\.0\.0\.1):\d+$/.test(request.headers.host ?? "")) return finish(response, 403);
    const match = route.exec(request.url);
    if (match?.[2] === "mcp") {
      const connection = connections.get(match[1]);
      if (!connection) return finish(response, 404);
      return connection.mcp.handle(request, response);
    }
    if (!authorized(request.headers.authorization, token)) return finish(response, 401);
    if (request.url === "/v1/agents") {
      if (request.method !== "GET") return finish(response, 405, { Allow: "GET" });
      return sendJSON(response, 200, { agents: Object.keys(providers).filter((key) => agents[key]) });
    }

    if (!match) return finish(response, 404);
    const [, id, provider] = match;
    const connection = connections.get(id);
    if (provider) {
      if (request.method !== "POST") return finish(response, 405, { Allow: "POST" });
      if (!agents[provider]) return finish(response, 404);
      if (connection) return finish(response, 409);
      if (connections.size >= 4) return finish(response, 503);
      const next = openConnection({
        agent: agents[provider],
        provider,
        workspace,
        path: path.join(delimiter),
        response,
        port: server.address().port,
        mcpPath: `/v1/connections/${id}/mcp`,
        onClose: () => connections.delete(id),
      });
      connections.set(id, next);
      return;
    }

    if (!connection) return finish(response, 404);
    if (request.method === "DELETE") {
      connection.close();
      return finish(response, 204);
    }
    if (request.method !== "POST") return finish(response, 405, { Allow: "POST, DELETE" });
    const body = await readJSON(request, response);
    if (!body || response.destroyed) return;
    if (connections.get(id) !== connection || !connection.child.stdin.writable) return finish(response, 404);
    const { message } = body;
    if (message?.jsonrpc === "2.0") {
      if (message.method === "roamorrow/configure_tools") {
        return finish(response, connection.mcp.configure(message));
      }
      if (message.method === "roamorrow/tool_result") {
        return finish(response, connection.mcp.complete(message));
      }
    }
    if (!isClientMessage(message, workspace)) return finish(response, 400);
    if (connection.child.stdin.writableNeedDrain) return finish(response, 503);
    const prepared = connection.prepare(message, configuredServers);
    if (typeof prepared === "number") return finish(response, prepared);
    if (prepared === undefined) return finish(response, 204);
    await new Promise((resolve, reject) => {
      connection.child.stdin.write(JSON.stringify(prepared) + "\n", (error) => error ? reject(error) : resolve());
    });
    return finish(response, 204);
  }

  return server;
}

function trustedOwner(info) {
  return info.uid === 0 || info.uid === process.getuid();
}

function isTrustedDirectory(directory) {
  try {
    for (let current = directory; ; current = dirname(current)) {
      const info = lstatSync(current);
      if (!trustedOwner(info)) return false;
      if (!info.isSymbolicLink()) {
        const stickyAncestor = current !== directory && (info.mode & 0o1000) !== 0;
        if (!info.isDirectory() || ((info.mode & 0o002) !== 0 && !stickyAncestor)) return false;
      }
      if (dirname(current) === current) return true;
    }
  } catch {
    return false;
  }
}

function trustedPath() {
  return (process.env.PATH ?? "/usr/bin:/bin").split(delimiter).filter((entry) => {
    if (!isAbsolute(entry)) return false;
    try {
      return isTrustedDirectory(entry) && isTrustedDirectory(realpathSync(entry));
    } catch {
      return false;
    }
  });
}

function validateExecutable(executable) {
  if (!isAbsolute(executable) || !statSync(executable).isFile()) return false;
  accessSync(executable, constants.X_OK);
  return true;
}

function discoverAdapter(path, names) {
  for (const name of names) {
    for (const directory of path) {
      const executable = join(directory, name);
      try {
        const resolved = realpathSync(executable);
        const info = statSync(resolved);
        if (validateExecutable(executable) && trustedOwner(lstatSync(executable)) &&
            trustedOwner(info) && (info.mode & 0o002) === 0 &&
            isTrustedDirectory(dirname(resolved))) return executable;
      } catch {
        // PATH may contain entries with no adapter by this name.
      }
    }
  }
}

function namedValues(values) {
  return Array.isArray(values) && values.every((item) => onlyKeys(item, ["name", "value"]) &&
    typeof item.name === "string" && item.name.length > 0 && typeof item.value === "string");
}

function validMcpServer(server) {
  if (server?.type === "http" || server?.type === "sse") {
    if (!onlyKeys(server, ["type", "name", "url", "headers"]) || typeof server.url !== "string" ||
        !namedValues(server.headers)) return false;
    try {
      const { protocol, username, password } = new URL(server.url);
      return (protocol === "http:" || protocol === "https:") && !username && !password;
    } catch {
      return false;
    }
  }
  return onlyKeys(server, ["type", "name", "command", "args", "env"]) &&
    (server.type === undefined || server.type === "stdio") &&
    typeof server.command === "string" && isAbsolute(server.command) &&
    Array.isArray(server.args) && server.args.every((arg) => typeof arg === "string") &&
    namedValues(server.env);
}

function loadMcpServers(configPath) {
  if (!configPath) return [];
  if (!isAbsolute(configPath)) throw new Error("--mcp-config must be an absolute path.");
  const info = statSync(configPath);
  if (!info.isFile() || info.size > frameLimit / 2) {
    throw new Error("--mcp-config must be a regular JSON file up to 512 KiB.");
  }
  let servers;
  try {
    servers = JSON.parse(readFileSync(configPath, "utf8"));
  } catch {
    throw new Error("--mcp-config must contain valid JSON.");
  }
  if (!Array.isArray(servers) || servers.length > 32 ||
      !servers.every((server) => validMcpServer(server) &&
        typeof server.name === "string" && server.name.length > 0 && server.name !== "roamorrow") ||
      new Set(servers.map((server) => server.name)).size !== servers.length) {
    throw new Error("--mcp-config must contain an array of unique ACP MCP descriptors. The name 'roamorrow' is reserved.");
  }
  return servers.map((server) => {
    if (server.type !== "stdio") return server;
    const { type, ...descriptor } = server;
    return descriptor;
  });
}

function writeRegistration(appSupport, registration) {
  const directory = join(appSupport, "Roamorrow ACP");
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const info = lstatSync(directory);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o022) !== 0) {
    throw new Error("Roamorrow ACP registration directory must be owned and writable only by the current user.");
  }
  const destination = join(directory, "bridge.json");
  const temporary = join(directory, `.bridge.${randomBytes(16).toString("hex")}.tmp`);
  writeFileSync(temporary, JSON.stringify(registration) + "\n", { mode: 0o600, flag: "wx" });
  try {
    renameSync(temporary, destination);
  } finally {
    rmSync(temporary, { force: true });
  }
}

function run() {
  const { values } = parseArgs({
    options: {
      workspace: { type: "string" },
      codex: { type: "string" },
      pi: { type: "string" },
      port: { type: "string" },
      "token-file": { type: "string" },
      "app-support": { type: "string" },
      "mcp-config": { type: "string" },
    },
  });
  if (!values.workspace || !isAbsolute(values.workspace)) {
    throw new Error("Usage: node acp-bridge.mjs --workspace /absolute/folder [--codex /absolute/codex-acp] [--pi /absolute/pi-acp] [--port 47321] [--app-support /absolute/folder] [--token-file /absolute/new-file] [--mcp-config /absolute/file.json]");
  }
  const workspace = realpathSync(values.workspace);
  if (!statSync(workspace).isDirectory()) throw new Error("Workspace must be a folder.");
  if (values.port !== undefined && (!/^\d+$/.test(values.port) || Number(values.port) > 65_535)) {
    throw new Error("--port must be an integer between 0 and 65535.");
  }
  const port = values.port === undefined ? defaultPort : Number(values.port);
  const path = trustedPath();
  const agents = {};
  for (const [provider, names] of Object.entries(providers)) {
    const executable = values[provider] ?? discoverAdapter(path, names);
    if (!executable) continue;
    if (!validateExecutable(executable)) {
      throw new Error(provider + " adapter must be an absolute path to an executable file.");
    }
    agents[provider] = executable;
  }

  const tokenFile = values["token-file"];
  const appSupport = values["app-support"];
  if (tokenFile !== undefined && !isAbsolute(tokenFile)) {
    throw new Error("--token-file must be an absolute path to a new file.");
  }
  if (appSupport !== undefined && !isAbsolute(appSupport)) {
    throw new Error("--app-support must be an absolute path.");
  }
  if (!appSupport && !tokenFile) {
    throw new Error("Pass --app-support for automatic registration or --token-file for a standalone client.");
  }
  const configuredServers = loadMcpServers(values["mcp-config"]);
  const token = randomBytes(32).toString("base64url");
  const bridge = createBridge({ workspace, agents, token, configuredServers, path });
  bridge.on("error", (error) => {
    console.error("Roamorrow ACP bridge failed to listen: " + error.code);
    process.exitCode = 1;
  });
  bridge.listen(port, "127.0.0.1", () => {
    const boundPort = bridge.address().port;
    try {
      if (tokenFile) writeFileSync(tokenFile, token + "\n", { mode: 0o600, flag: "wx" });
      if (appSupport) writeRegistration(appSupport, { port: boundPort, token, agents: Object.keys(agents) });
    } catch (error) {
      console.error(error.message);
      bridge.close();
      process.exitCode = 1;
      return;
    }
    console.error("Roamorrow ACP bridge listening on localhost:" + boundPort);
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
