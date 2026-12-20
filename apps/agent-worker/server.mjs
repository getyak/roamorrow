import { timingSafeEqual } from "node:crypto";
import { createServer } from "node:http";

const briefingPath = "/v1/brief-suggestions";
const modelPath = "/v1/model/completions";
const limit = 32 * 1024;
// Only the private peer can submit batches of authenticated itinerary text.
// Device chat is independently bounded to 192 KiB by the public API.
const modelLimit = 6 * 1024 * 1024;

class RequestError extends Error {
  constructor(status, code) {
    super(code);
    this.status = status;
  }
}

function rejectInput() {
  throw new RequestError(400, "invalid_brief");
}

function object(value, allowed) {
  if (
    value === null ||
    typeof value !== "object" ||
    Array.isArray(value) ||
    Object.keys(value).some((key) => !allowed.includes(key))
  ) {
    rejectInput();
  }
  return value;
}

function boundedText(value, max, optional = false) {
  if (value === undefined && optional) return "";
  if (typeof value !== "string" || value.length > max || /[\u0000-\u001f\u007f]/u.test(value)) {
    rejectInput();
  }
  return value.trim();
}

function date(value) {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}$/u.test(value)) {
    rejectInput();
  }
  const time = new Date(value + "T00:00:00.000Z");
  if (Number.isNaN(time.getTime()) || time.toISOString().slice(0, 10) !== value) {
    rejectInput();
  }
}

function parseBrief(body) {
  object(body, [
    "localDate",
    "timeZone",
    "destination",
    "footprintCoverage",
    "visitCount",
    "cafes",
  ]);
  date(body.localDate);
  const timeZone = boundedText(body.timeZone, 96);
  try {
    new Intl.DateTimeFormat("en", { timeZone });
  } catch {
    rejectInput();
  }
  const destination = boundedText(body.destination, 160);
  const { localDate, footprintCoverage, visitCount } = body;
  if (
    !destination ||
    !["complete", "partial", "unknown", "not_requested", "unavailable"].includes(
      footprintCoverage,
    ) ||
    !Number.isSafeInteger(visitCount) ||
    visitCount < 0 ||
    !Array.isArray(body.cafes) ||
    body.cafes.length < 1 ||
    body.cafes.length > 8
  ) {
    rejectInput();
  }
  const ids = [];
  const cafes = body.cafes.map((entry, index) => {
    const cafe = object(entry, ["id", "name", "address", "mapsURL", "source", "attributionURL"]);
    const id = boundedText(cafe.id, 256);
    const name = boundedText(cafe.name, 160);
    const source = boundedText(cafe.source, 100);
    const address = boundedText(cafe.address, 256, true);
    boundedText(cafe.mapsURL, 1024, true);
    boundedText(cafe.attributionURL, 1024, true);
    if (!id || id !== cafe.id || !name || !source || ids.includes(id)) rejectInput();
    ids.push(id);
    return { pick: index + 1, name, address };
  });
  return {
    ids,
    modelInput: { localDate, timeZone, destination, footprintCoverage, visitCount, cafes },
  };
}

function selectedCafe(raw, ids) {
  if (typeof raw !== "string" || raw.length > 512) {
    throw new RequestError(502, "invalid_suggestions");
  }
  let result;
  try {
    result = JSON.parse(raw);
  } catch {
    throw new RequestError(502, "invalid_suggestions");
  }
  const pick = result?.pick;
  if (
    !Number.isInteger(pick) ||
    Object.keys(result).length !== 1 ||
    pick < 1 ||
    pick > ids.length
  ) {
    throw new RequestError(502, "invalid_suggestions");
  }
  return ids[pick - 1];
}

async function readBody(request, maximum = limit) {
  if (!/^application\/json(?:\s*;|$)/iu.test(request.headers["content-type"] ?? "")) {
    throw new RequestError(415, "unsupported_content_type");
  }
  if (Number(request.headers["content-length"]) > maximum) {
    throw new RequestError(413, "brief_too_large");
  }
  const chunks = [];
  let size = 0;
  for await (const chunk of request.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > maximum) throw new RequestError(413, "brief_too_large");
    chunks.push(chunk);
  }
  try {
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
  } catch {
    rejectInput();
  }
}

function json(response, status, value) {
  response.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    Connection: "close",
  });
  response.end(JSON.stringify(value));
}

export function createBriefServer({ token, select, complete, companion, timeoutMs = 25_000 }) {
  if (typeof token !== "string" || token.length < 32 || /\s/u.test(token)) {
    throw new Error("Worker requires a private peer bearer token");
  }
  const expected = Buffer.from("Bearer " + token);
  let activeBriefs = 0;
  let activeModelTurns = 0;
  return createServer(
    { requestTimeout: 10_000, headersTimeout: 5_000, connectionsCheckingInterval: 500 },
    async (request, response) => {
      const isModel = request.url === modelPath && typeof complete === "function";
      const isRun = !!companion && request.url === "/v1/companion/run";
      const isReceipt = !!companion && request.url === "/v1/companion/receipt";
      if (request.url !== briefingPath && !isModel && !isRun && !isReceipt)
        return json(response, 404, { error: "not_found" });
      const presented = Buffer.from(request.headers.authorization ?? "");
      if (presented.length !== expected.length || !timingSafeEqual(presented, expected)) {
        return json(response, 401, { error: "unauthorized" });
      }
      if (request.method !== "POST") {
        response.setHeader("Allow", "POST");
        return json(response, 405, { error: "method_not_allowed" });
      }
      if (isReceipt) {
        try {
          const ok = companion.complete(await readBody(request, modelLimit));
          return json(response, ok ? 200 : 409, { ok });
        } catch {
          return json(response, 400, { error: "invalid_receipt" });
        }
      }
      if (isModel || isRun ? activeModelTurns >= 4 : activeBriefs >= 2) {
        return json(response, 503, { error: "worker_busy" });
      }
      if (isModel || isRun) activeModelTurns++;
      else activeBriefs++;
      const disconnect = new AbortController();
      const signal =
        isModel || isRun
          ? disconnect.signal
          : AbortSignal.any([AbortSignal.timeout(timeoutMs), disconnect.signal]);
      response.once("close", () => disconnect.abort());
      try {
        if (isRun) {
          const input = await readBody(request, 16 * 1024 * 1024);
          response.writeHead(200, {
            "Content-Type": "application/x-ndjson",
            "Cache-Control": "no-store",
            Connection: "close",
          });
          const send = (event) => response.write(JSON.stringify(event) + "\n");
          send({ type: "running" });
          const heartbeat = setInterval(() => send({ type: "running" }), 15000);
          try {
            await companion.run(input, send, signal);
          } catch {
            if (!signal.aborted) send({ type: "error" });
          } finally {
            clearInterval(heartbeat);
            disconnect.abort();
            response.end();
          }
          return;
        }
        if (isModel) {
          const input = await readBody(request, modelLimit);
          signal.throwIfAborted();
          const output = await complete(input, signal);
          signal.throwIfAborted();
          return json(response, 200, output);
        }
        const { ids, modelInput } = parseBrief(await readBody(request));
        signal.throwIfAborted();
        const raw = await select(modelInput, signal);
        signal.throwIfAborted();
        return json(response, 200, { cafeId: selectedCafe(raw, ids) });
      } catch (error) {
        if (response.destroyed) return;
        if (signal.aborted) return json(response, 504, { error: "worker_timeout" });
        if (error instanceof RequestError) {
          return json(response, error.status, { error: error.message });
        }
        return json(response, 502, { error: "model_unavailable" });
      } finally {
        if (isModel || isRun) activeModelTurns--;
        else activeBriefs--;
      }
    },
  );
}
