# Anx Reader 2.1.x 自托管云端中枢部署与 VPS 零上传迁入手册

单容器内置 **Dart 云端中枢服务（SQLite WAL + 增量 Sync + SSE）**、**React + TS Web 阅读端** 与仓库同一份 **`assets/foliate-js/`**，监听宿主机 `127.0.0.1:8080`，通过 Nginx HTTPS 对外提供访问。

## 1. 构建并初始化主密码

在仓库根目录或 `deploy/cloud/` 目录执行：

```bash
cd deploy/cloud
docker compose -p anx-cloud build
docker compose -p anx-cloud run --rm anx-cloud init-auth
```

记下只显示一次的高强度随机主密码（也可以加 `--password '你的强密码'` 指定）。

## 2. 同服务器零上传导入现有 VPS `anx/` 书库

如果你在同台 VPS 上已有原 `anx-calibre-manager` / WebDAV 目录（例如 `/srv/anx-calibre/webdav/<user>/anx`）：

1. 先执行 `--dry-run` 只读预检（不写任何数据，也不改动源目录）：
   ```bash
   docker compose -p anx-cloud run --rm \
     -v /srv/anx-calibre/webdav/<user>/anx:/import_src:ro \
     anx-cloud import --from-anx-dir /import_src --dry-run
   ```
   核对输出的书目数、阅读总秒数、段评数及缺件列表。

2. 正式导入（如果源目录和 Docker 卷位于同一文件系统，可用 `--link-mode hardlink` 秒级零拷贝；跨盘请用 `--link-mode copy`）：
   ```bash
   docker compose -p anx-cloud run --rm \
     -v /srv/anx-calibre/webdav/<user>/anx:/import_src:ro \
     anx-cloud import --from-anx-dir /import_src --link-mode copy
   ```

## 3. 启动服务并配置 HTTPS 反代

```bash
docker compose -p anx-cloud up -d
curl -s http://127.0.0.1:8080/api/health
```

将 [nginx.conf.example](nginx.conf.example) 放入宿主机 Nginx 的 HTTPS `server` 块中，执行 `nginx -t && systemctl reload nginx`。随后直接用浏览器访问域名登录，即可看到完整书架并试读全部 EPUB。

验收无误后，即可停止并下线原有的 `calibre-web` / `anx-calibre-manager` 容器。

## 4. 日常热备份

无需停机，既可在 Web 端「设置 → 立即 SQLite 热备份」触发，也可在 VPS 定时执行：

```bash
docker compose -p anx-cloud exec anx-cloud /app/anx_cloud_server --data-dir /data backup
```

备份文件位于 `/data/backups/anx_cloud_<timestamp>.db`，配合 `/data/blobs/` 目录即可完整恢复全部书库。
