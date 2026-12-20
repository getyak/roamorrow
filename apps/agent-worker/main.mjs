import { lstat, mkdir, mkdtemp } from "node:fs/promises";
import { join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { createDshSelector } from "./dsh-selector.mjs";
import { createOpenAISelector } from "./openai-selector.mjs";
import { createSessionCleanup } from "./openai-session.mjs";
import { createOpenAIModel } from "./openai-model.mjs";
import { createCompanionBridge } from "./companion-runtime.mjs";
import { compatibleModel } from "./compatible-model.mjs";
import { createBriefServer } from "./server.mjs";

const host = process.env.ROAMORROW_BRIEF_WORKER_HOST ?? "127.0.0.1";
const port = Number(process.env.ROAMORROW_BRIEF_WORKER_PORT ?? "4368");
const provider = process.env.ROAMORROW_BRIEF_PROVIDER ?? "deepseek";
if (!Number.isInteger(port) || port < 1 || port > 65535) {
  throw new Error("Invalid worker port");
}
const compatible = compatibleModel({
  baseURL: process.env.ROAMORROW_MODEL_BASE_URL,
  model: process.env.ROAMORROW_MODEL_NAME,
  apiKey: process.env.OPENAI_API_KEY,
});
async function createSelector() {
  if (compatible) return compatible.select;
  if (provider === "openai") {
    return createOpenAISelector({ apiKey: process.env.OPENAI_API_KEY });
  }
  if (provider !== "deepseek") {
    throw new Error("ROAMORROW_BRIEF_PROVIDER must be deepseek or openai");
  }

  const configuredRoot = process.env.ROAMORROW_DSH_TEMP_ROOT;
  const root = configuredRoot
    ? resolve(configuredRoot)
    : await mkdtemp(join(tmpdir(), "roamorrow-dsh-brief-"));
  if (configuredRoot) {
    await mkdir(root, { recursive: true, mode: 0o700 });
    const info = await lstat(root);
    if (!info.isDirectory() || info.uid !== process.getuid?.() || (info.mode & 0o077) !== 0) {
      throw new Error("The configured attempt directory must be a private worker directory");
    }
  }
  return createDshSelector({ root, apiKey: process.env.DEEPSEEK_API_KEY });
}

const cleanup = createSessionCleanup();
const server = createBriefServer({
  token: process.env.ROAMORROW_BRIEF_PEER_TOKEN,
  select: await createSelector(),
  companion: createCompanionBridge({
    deepseek: process.env.DEEPSEEK_API_KEY,
    openai: process.env.OPENAI_API_KEY,
    compatible,
  }),
  complete: compatible
    ? compatible.complete
    : provider === "openai"
      ? createOpenAIModel({ apiKey: process.env.OPENAI_API_KEY, cleanup })
      : undefined,
});
server.listen(port, host);

function shutdown() {
  server.close(async () => {
    await cleanup.drain();
  });
}
process.once("SIGTERM", shutdown);
process.once("SIGINT", shutdown);
