FROM node:24.23.0-bookworm-slim@sha256:f3690d9da7fcdea20facb2f14f08cbd0f6e442164d8b4bae44f11e850597b48f AS web_build
WORKDIR /src/web_client
RUN npm install -g pnpm@12.31.0
COPY web_client/package.json web_client/pnpm-workspace.yaml web_client/pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile
COPY assets/images/bgimg /src/assets/images/bgimg
COPY assets/images/book_share /src/assets/images/book_share
COPY assets/fonts/SourceHanSerifSC-Regular.otf /src/assets/fonts/SourceHanSerifSC-Regular.otf
COPY web_client/ ./
RUN pnpm build

FROM dart:3.14.2@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591 AS server_build
WORKDIR /src/server
COPY packages/anx_sync_core/pubspec.yaml /src/packages/anx_sync_core/pubspec.yaml
COPY server/pubspec.yaml server/pubspec.lock ./
RUN dart pub get --enforce-lockfile
COPY packages/anx_sync_core/lib /src/packages/anx_sync_core/lib
COPY server/bin ./bin
COPY server/lib ./lib
RUN mkdir -p /app && dart compile exe bin/server.dart -o /app/anx_cloud_server

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get -o Acquire::Retries=3 update \
    && apt-get install -y --no-install-recommends libsqlite3-0 ca-certificates curl \
       poppler-utils poppler-data fonts-noto-cjk libmobi-tools util-linux \
       tesseract-ocr tesseract-ocr-eng tesseract-ocr-chi-sim tesseract-ocr-chi-tra \
       python3 python3-venv libgomp1 libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 65532 anx && useradd --no-create-home -u 65532 -g 65532 -s /usr/sbin/nologin anx \
    && install -d /app /models && install -o 65532 -g 65532 -m 0700 -d /data
COPY server/tool/requirements-semantic.txt /app/
RUN python3 -m venv /opt/anx \
    && /opt/anx/bin/pip install --no-cache-dir --disable-pip-version-check --only-binary=:all: -r /app/requirements-semantic.txt \
    && /opt/anx/bin/python -c 'import numpy, onnxruntime, tokenizers'
COPY server/tool/semantic_search.py server/tool/rapid_ocr.py /app/
# Dart sqlite3 opens the unversioned name. Debian's runtime package ships
# the ABI soname only. Keep the loader's architecture-specific directory.
RUN set -eu; \
    sqlite="$(ldconfig -p | awk '$1 == "libsqlite3.so.0" { print $NF; exit }')"; \
    test -f "$sqlite"; \
    ln -s "$sqlite" /usr/lib/libsqlite3.so
COPY --from=server_build /app/anx_cloud_server /app/anx_cloud_server
COPY --from=web_build /src/web_client/dist /app/web
COPY assets/foliate-js/src /app/foliate-js/src

ENV ANX_DATA_DIR=/data \
    ANX_HOST=0.0.0.0 \
    ANX_PORT=8080 \
    ANX_WEB_DIR=/app/web \
    ANX_FOLIATE_DIR=/app/foliate-js \
    ANX_SECURE_COOKIE=true \
    ANX_LOCAL_WORKER=/app/semantic_search.py \
    ANX_LOCAL_PYTHON=/opt/anx/bin/python \
    HOME=/tmp LANG=C.UTF-8
USER 65532:65532
# Exercise the packaged AOT executable and FTS database as the runtime user.
# No password or test database is emitted into build logs or image layers.
RUN set -eu; \
    probe="$(mktemp -d)"; \
    /app/anx_cloud_server --data-dir "$probe" init-auth >/dev/null; \
    test -s "$probe/db/anx_cloud.db"; \
    rm -rf "$probe"
ARG REVISION=unknown
LABEL org.opencontainers.image.revision=$REVISION
EXPOSE 8080
VOLUME ["/data"]
ENTRYPOINT ["/app/anx_cloud_server"]
CMD ["serve"]
