import assert from "node:assert/strict";
import { readFile, writeFile } from "node:fs/promises";
import test from "node:test";
import { runPairedScenario } from "./x03-runtime.mjs";

const { scenarios, tool } = JSON.parse(
  await readFile(new URL("./x03-scenarios.json", import.meta.url)),
);
test(
  "X03 pinned DSH reaches the same read-only search tool for all three scenarios",
  { timeout: 180_000 },
  async () => {
    assert.deepEqual(
      scenarios.map((scenario) => scenario.id),
      ["nearby", "daily-brief", "constrained-nearby"],
    );
    const nativeReceipts = process.env.X03_NATIVE_RECEIPTS
      ? JSON.parse(await readFile(process.env.X03_NATIVE_RECEIPTS, "utf8"))
      : null;
    if (nativeReceipts) {
      assert.deepEqual(
        nativeReceipts.map((row) => row.scenario).sort(),
        scenarios.map((row) => row.id).sort(),
      );
    }
    const rows = [];
    for (const provider of ["deepseek", "openai"]) {
      for (const scenario of scenarios) {
        const nativeReceipt = nativeReceipts?.find((row) => row.scenario === scenario.id)?.receipt;
        if (nativeReceipts) assert.ok(nativeReceipt?.actual_experience_records);
        const row = await runPairedScenario(scenario, tool, nativeReceipt, provider);
        assert.equal(row.provider, provider);
        assert.deepEqual(row.candidateIds, scenario.expectedIds);
        assert.deepEqual(row.toolNames, ["search_places"]);
        assert.equal(row.toolCalls, 1);
        assert.equal(row.placeProviderCalls, nativeReceipts ? 0 : 1);
        assert.equal(row.routeProviderCalls, !nativeReceipts && scenario.constraints ? 3 : 0);
        assert.equal(row.footprintReads, !nativeReceipts && scenario.constraints ? 1 : 0);
        assert.equal(row.footprintCoverage, scenario.coverage ?? null);
        assert.equal(row.origin, "authorized_location");
        assert.ok(row.correct && row.completed);
        assert.equal(row.modelCalls, 2);
        assert.ok(row.firstCardMs >= 0);
        if (provider === "deepseek") rows.push(row); // Preserve the three-row X03_REPORT contract.
        console.log("X03_METRIC", JSON.stringify(row));
      }
    }
    if (process.env.X03_REPORT)
      await writeFile(process.env.X03_REPORT, JSON.stringify(rows, null, 2) + "\n");
  },
);
