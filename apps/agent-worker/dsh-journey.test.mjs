import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import test from "node:test";
import { apply as mountCatalog } from "./travel-catalog.mjs";
import { travelExtensions, travelSkills } from "./dsh-profile.mjs";
import { runPairedScenario } from "./x03-runtime.mjs";

test("review sdk-minimal plugin defaults before changing the pinned runtime", async () => {
  const profile = await readFile(
    new URL(import.meta.resolve("@deepseek-ai/dsh-sdk-minimal/cordis.patch.yml")),
  );
  assert.equal(
    createHash("sha256").update(profile).digest("hex"),
    "1994d595096d4139c6d7aaf8e30254af3308e6a73412f9efda313c45dba6502d",
  );
});

test("shipped skills require matching tool grants and a closed catalog", async () => {
  const names = travelExtensions([]).flatMap((patch) => patch.insert.map((entry) => entry.name));
  assert.ok(!names.includes("@deepseek-ai/dsh-tool-ask-user"));
  assert.ok(!names.includes("@deepseek-ai/dsh-tool-skill"));
  assert.deepEqual(travelSkills([]), []);
  assert.deepEqual(travelSkills(["*"]), []);
  assert.deepEqual(travelSkills(["plan_public_route"]), travelSkills(["plan_route"]));
  assert.deepEqual(travelSkills(["plan_public_route", "plan_route"]), travelSkills(["plan_route"]));
  const root = new URL("./travel-skills/", import.meta.url);
  const shipped = (await readdir(root)).sort();
  const mapping = {
    search_places: "solo-nearby",
    search_travel_posts: "social-research",
    plan_route: "trip-planning",
    present_device_journal: "footprint-review",
    recall_memory: "private-recall",
    preview_daily_brief: "daily-brief",
  };
  assert.deepEqual(shipped, Object.values(mapping).sort());
  for (const [tool, name] of Object.entries(mapping)) {
    const [{ insert }] = travelSkills([tool]);
    const catalog = insert.find((p) => p.id === "travel-catalog").config;
    assert.deepEqual(catalog.enabled, [name]);
    const registrations = [];
    mountCatalog(
      { skills: { register: (entry) => registrations.push(entry) } },
      { enabled: [...catalog.enabled, "../untrusted"] },
    );
    assert.equal(registrations.length, 1);
    const [skill] = registrations;
    assert.equal(skill.name, name);
    assert.equal(skill.resourceBase, undefined);
    assert.equal(skill.invocation.userInvocable, false);
    assert.ok(skill.content.includes(tool));
  }
});

for (const provider of ["deepseek", "openai"]) {
  test(
    provider + " loads one skill, searches via MCP and asks a question after restart",
    { timeout: 120_000 },
    async () => {
      const { scenarios, tool } = JSON.parse(
        await readFile(new URL("./x03-scenarios.json", import.meta.url)),
      );
      const row = await runPairedScenario(scenarios[0], tool, undefined, provider, {
        journey: true,
      });
      assert.deepEqual(row.candidateIds, scenarios[0].expectedIds);
      assert.equal(row.modelCalls, 5);
      assert.deepEqual(row.toolNames, ["search_places"]);
      assert.equal(row.placeProviderCalls, 1);
    },
  );
}
