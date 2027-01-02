import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { createFileOptOutStore } from "./optout-store.js";

test("opt-out survives a new store instance (bot restart)", () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-optout-"));
  const file = join(dir, "nested", "opt-out.json");
  const first = createFileOptOutStore(file);
  assert.deepEqual([...first.load().ids], []);
  assert.equal(first.load().ok, true);
  assert.equal(first.save(new Set(["hash-a", "hash-b"])), true);

  const restarted = createFileOptOutStore(file);
  const loaded = restarted.load();
  assert.equal(loaded.ok, true);
  assert.deepEqual([...loaded.ids].sort(), ["hash-a", "hash-b"]);
});

test("missing file is an empty but healthy store; corrupt or wrong-shape files fail closed", () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-optout-"));
  const missing = createFileOptOutStore(join(dir, "absent.json"));
  assert.equal(missing.load().ok, true);
  assert.equal(missing.load().ids.size, 0);

  const corruptPath = join(dir, "corrupt.json");
  writeFileSync(corruptPath, "{not json", "utf8");
  const corrupt = createFileOptOutStore(corruptPath).load();
  assert.equal(corrupt.ok, false, "an unreadable store must fail closed, not reopen analytics");
  assert.equal(corrupt.ids.size, 0);

  const wrongShapePath = join(dir, "shape.json");
  writeFileSync(wrongShapePath, JSON.stringify({ optedOut: "nope" }), "utf8");
  assert.equal(createFileOptOutStore(wrongShapePath).load().ok, false);

  const filteredPath = join(dir, "filtered.json");
  writeFileSync(filteredPath, JSON.stringify({ optedOut: ["ok", 7, null, ""] }), "utf8");
  const filtered = createFileOptOutStore(filteredPath).load();
  assert.equal(filtered.ok, true);
  assert.deepEqual([...filtered.ids], ["ok"]);
});

test("opt-out save reports failure when the target is not writable", () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-optout-"));
  const blocker = join(dir, "blocked");
  // A plain file where the parent directory should be makes mkdir/write fail.
  writeFileSync(blocker, "x", "utf8");
  assert.equal(createFileOptOutStore(join(blocker, "opt-out.json")).save(new Set(["x"])), false);
});
