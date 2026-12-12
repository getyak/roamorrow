import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import { once } from "node:events";
import { createServer } from "node:http";
import { fileURLToPath, pathToFileURL } from "node:url";

test("Sentry retains diagnostics without automatically recording private request or model content", () => {
  const require = createRequire(import.meta.url);
  const botRequire = createRequire(new URL("../../../../apps/bot/package.json", import.meta.url));
  const fixture = fileURLToPath(
    new URL("../../../../scripts/sentry-privacy-fixture.mjs", import.meta.url),
  );
  const sdk = pathToFileURL(require.resolve("@sentry/node")).href;
  const openai = pathToFileURL(botRequire.resolve("openai")).href;
  const policy = new URL("./sentry.ts", import.meta.url).href;
  const env = Object.fromEntries(
    ["PATH", "LANG", "TZ", "SYSTEMROOT", "TMPDIR"].flatMap((key) =>
      process.env[key] === undefined ? [] : [[key, process.env[key]!]],
    ),
  );
  const run = (mode: string) => {
    const output = execFileSync(
      process.execPath,
      ["--experimental-strip-types", fixture, mode, policy, sdk, openai],
      { env, encoding: "utf8", timeout: 25000, maxBuffer: 1024 * 1024 },
    );
    return JSON.parse(output.trim().split("\n").at(-1)!) as {
      sdkVersion: string;
      errorCount: number;
      spanCount: number;
      genAI: boolean;
      present: Record<string, boolean>;
    };
  };
  const declaredSdk = JSON.parse(
    readFileSync(new URL("../../package.json", import.meta.url), "utf8"),
  ).dependencies["@sentry/node"];
  const control = run("control");
  assert.equal(control.sdkVersion, declaredSdk);
  assert.ok(control.errorCount > 0 && control.spanCount > 0 && control.genAI);
  for (const key of ["body", "cookie", "header", "query", "email", "prompt", "answer"])
    assert.equal(control.present[key], true, "The positive control must exercise " + key);
  const safe = run("private");
  assert.equal(safe.sdkVersion, declaredSdk);
  assert.ok(safe.errorCount > 0 && safe.spanCount > 0 && safe.genAI);
  for (const [key, present] of Object.entries(safe.present))
    assert.equal(present, false, "Private content in Sentry envelope: " + key);
});

test("Telegram API calls and voice downloads keep tokens and messages out of Sentry", async () => {
  const Sentry = await import("@sentry/node");
  const { privateSentryOptions } = await import("./sentry.js");
  const { Telegram } = await import("telegraf");
  const token = "123456789:synthetic-telegram-token";
  const message = "private-telegram-message-canary";
  const voice = "voice/private-voice-canary.ogg";
  const requests: string[] = [];
  const envelopes: unknown[] = [];
  const server = createServer((req, res) => {
    requests.push(req.url ?? "");
    req.resume();
    res.end(JSON.stringify({ ok: true, result: true }));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  try {
    const address = server.address();
    assert.ok(address && typeof address !== "string");
    const telegram = new Telegram(token, { apiRoot: "http://127.0.0.1:" + address.port });
    Sentry.init({
      ...privateSentryOptions,
      dsn: "https://public@example.invalid/1",
      tracesSampleRate: 1,
      sendClientReports: false,
      transport: () => ({
        async send(envelope) {
          envelopes.push(envelope);
          return { statusCode: 200 };
        },
        flush: async () => true,
      }),
    });
    await Sentry.startSpan({ name: "synthetic-telegram-operation" }, async () => {
      await telegram.sendMessage(1, message);
      const link = await telegram.getFileLink({
        file_id: "synthetic",
        file_unique_id: "synthetic",
        file_path: voice,
      });
      assert.equal(link.hostname, "127.0.0.1");
      await (await fetch(link)).text();
      Sentry.captureException(new Error("Safe bot diagnostic"), {
        extra: {
          transcript: message,
          update: { message: { text: message } },
          voice_url: link.href,
        },
      });
      Sentry.captureException(new Error("Download failed: " + link.href));
    });
    assert.equal(await Sentry.flush(5000), true);
    assert.deepEqual(requests, [`/bot${token}/sendMessage`, `/file/bot${token}/${voice}`]);
    const serialized = JSON.stringify(envelopes);
    assert.ok(serialized.includes("Safe bot diagnostic"));
    assert.ok(serialized.includes("synthetic-telegram-operation"));
    for (const canary of ["synthetic-telegram-token", message, voice])
      assert.equal(serialized.includes(canary), false, "Sensitive Telegram data reached Sentry");
  } finally {
    server.close();
    await Sentry.close(1000);
  }
});
