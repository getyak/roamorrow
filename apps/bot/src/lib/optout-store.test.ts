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
  assert.equal(first.load().size, 0);
  assert.equal(first.save(new Set(["hash-a", "hash-b"])), true);

  const restarted = createFileOptOutStore(file);
  assert.deepEqual([...restarted.load()].sort(), ["hash-a", "hash-b"]);
});

test("opt-out load ignores missing and corrupt files instead of throwing", () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-optout-"));
  const missing = createFileOptOutStore(join(dir, "absent.json"));
  assert.equal(missing.load().size, 0);

  const corruptPath = join(dir, "corrupt.json");
  writeFileSync(corruptPath, "{not json", "utf8");
  const corrupt = createFileOptOutStore(corruptPath);
  assert.equal(corrupt.load().size, 0);

  const wrongShapePath = join(dir, "shape.json");
  writeFileSync(wrongShapePath, JSON.stringify({ optedOut: ["ok", 7, null, ""] }), "utf8");
  assert.deepEqual([...createFileOptOutStore(wrongShapePath).load()], ["ok"]);
});

test("opt-out save reports failure when the target is not writable", () => {
  const dir = mkdtempSync(join(tmpdir(), "roamorrow-optout-"));
  const blocker = join(dir, "blocked");
  // A plain file where the parent directory should be makes mkdir/write fail.
  writeFileSync(blocker, "x", "utf8");
  assert.equal(createFileOptOutStore(join(blocker, "opt-out.json")).save(new Set(["x"])), false);
});
