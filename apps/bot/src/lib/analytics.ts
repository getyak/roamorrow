/**
 * Bot analytics. Same event names as web (channel="bot" property).
 *
 * No raw Telegram user_id ever leaves this process — anonUserId() hashes it
 * with a server-side salt first.
 *
 * No engagement events (no streaks, no daily-open nudges). Events are limited
 * to: app open, intent submitted, recommendations shown, experience opened,
 * experience completed, opt-out.
 *
 * Sink is configurable: PostHog or stdout for dev.
 */

import { join } from "node:path";
import { anonUserId } from "./anon-id.js";
import { createFileOptOutStore } from "./optout-store.js";

export type EventName =
  | "session_start"
  | "intent_submitted"
  | "recommendations_shown"
  | "experience_opened"
  | "experience_completed"
  | "experience_skipped"
  | "experience_reported"
  | "opted_out";

interface EventProps {
  [key: string]: string | number | boolean | undefined;
}

const POSTHOG_KEY = process.env.POSTHOG_KEY;
const POSTHOG_HOST = process.env.POSTHOG_HOST ?? "https://app.posthog.com";

// Privacy choice persists across restarts. Override the location in tests or
// deployments with BOT_OPT_OUT_FILE (or BOT_DATA_DIR).
const optOutStore = createFileOptOutStore(
  process.env.BOT_OPT_OUT_FILE ?? join(process.env.BOT_DATA_DIR ?? ".bot-data", "opt-out.json"),
);
const initial = optOutStore.load();
let optedOut = initial.ids;
// Fail closed: when the durable store could not be read, keep analytics off
// until a save succeeds again rather than silently re-enabling everyone.
let optOutStoreUnavailable = !initial.ok;

export function isOptedOut(userId: number): boolean {
  if (optOutStoreUnavailable) return true;
  return optedOut.has(anonUserId(userId));
}

/** Returns false when the choice could not be written to disk. */
export function optOut(userId: number): boolean {
  const id = anonUserId(userId);
  if (!optedOut.has(id)) {
    const next = new Set(optedOut);
    next.add(id);
    optedOut = next;
  }
  // Retry the write even when memory already holds the choice: a previous
  // failed save must not turn into a silent "success" on the next attempt.
  const saved = optOutStore.save(optedOut);
  if (saved) optOutStoreUnavailable = false;
  return saved;
}

/** Re-enable analytics after an opt-out. Returns false if it could not be saved. */
export function optIn(userId: number): boolean {
  if (optOutStoreUnavailable) return false;
  const id = anonUserId(userId);
  if (!optedOut.has(id)) return optOutStore.save(optedOut);
  const next = new Set(optedOut);
  next.delete(id);
  // Persist before switching memory so a failed save keeps analytics off and
  // the next /optin genuinely retries.
  const saved = optOutStore.save(next);
  if (saved) optedOut = next;
  return saved;
}

export async function track(
  userId: number,
  event: EventName,
  props: EventProps = {},
): Promise<void> {
  const distinctId = anonUserId(userId);
  // Route through isOptedOut so the fail-closed store state also suppresses sends.
  if (isOptedOut(userId) && event !== "opted_out") return;

  const payload = {
    api_key: POSTHOG_KEY,
    event,
    distinct_id: distinctId,
    properties: {
      channel: "bot",
      ...props,
    },
    timestamp: new Date().toISOString(),
  };

  if (!POSTHOG_KEY) {
    console.log("[analytics]", event, payload.properties);
    return;
  }

  try {
    await fetch(`${POSTHOG_HOST}/capture/`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
  } catch {
    console.error("Bot operation failed", { stage: "analytics" });
  }
}
