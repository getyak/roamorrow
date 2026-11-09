import { ESLint } from "eslint";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

export const webRoot = fileURLToPath(new URL("../../apps/web/", import.meta.url));

// Both the fixed CLI and its compatibility fixture use this exact Web config.
export function createWebESLint() {
  return new ESLint({
    cwd: webRoot,
    overrideConfigFile: join(webRoot, "eslint.config.mjs"),
  });
}
