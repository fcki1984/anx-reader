# Stage 1: Build TypeScript + Vite + React Web Reader
FROM node:22-alpine AS web_build
WORKDIR /src/web_client
RUN corepack enable && corepack prepare pnpm@12 --activate
COPY web_client/package.json web_client/pnpm-workspace.yaml web_client/pnpm-lock.yaml* ./
RUN pnpm install --frozen-lockfile || pnpm install
COPY web_client/ ./
RUN pnpm build

# Stage 2: AOT compile Dart Cloud Server
FROM dart:stable AS server_build
WORKDIR /src
COPY packages/anx_sync_core ./packages/anx_sync_core
COPY server/pubspec.yaml server/pubspec.lock* ./server/
WORKDIR /src/server
RUN dart pub get
COPY server/ ./
RUN dart compile exe bin/server.dart -o /app/anx_cloud_server

# Stage 3: Minimal runtime image (non-root, single process serving API + Web + foliate-js)
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends libsqlite3-0 ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -u 65532 -r -s /usr/sbin/nologin anx \
    && mkdir -p /app /data \
    && chown -R 65532:65532 /app /data

COPY --from=server_build /app/anx_cloud_server /app/anx_cloud_server
COPY --from=web_build /src/web_client/dist /app/web
COPY assets/foliate-js /app/foliate-js

ENV ANX_DATA_DIR=/data \
    ANX_HOST=0.0.0.0 \
    ANX_PORT=8080 \
    ANX_WEB_DIR=/app/web \
    ANX_FOLIATE_DIR=/app/foliate-js \
    ANX_SECURE_COOKIE=true

USER 65532:65532
EXPOSE 8080
VOLUME ["/data"]
ENTRYPOINT ["/app/anx_cloud_server"]
CMD ["serve"]
