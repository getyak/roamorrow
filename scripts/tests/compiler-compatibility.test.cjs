const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { mkdtempSync, rmSync, symlinkSync, writeFileSync } = require("node:fs");
const { createRequire } = require("node:module");
const { join, resolve } = require("node:path");
const { test } = require("node:test");

const root = resolve(__dirname, "../..");
const webRoot = join(root, "apps/web");
const web = createRequire(join(webRoot, "package.json"));

test("the web compiler passes Next.js preflight and still rejects type errors", () => {
  // Exercise Next's actual checker in the mode selected by the web config.
  // A CLI-only compiler must not be sent through Next's compiler-API path.
  const fixture = mkdtempSync(join(webRoot, ".compiler-compatibility-"));
  try {
    symlinkSync(join(webRoot, "node_modules"), join(fixture, "node_modules"), "dir");
    writeFileSync(
      join(fixture, "tsconfig.json"),
      JSON.stringify({
        extends: join(root, "tsconfig.base.json"),
        compilerOptions: { noEmit: true },
        include: ["sample.ts"],
      }),
    );
    const script = `
      const { verifyAndRunTypeScript } = require(${JSON.stringify(web.resolve("next/dist/lib/verify-typescript-setup"))});
      const loadConfig = require(${JSON.stringify(web.resolve("next/dist/server/config"))}).default;
      const { PHASE_PRODUCTION_BUILD } = require(${JSON.stringify(web.resolve("next/constants"))});
      (async () => {
        const config = await loadConfig(PHASE_PRODUCTION_BUILD, ${JSON.stringify(webRoot)});
        if (config.typescript.ignoreBuildErrors) {
          throw new Error("The web production config must enforce type errors");
        }
        const useTypeScriptCli = Boolean(config.experimental.useTypeScriptCli);
        const expectedVersion = require(${JSON.stringify(web.resolve("typescript/package.json"))}).version;
        if (!useTypeScriptCli || expectedVersion !== "7.0.2") {
          throw new Error("The web production config must use the actual TypeScript 7.0.2 CLI");
        }
        process.chdir(${JSON.stringify(fixture)});
        const { result, version, typeCheckMode } = await verifyAndRunTypeScript({
          dir: process.cwd(), distDir: ".next", cacheDir: process.cwd() + "/.next/cache",
          strictRouteTypes: Boolean(config.experimental.strictRouteTypes),
          tsconfigPath: "tsconfig.json", shouldRunTypeCheck: true,
          typedRoutes: Boolean(config.typedRoutes),
          disableStaticImages: config.images.disableStaticImages,
          hasAppDir: true, hasPagesDir: false, useTypeScriptCli,
        });
        const expectedMode = useTypeScriptCli ? "typescript-cli" : "typescript-api";
        if (!result || version !== expectedVersion || typeCheckMode !== expectedMode ||
            (!useTypeScriptCli && !(result.inputFilesCount > 0))) {
          throw new Error("Next did not run the selected TypeScript checker");
        }
        console.log("NEXT_TYPECHECK_OK:" + typeCheckMode);
      })().catch((error) => { console.error(error); process.exitCode = 1; });
    `;
    const check = () =>
      spawnSync(process.execPath, ["-e", script], {
        cwd: webRoot,
        env: { ...process.env, CI: "true", NEXT_TELEMETRY_DISABLED: "1" },
        encoding: "utf8",
        timeout: 30_000,
      });
    writeFileSync(join(fixture, "sample.ts"), 'export const label: string = "Roamorrow";\n');
    const valid = check();
    assert.ifError(valid.error);
    assert.equal(valid.status, 0, `${valid.stdout}\n${valid.stderr}`);
    assert.match(valid.stdout, /NEXT_TYPECHECK_OK:typescript-cli/);

    writeFileSync(join(fixture, "sample.ts"), "export const label: string = 42;\n");
    const invalid = check();
    assert.ifError(invalid.error);
    assert.equal(invalid.status, 1, `${invalid.stdout}\n${invalid.stderr}`);
    const diagnostics = `${invalid.stdout}\n${invalid.stderr}`;
    assert.match(diagnostics, /sample\.ts/);
    assert.match(diagnostics, /not assignable to type 'string'/);
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});
