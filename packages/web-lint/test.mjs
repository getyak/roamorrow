import assert from "node:assert/strict";
import { realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { test } from "node:test";
import { createWebESLint, webRoot } from "./eslint.mjs";

test(
  "the real Web lint parser uses its supported API and rejects TypeScript rule violations",
  { timeout: 10_000 },
  async (context) => {
    const previousCwd = process.cwd();
    process.chdir(webRoot);
    try {
      const require = createRequire(import.meta.url);
      const nextRequire = createRequire(require.resolve("eslint-config-next"));
      const tsEslintRequire = createRequire(nextRequire.resolve("typescript-eslint"));
      const parserPath = tsEslintRequire.resolve("@typescript-eslint/parser");
      const parserRequire = createRequire(parserPath);
      const estreeRequire = createRequire(parserRequire.resolve("@typescript-eslint/typescript-estree"));
      const lintTypeScriptPath = estreeRequire.resolve("typescript");
      const lintTypeScript = estreeRequire("typescript");
      const webRequire = createRequire(join(webRoot, "package.json"));
      const webTypeScriptPath = webRequire.resolve("typescript");
      const webTypeScript = webRequire("typescript");

      assert.equal(webTypeScript.version, "7.0.2");
      assert.equal(lintTypeScript.versionMajorMinor, "6.0");
      assert.equal(typeof lintTypeScript.createSourceFile, "function");
      assert.equal(realpathSync(parserRequire.resolve("typescript")), realpathSync(lintTypeScriptPath));
      assert.notEqual(realpathSync(lintTypeScriptPath), realpathSync(webTypeScriptPath));
      const parsed = lintTypeScript.createSourceFile(
        "lint-api-identity.ts",
        "export const label: string = 'Roamorrow';",
        lintTypeScript.ScriptTarget.Latest,
        true,
      );
      assert.equal(parsed.kind, lintTypeScript.SyntaxKind.SourceFile);
      assert.equal(parsed.statements.length, 1);

      const eslint = createWebESLint();
      const filePath = join(webRoot, "lint-compatibility-fixture.ts");
      const config = await eslint.calculateConfigForFile(filePath);
      assert.ok(config);
      assert.equal(
        config.languageOptions.parser.parseForESLint,
        parserRequire("@typescript-eslint/parser").parseForESLint,
      );
      const valid = await eslint.lintText("export const label: string = 'Roamorrow';\n", { filePath });
      assert.equal(valid.length, 1);
      assert.equal(valid[0].filePath, filePath);
      assert.equal(valid[0].errorCount, 0);
      assert.deepEqual(valid[0].messages, []);

      const invalid = await eslint.lintText("export const label: any = 'Roamorrow';\n", { filePath });
      assert.equal(invalid.length, 1);
      assert.equal(invalid[0].fatalErrorCount, 0);
      assert.ok(invalid[0].errorCount > 0);
      assert.ok(
        invalid[0].messages.some(
          (message) => message.ruleId === "@typescript-eslint/no-explicit-any" && message.severity === 2,
        ),
      );
      context.diagnostic(
        JSON.stringify({
          webTypeScript: { version: webTypeScript.version, path: realpathSync(webTypeScriptPath) },
          lintTypeScript: { version: lintTypeScript.version, path: realpathSync(lintTypeScriptPath) },
          parser: realpathSync(parserPath),
        }),
      );
    } finally {
      process.chdir(previousCwd);
    }
  },
);
