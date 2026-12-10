FROM node:24.22.3-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts --include=optional --omit=dev --no-audit --no-fund \
    && node -e "require('node-addon-require-builtin').getBindingInfo()" \
    && npm cache clean --force

COPY main.mjs server.mjs dsh-selector.mjs openai-selector.mjs ./
ENV NODE_ENV=production
ENV ROAMORROW_BRIEF_WORKER_HOST=0.0.0.0
USER node
CMD ["node", "main.mjs"]
