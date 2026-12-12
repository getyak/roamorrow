import * as Sentry from "@sentry/node";
import { privateSentryDataCollection, scrubPII, scrubSentrySpan } from "./lib/sentry.js";

// Instrument Sentry before any other import so all modules are patched.
// If SENTRY_DSN is absent, skip silently — never throw.
if (process.env.SENTRY_DSN) {
  Sentry.init({
    dsn: process.env.SENTRY_DSN,
    tracesSampleRate: 0.1,
    environment: process.env.NODE_ENV ?? "development",
    dataCollection: privateSentryDataCollection,
    beforeSend: scrubPII,
    beforeSendSpan: scrubSentrySpan,
  });
}

import { Telegraf } from "telegraf";
import OpenAI from "openai";
import { toFile } from "openai/uploads";
import { rankExperiences } from "@solo-compass/ai";
import { registerGuide } from "./conversation.js";
import { track } from "./lib/analytics.js";
import { captureException } from "./lib/sentry.js";

// ─── Config ────────────────────────────────────────────────────────────────────

const TELEGRAM_BOT_TOKEN = process.env.TELEGRAM_BOT_TOKEN;
const OPENAI_API_KEY = process.env.OPENAI_API_KEY;
const WEBHOOK_URL = process.env.WEBHOOK_URL;

if (!TELEGRAM_BOT_TOKEN) {
  console.error("Missing TELEGRAM_BOT_TOKEN");
  process.exit(1);
}
if (!OPENAI_API_KEY) {
  console.error("Missing OPENAI_API_KEY");
  process.exit(1);
}
if (!process.env.DEEPSEEK_API_KEY) {
  console.error("Missing DEEPSEEK_API_KEY");
  process.exit(1);
}

// ─── Clients ───────────────────────────────────────────────────────────────────

const bot = new Telegraf(TELEGRAM_BOT_TOKEN);
const openai = new OpenAI({ apiKey: OPENAI_API_KEY });

// ─── Helpers ───────────────────────────────────────────────────────────────────

async function transcribeVoice(fileUrl: string): Promise<string> {
  const res = await fetch(fileUrl);
  if (!res.ok) {
    throw new Error(`Telegram file fetch failed: ${res.status}`);
  }
  const arrayBuf = await res.arrayBuffer();
  // Audio bytes live only in this Buffer for the duration of the upload; once
  // toFile() resolves and we await Whisper, we drop our reference. We never
  // persist the .ogg to disk and never log the URL.
  let buf: Buffer | null = Buffer.from(arrayBuf);
  try {
    const file = await toFile(buf, "voice.ogg", { type: "audio/ogg" });
    const result = await openai.audio.transcriptions.create({
      file,
      model: "whisper-1",
    });
    return result.text.trim();
  } finally {
    buf = null;
  }
}

registerGuide(bot, {
  rank: rankExperiences,
  transcribe: transcribeVoice,
  track,
  reportError: captureException,
});

// ─── Boot ──────────────────────────────────────────────────────────────────────

async function main(): Promise<void> {
  if (WEBHOOK_URL) {
    await bot.telegram.setWebhook(WEBHOOK_URL);
    const port = Number(process.env.PORT ?? 8080);
    await bot.launch({ webhook: { domain: WEBHOOK_URL, port } });
    console.log(`bot listening on webhook ${WEBHOOK_URL} (port ${port})`);
  } else {
    await bot.launch();
    console.log("bot started in long-polling mode");
  }
}

process.once("SIGINT", () => bot.stop("SIGINT"));
process.once("SIGTERM", () => bot.stop("SIGTERM"));

main().catch((err) => {
  console.error("fatal", err);
  captureException(err, { stage: "boot" });
  process.exit(1);
});
