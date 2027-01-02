import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

/**
 * Durable store for salted hashes that opted out of product analytics.
 * A privacy choice must survive a bot restart, so it lives on disk instead of
 * process memory.
 */
export interface OptOutLoadResult {
  readonly ids: Set<string>;
  /** False when the file exists but could not be read/parsed (fail closed). */
  readonly ok: boolean;
}

export interface OptOutStore {
  load(): OptOutLoadResult;
  save(ids: ReadonlySet<string>): boolean;
}

export function createFileOptOutStore(path: string): OptOutStore {
  return {
    load() {
      try {
        const raw = JSON.parse(readFileSync(path, "utf8")) as { optedOut?: unknown };
        if (!Array.isArray(raw.optedOut)) {
          console.error("Bot operation failed", { stage: "opt-out-load", reason: "shape", path });
          return { ids: new Set(), ok: false };
        }
        const ids = raw.optedOut.filter(
          (value): value is string => typeof value === "string" && value.length > 0,
        );
        return { ids: new Set(ids), ok: true };
      } catch (error) {
        const code = (error as NodeJS.ErrnoException).code;
        if (code === "ENOENT") return { ids: new Set(), ok: true };
        console.error("Bot operation failed", { stage: "opt-out-load", code, path });
        return { ids: new Set(), ok: false };
      }
    },
    save(ids) {
      try {
        mkdirSync(dirname(path), { recursive: true });
        const temp = path + ".tmp";
        writeFileSync(temp, JSON.stringify({ version: 1, optedOut: [...ids].sort() }), "utf8");
        renameSync(temp, path);
        return true;
      } catch (error) {
        const code = (error as NodeJS.ErrnoException).code;
        try {
          rmSync(path + ".tmp", { force: true });
        } catch {
          // Best-effort cleanup of a partial write.
        }
        console.error("Bot operation failed", { stage: "opt-out-save", code, path });
        return false;
      }
    },
  };
}
