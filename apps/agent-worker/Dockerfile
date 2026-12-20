FROM node:24.22.3-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530 AS worker

WORKDIR /app
COPY package.json package-lock.json ./
COPY compatible-model.mjs companion-runtime.mjs agent-model.mjs main.mjs server.mjs dsh-profile.mjs travel-catalog.mjs dsh-model-route.mjs dsh-selector.mjs openai-selector.mjs openai-model.mjs openai-session.mjs ./
COPY travel-skills/ ./travel-skills/
ENV NODE_ENV=production
ENV ROAMORROW_BRIEF_WORKER_HOST=0.0.0.0
CMD ["node", "main.mjs"]

FROM worker AS dsh
ENV NARB_DISABLE_NATIVE_CACHE=1
RUN npm ci --ignore-scripts --include=optional --omit=dev --no-audit --no-fund \
    && node -e "require('node-addon-require-builtin').getBindingInfo()" \
    && npm cache clean --force
USER node

# Both model providers use DSH for Companion. Only the brief selector differs.
FROM dsh AS openai
ENV ROAMORROW_BRIEF_PROVIDER=openai

FROM dsh AS deepseek
ENV ROAMORROW_BRIEF_PROVIDER=deepseek
