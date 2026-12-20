// Trusted Cordis plugin. Only these bundled files may supply a skill. Never
// resolve a caller-provided path or expose the worker's filesystem to the model.
import { readFileSync } from "node:fs";

export const name = "roamorrow-travel-catalog";
export const inject = ["skills"];

const requirements = {
  "solo-nearby": "search_places",
  "social-research": "search_travel_posts",
  "trip-planning": "plan_route",
  "footprint-review": "present_device_journal",
  "private-recall": "recall_memory",
  "daily-brief": "preview_daily_brief",
};

export function availableSkills(grantedTools) {
  const grants = new Set(grantedTools);
  return Object.keys(requirements).filter(
    (key) =>
      grants.has(requirements[key]) || (key === "trip-planning" && grants.has("plan_public_route")),
  );
}

export function apply(ctx, config) {
  const enabled = new Set(config.enabled);
  for (const key of Object.keys(requirements)) {
    if (!enabled.has(key)) continue;
    const url = new URL(`./travel-skills/${key}/SKILL.md`, import.meta.url);
    const file = readFileSync(url, "utf8").replaceAll("\r\n", "\n");
    // Deliberately narrow: bundled instructions have exactly two frontmatter fields.
    const match = /^---\nname: ([a-z-]+)\ndescription: ([^\n]+)\n---\n([\s\S]+)$/u.exec(file);
    if (!match || match[1] !== key || !match[3].trim())
      throw new Error("Invalid bundled skill: " + key);
    ctx.skills.register({
      name: key,
      description: match[2],
      content: match[3].trim(),
      source: "bundled",
      invocation: { modelInvocable: true, userInvocable: false },
    });
  }
}
