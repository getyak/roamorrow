import { availableSkills } from "./travel-catalog.mjs";

// These are the exact profile row IDs in the locked DSH 0.3.0-rc.1 sdk-minimal bundle.
const disabled = [
  "deepseek-llm-api-extensions",
  "session-log-deepseek",
  "plugin-package-inventory-deepseek",
  "attachment-local",
  "tool-fs",
  "working-directory-context",
  "compaction-basic",
  "image-offload",
  "subprocess",
  "pty",
  "terminal-bash",
  "terminal-pwsh",
  "mcp-resources",
  "llm-retry",
  "persistent-bash",
  "persistent-pwsh",
];

// DSH 0.3 needs the sessionData service even without a storage backend.
// Keeping session-data-persisted but removing sessions leaves events in memory.
export function ephemeralProfile(route) {
  return [
    ...[...disabled, "sessions", "session-checkpoint-policy"].map((id) => ({ id, disabled: true })),
    { id: "sandbox-policy", config: { mode: "read-only" } },
    ...route.patches,
  ];
}

// A tool grant exposes instructions, never the reverse. The host still checks each invocation.
export function travelSkills(grantedTools) {
  const enabled = availableSkills(grantedTools);
  if (!enabled.length) return [];
  return [
    {
      insert: [
        { id: "travel-registry", name: "@deepseek-ai/dsh-skill" },
        {
          id: "travel-catalog",
          name: new URL("./travel-catalog.mjs", import.meta.url).href,
          config: { enabled },
        },
        {
          id: "travel-loader",
          name: "@deepseek-ai/dsh-tool-skill",
          config: { catalogDescriptionMaxLength: 240 },
        },
      ],
    },
  ];
}

// Conversation-only composition. Ranking stays single-turn, without these plugins.
export function travelExtensions(grantedTools, { interactive = false } = {}) {
  return [
    {
      insert: [
        // A short layover or instant resume can change zones inside DSH's 10-minute default.
        {
          id: "travel-time",
          name: "@deepseek-ai/dsh-time-context",
          config: { refreshIntervalMs: 0 },
        },
        ...(interactive
          ? [
              { id: "travel-questions", name: "@deepseek-ai/dsh-user-questions" },
              { id: "travel-ask", name: "@deepseek-ai/dsh-tool-ask-user" },
            ]
          : []),
        { id: "travel-stats", name: "@deepseek-ai/dsh-session-stats" },
        { id: "travel-deadlines", name: "@deepseek-ai/dsh-tool-call-timeout-policy" },
        {
          id: "travel-repeat",
          name: "@deepseek-ai/dsh-repeat-tool-reminder",
          config: { include: ["mcp__roamorrow__search_places"] },
        },
      ],
    },
    ...travelSkills(grantedTools),
  ];
}
