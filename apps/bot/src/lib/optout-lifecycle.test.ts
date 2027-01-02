import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

// Each query string loads a fresh module instance, which is how a bot
// restart sees the world: only the on-disk store should carry the choice.
async function loadAnalytics(instance: number): Promise<typeof import("./analytics.js")> {
  const specifier = `./analytics.js?instance=${instance}`;
  return (await import(specifier)) as typeof import("./analytics.js");
}

test("opt-out survives a restart and opt-in restores analytics", async () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-analytics-"));
  process.env.BOT_OPT_OUT_FILE = join(dir, "opt-out.json");

  const first = await loadAnalytics(1);
  assert.equal(first.isOptedOut(4242), false);
  assert.equal(first.optOut(4242), true);
  assert.equal(first.isOptedOut(4242), true);

  const restarted = await loadAnalytics(2);
  assert.equal(restarted.isOptedOut(4242), true, "opt-out must persist across restarts");
  assert.equal(restarted.isOptedOut(9999), false, "another user stays unaffected");

  assert.equal(restarted.optIn(4242), true);
  assert.equal(restarted.isOptedOut(4242), false);
  const afterOptIn = await loadAnalytics(3);
  assert.equal(afterOptIn.isOptedOut(4242), false);
  assert.equal(afterOptIn.optIn(4242), true, "repeated opt-in is harmless");
});

test("a failed opt-out save is never reported as success, and retry persists it", async () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-analytics-"));
  const blocker = join(dir, "blocked");
  writeFileSync(blocker, "x", "utf8");
  process.env.BOT_OPT_OUT_FILE = join(blocker, "opt-out.json");
  const analytics = await loadAnalytics(4);
  assert.equal(analytics.optOut(5151), false, "an unsaved opt-out must not claim success");
  assert.equal(analytics.optOut(5151), false, "retry still reports the real save result");
  unlinkSync(blocker);
  assert.equal(analytics.optOut(5151), true, "retry succeeds once the store is writable");
  const restarted = await loadAnalytics(5);
  assert.equal(restarted.isOptedOut(5151), true);
});

test("a failed opt-in save is retried and only reported on success", async () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-analytics-"));
  const file = join(dir, "opt-out.json");
  process.env.BOT_OPT_OUT_FILE = file;
  const analytics = await loadAnalytics(6);
  assert.equal(analytics.optOut(6161), true);
  // Block writes by putting a directory where the store file belongs.
  rmSync(file);
  mkdirSync(file);
  assert.equal(analytics.optIn(6161), false, "a failed opt-in save must not look successful");
  assert.equal(analytics.isOptedOut(6161), true, "a failed opt-in save keeps analytics off");
  assert.equal(analytics.optIn(6161), false, "retry while blocked still reports failure");
  assert.equal(analytics.isOptedOut(6161), true);
  rmSync(file, { recursive: true });
  assert.equal(analytics.optIn(6161), true, "retry succeeds once the store is writable");
  const restarted = await loadAnalytics(7);
  assert.equal(restarted.isOptedOut(6161), false);
});

test("an unreadable store fails closed until a save succeeds", async () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-analytics-"));
  const file = join(dir, "opt-out.json");
  writeFileSync(file, "{broken", "utf8");
  process.env.BOT_OPT_OUT_FILE = file;
  // Force the stdout sink so the spy below observes every attempted event.
  delete process.env.POSTHOG_KEY;
  const analytics = await loadAnalytics(8);
  assert.equal(analytics.isOptedOut(8888), true, "unreadable store treats everyone as opted out");
  const emitted: unknown[] = [];
  const originalLog = console.log;
  console.log = (...args: unknown[]) => {
    emitted.push(args);
  };
  try {
    await analytics.track(7777, "session_start");
    await analytics.track(8888, "session_start");
  } finally {
    console.log = originalLog;
  }
  assert.equal(emitted.length, 0, "no analytics event may be sent while the store fails closed");
  assert.equal(analytics.optOut(8888), true, "saving repairs the store");
  assert.equal(analytics.isOptedOut(8888), true);
  assert.equal(analytics.isOptedOut(7777), false, "store is healthy again for other users");
});
