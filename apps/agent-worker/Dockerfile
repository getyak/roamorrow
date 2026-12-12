FROM node:24.22.3-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530 AS worker

WORKDIR /app
COPY package.json package-lock.json ./
COPY main.mjs server.mjs dsh-selector.mjs openai-selector.mjs openai-model.mjs openai-session.mjs ./
ENV NODE_ENV=production
ENV ROAMORROW_BRIEF_WORKER_HOST=0.0.0.0
CMD ["node", "main.mjs"]

FROM worker AS openai
# The standalone SDK has no required dependencies. Reuse its exact lock entry.
RUN <<'SCRIPT'
set -eu
node --input-type=module <<'JS'
import { readFileSync, writeFileSync } from "node:fs";
const lock = JSON.parse(readFileSync("package-lock.json", "utf8"));
const sdkPath = "node_modules/openai";
const sdk = lock.packages[sdkPath];
if (!sdk?.integrity || sdk.dependencies || sdk.optionalDependencies) {
  throw new Error("The OpenAI SDK needs a complete standalone lock");
}
const root = { name: lock.name, version: lock.version, dependencies: { openai: sdk.version } };
writeFileSync("package.json", JSON.stringify({ ...root, private: true }));
writeFileSync("package-lock.json", JSON.stringify({
  ...root, lockfileVersion: lock.lockfileVersion, requires: true, packages: { "": root, [sdkPath]: sdk },
}));
JS
npm ci --ignore-scripts --omit=optional --omit=dev --no-audit --no-fund
npm cache clean --force
SCRIPT
ENV ROAMORROW_BRIEF_PROVIDER=openai
USER node

FROM worker AS deepseek
RUN npm ci --ignore-scripts --include=optional --omit=dev --no-audit --no-fund \
    && node -e "require('node-addon-require-builtin').getBindingInfo()" \
    && npm cache clean --force
USER node
