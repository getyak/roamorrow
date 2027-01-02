import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

/**
 * Durable store for salted hashes that opted out of product analytics.
 * A privacy choice must survive a bot restart, so it lives on disk instead of
 * process memory.
 */
export interface OptOutStore {
  load(): Set<string>;
  save(ids: ReadonlySet<string>): boolean;
}

export function createFileOptOutStore(path: string): OptOutStore {
  return {
    load() {
      try {
        const raw = JSON.parse(readFileSync(path, "utf8")) as { optedOut?: unknown };
        if (!Array.isArray(raw.optedOut)) return new Set();
        return new Set(
          raw.optedOut.filter(
            (value): value is string => typeof value === "string" && value.length > 0,
          ),
        );
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === "ENOENT") return new Set();
        console.error("Bot operation failed", { stage: "opt-out-load" });
        return new Set();
      }
    },
    save(ids) {
      try {
        mkdirSync(dirname(path), { recursive: true });
        const temp = path + ".tmp";
        writeFileSync(temp, JSON.stringify({ version: 1, optedOut: [...ids].sort() }), "utf8");
        renameSync(temp, path);
        return true;
      } catch {
        console.error("Bot operation failed", { stage: "opt-out-save" });
        return false;
      }
    },
  };
}
