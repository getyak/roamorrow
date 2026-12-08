import { randomBytes, randomUUID, timingSafeEqual } from "node:crypto";

export const frameLimit = 1024 * 1024;
const maxToolArguments = 64 * 1024;
const maxToolResult = 256 * 1024;
const maxPendingCalls = 8;
const callTimeoutMs = 30_000;
const protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"];
const toolName = /^[A-Za-z0-9_.-]{1,128}$/;

export function isObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function isRequestID(value) {
  return typeof value === "string" || Number.isSafeInteger(value);
}

export function onlyKeys(object, keys) {
  return isObject(object) && Object.keys(object).every((key) => keys.includes(key));
}

export function authorized(header, token) {
  const expected = Buffer.from("Bearer " + token);
  const actual = Buffer.from(header ?? "");
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

export function sendJSON(response, status, value) {
  response.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
  }).end(JSON.stringify(value));
}

export function finish(response, status, headers = {}) {
  response.writeHead(status, { "Cache-Control": "no-store", ...headers }).end();
}

export async function readJSON(request, response) {
  const contentType = request.headers["content-type"]?.split(";", 1)[0].trim().toLowerCase();
  if (contentType !== "application/json") {
    finish(response, 415);
    return;
  }
  if (Number(request.headers["content-length"]) > frameLimit) {
    finish(response, 413, { Connection: "close" });
    return;
  }

  const chunks = [];
  let size = 0;
  for await (const chunk of request.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > frameLimit) {
      finish(response, 413, { Connection: "close" });
      return;
    }
    chunks.push(chunk);
  }
  try {
    // Wrapper distinguishes a parsed null from a response already sent.
    return { message: JSON.parse(Buffer.concat(chunks)) };
  } catch {
    finish(response, 400);
  }
}

function isCatalog(tools) {
  return Array.isArray(tools) && tools.length <= 32 &&
    tools.every((tool) => onlyKeys(tool, ["name", "description", "inputSchema"]) &&
      typeof tool.name === "string" && toolName.test(tool.name) &&
      typeof tool.description === "string" && Buffer.byteLength(tool.description) <= 2048 &&
      isObject(tool.inputSchema) && tool.inputSchema.type === "object" &&
      Buffer.byteLength(JSON.stringify(tool.inputSchema)) <= 16_384) &&
    new Set(tools.map((tool) => tool.name)).size === tools.length;
}

export function createMcpConnection({ path, port, emit, acceptsTools }) {
  const token = randomBytes(32).toString("base64url");
  const pending = new Map();
  let tools = [];
  let locked = false;
  let closed = false;

  return {
    descriptor: {
      type: "http",
      name: "roamorrow",
      url: `http://127.0.0.1:${port}${path}`,
      headers: [{ name: "Authorization", value: "Bearer " + token }],
    },
    get hasTools() {
      return tools.length > 0;
    },
    lockCatalog() {
      locked = true;
    },
    configure(message) {
      if (message.id !== undefined || !onlyKeys(message, ["jsonrpc", "method", "params"]) ||
          !onlyKeys(message.params, ["tools"]) || !isCatalog(message.params.tools)) return 400;
      if (locked) return 409;
      tools = message.params.tools;
      return 204;
    },
    async handle(request, response) {
      if (!authorized(request.headers.authorization, token)) return finish(response, 401);
      if (!locked || closed || tools.length === 0) return finish(response, 404);
      if (request.method !== "POST") return finish(response, 405, { Allow: "POST" });
      const body = await readJSON(request, response);
      if (!body || response.destroyed) return;
      if (closed) return finish(response, 404);
      const { message } = body;
      if (!isObject(message) || message.jsonrpc !== "2.0" || typeof message.method !== "string" ||
          (message.id !== undefined && !isRequestID(message.id))) {
        return sendJSON(response, 400, {
          jsonrpc: "2.0",
          id: null,
          error: { code: -32600, message: "Invalid Request" },
        });
      }
      const { id, method, params } = message;
      if (id === undefined) {
        if (method === "notifications/cancelled" && isRequestID(params?.requestId)) {
          for (const call of pending.values()) {
            if (call.requestID === params.requestId) call.cancel("Tool call cancelled.");
          }
        }
        return finish(response, 202);
      }
      const result = (value) => sendJSON(response, 200, { jsonrpc: "2.0", id, result: value });
      const error = (code, text, status = 200, data) => sendJSON(response, status, {
        jsonrpc: "2.0", id, error: { code, message: text, data },
      });
      const version = request.headers["mcp-protocol-version"];
      if (version !== undefined && !protocolVersions.includes(version)) {
        return error(-32022, "Unsupported protocol version", 400, {
          supported: protocolVersions, requested: version,
        });
      }
      switch (method) {
        case "initialize":
          if (typeof params?.protocolVersion !== "string") return error(-32602, "Invalid protocol version");
          return result({
            protocolVersion: protocolVersions.includes(params.protocolVersion)
              ? params.protocolVersion : protocolVersions[0],
            capabilities: { tools: {} },
            serverInfo: { name: "Roamorrow", version: "1.0.0" },
          });
        case "ping":
          return result({});
        case "tools/list":
          return result({ tools });
        case "tools/call": {
          const { name, arguments: args = {} } = params ?? {};
          if (!tools.some((tool) => tool.name === name)) return error(-32602, "Unknown Roamorrow tool");
          if (!isObject(args) || Buffer.byteLength(JSON.stringify(args)) > maxToolArguments) {
            return error(-32602, "Tool arguments must be a JSON object within the size limit");
          }
          const output = await callTool(id, name, args, response);
          if (!response.destroyed) return result(output);
          return;
        }
        default:
          return error(-32601, "Method not found");
      }
    },
    complete(message) {
      const { params } = message;
      if (message.id !== undefined || !onlyKeys(message, ["jsonrpc", "method", "params"]) ||
          !onlyKeys(params, ["callId", "result", "isError"]) ||
          typeof params.callId !== "string" || typeof params.result !== "string" ||
          typeof params.isError !== "boolean" || Buffer.byteLength(params.result) > maxToolResult) return 400;
      const call = pending.get(params.callId);
      if (!call) return 404;
      call.complete(params.result, params.isError);
      return 204;
    },
    cancelCalls() {
      cancelCalls("Tool call cancelled.");
    },
    close() {
      closed = true;
      cancelCalls("Roamorrow connection closed.");
    },
  };

  function cancelCalls(reason) {
    for (const call of pending.values()) call.cancel(reason);
  }

  function callTool(requestID, name, args, response) {
    if (!acceptsTools()) return toolResult("No Roamorrow prompt is active.", true);
    if (pending.size >= maxPendingCalls) return toolResult("Too many Roamorrow tool calls.", true);
    if ([...pending.values()].some((call) => call.requestID === requestID)) {
      return toolResult("This Roamorrow tool request is already active.", true);
    }

    const id = randomUUID();
    return new Promise((resolve) => {
      let emitted = false;
      const complete = (text, isError) => {
        if (!pending.delete(id)) return false;
        clearTimeout(timer);
        response.off("close", onClose);
        resolve(toolResult(text, isError));
        return true;
      };
      const cancel = (text) => {
        if (complete(text, true) && emitted) emit({ mcpCancel: { id } }, { allowBackpressure: true });
      };
      const onClose = () => cancel("Tool request closed.");
      const timer = setTimeout(() => cancel("Roamorrow tool call timed out."), callTimeoutMs);
      timer.unref();
      response.once("close", onClose);
      pending.set(id, { requestID, complete, cancel });
      emitted = emit({ mcpCall: { id, name, arguments: args } });
      if (!emitted) complete("Roamorrow tool stream is unavailable.", true);
    });
  }
}

function toolResult(text, isError) {
  return { content: [{ type: "text", text }], isError };
}
