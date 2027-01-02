import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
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
