import { createWebESLint, webRoot } from "./eslint.mjs";
import { realpathSync } from "node:fs";

try {
  if (process.argv.length !== 2 || realpathSync(process.cwd()) !== realpathSync(webRoot)) {
    throw new Error("Run this fixed Web lint command through the Web package without arguments");
  }
  const eslint = createWebESLint();
  const results = await eslint.lintFiles(["."]);
  if (results.length === 0) throw new Error("No Web source files were linted");
  const formatter = await eslint.loadFormatter("stylish");
  const output = await formatter.format(results);
  if (output) process.stdout.write(output);
  process.exitCode = results.some((result) => result.errorCount > 0) ? 1 : 0;
} catch (error) {
  console.error(error);
  process.exitCode = 2;
}
