import { defineConfig, globalIgnores } from "eslint/config";
import nextVitals from "eslint-config-next/core-web-vitals";
import nextTypeScript from "eslint-config-next/typescript";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const nextRequire = createRequire(require.resolve("eslint-config-next"));
const tsEslintRequire = createRequire(nextRequire.resolve("typescript-eslint"));
const typeScriptParserPath = tsEslintRequire.resolve("@typescript-eslint/parser");
const webRoot = fileURLToPath(new URL("../../apps/web/", import.meta.url));

// Import rules load parsers by path. Resolve the same real parser used by the
// Next config inside its tooling peer context, rather than Web's TS7 context.
function withToolingImportParser(config) {
  const parsers = config.settings?.["import/parsers"];
  if (!parsers || !Object.hasOwn(parsers, "@typescript-eslint/parser")) return config;
  return {
    ...config,
    settings: {
      ...config.settings,
      "import/parsers": Object.fromEntries(
        Object.entries(parsers).map(([parser, extensions]) => [
          parser === "@typescript-eslint/parser" ? typeScriptParserPath : parser,
          extensions,
        ]),
      ),
    },
  };
}

export default defineConfig([
  ...nextVitals.map(withToolingImportParser),
  ...nextTypeScript.map(withToolingImportParser),
  { settings: { next: { rootDir: webRoot } } },
  globalIgnores([".next/**", "out/**", "build/**", "next-env.d.ts", "coverage/**", ".turbo/**"]),
]);
