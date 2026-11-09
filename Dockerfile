# syntax=docker/dockerfile:1
# Always-on API container (see deploy/vm/). Base image pinned by version and multi-arch index
# digest: bump deliberately with `docker buildx imagetools inspect node:24.x.y-bookworm-slim`.
ARG NODE_IMAGE=node:24.22.2-bookworm-slim@sha256:01d566e8d94d8c619591d78652babfccd3c6992a3dffa9ed5ab39e11cf6c70e9

FROM ${NODE_IMAGE} AS build
# Prisma's schema engine (migrate) links against libssl and needs CA roots for TLS to Neon;
# bookworm-slim ships neither. Node itself bundles both.
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates \
  && rm -rf /var/lib/apt/lists/*
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN corepack enable
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
COPY patches ./patches
COPY prisma ./prisma
COPY prisma.config.ts ./
RUN pnpm install --frozen-lockfile
COPY . .
# The client generates into src/generated/prisma (custom output); nest build compiles it into
# dist/generated/prisma, so the runtime stage needs only dist + node_modules.
RUN pnpm prisma generate && pnpm nest build
RUN pnpm prune --prod

FROM ${NODE_IMAGE}
# Prisma's schema engine (migrate) links against libssl and needs CA roots for TLS to Neon;
# bookworm-slim ships neither. Node itself bundles both.
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates \
  && rm -rf /var/lib/apt/lists/*
ENV NODE_ENV=production PORT=4000
ARG GIT_SHA=unknown
ENV VERCEL_GIT_COMMIT_SHA=$GIT_SHA
RUN groupadd -g 1800 sgw-api && useradd -r -u 1800 -g 1800 -d /app -s /usr/sbin/nologin sgw-api
WORKDIR /app
COPY --from=build --chown=1800:1800 /app/node_modules ./node_modules
COPY --from=build --chown=1800:1800 /app/dist ./dist
COPY --from=build --chown=1800:1800 /app/prisma ./prisma
COPY --from=build --chown=1800:1800 /app/prisma.config.ts /app/package.json ./
USER 1800:1800
EXPOSE 4000
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:4000/health/live').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"]
CMD ["node", "dist/main.js"]
