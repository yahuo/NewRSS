FROM node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202

WORKDIR /app

COPY package*.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY --chown=node:node . .
RUN mkdir -p /app/data/codex-auth /app/backups \
    && chown -R node:node /app/data /app/backups

ENV NODE_ENV=production \
    PORT=8787
EXPOSE 8787

USER node

CMD ["node", "--disable-warning=ExperimentalWarning", "src/server.js"]
