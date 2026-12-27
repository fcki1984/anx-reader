# Anx Reader 2.1 自托管与恢复

容器运行 Dart 服务、网页和阅读引擎。手机和电脑仍可独立使用本机库。云端不依赖 WebDAV 或 Manager。旧目录仅用作一次性迁入来源。以下命令使用同一个 Compose 项目，路径为示例。当前分支仍在开发，请使用独立副本演练。

## 1. 初始化一个新库

在仓库根目录执行以下命令。后续示例均从 `deploy/cloud` 运行。

```bash
cd deploy/cloud
docker compose -p anx-cloud build
docker compose -p anx-cloud run --rm anx-cloud init-auth
```

妥善保存只显示一次的主密码。已有书库请勿重新初始化。恢复灾备时直接转到第 4 节。容器使用 UID 和 GID 65532，需能读取迁入源、写入目标卷和备份目录。默认数据根目录为 `/data`。

容器自带文字提取、中文和英文 OCR，识别在本机运行。服务默认不会下载模型。若要在会话中使用本地语义检索，可以把客户端已校验的 `model.onnx`、`tokenizer.json` 放入只读模型卷的 `bge` 或 `e5` 子目录，并为 Compose 设置 `ANX_LOCAL_ENCODER=bge` 或 `e5`。启动检查两份文件是否存在，实际运行时再核对[摘要](../../server/tool/semantic_search.py)。云端没有模型时使用关键词检索。请单独备份所用模型、部署配置和反代文件。

生产环境仅通过 HTTPS 登录。若需要按来源限制登录失败次数，令代理覆盖 `X-Real-IP`，并把容器直接看到的宿主机网关地址单独赋给 `ANX_TRUSTED_PROXY`，不能填客户端地址或一段网段。服务只接受来自这一地址的覆盖值。未配置时按直接连接的 IP 计数。

## 2. 可选的一次性迁入

先停掉旧库写入或取一致的独立快照。仅挂载副本，保留原库。目标须为尚无用户数据的库。不要把本机 ZIP 和旧目录依次覆盖进同一目标。

```bash
docker compose -p anx-cloud run --rm \
  -v /srv/anx-source/anx:/import_src:ro \
  anx-cloud import --from-anx-dir /import_src --dry-run
```

如需迁入 2.0.17 的本机 ZIP，将上面及下面的挂载改为 `-v /srv/anx-source:/import_src:ro`，并将路径选项改为 `--from-local-backup /import_src/AnxReader-Backup.zip`。也可以指定解压目录。ZIP 需要临时解压空间。它只含当时导出的内容，通常没有 AI 会话、聊天附图及仅在远端保存的书籍。旧设备的权限和服务密钥不随普通设置带入。

预览不打开目标库。核对书名、总秒数、笔记、会话、分类数量、退役设备、`warnings`、`missingBookFiles` 和 `missingCoverFiles`。有错误先处理再预览。仅有进度和书目的旧漫画会标记「缺原件」，备份清单会单列这些记录。后来导入相同内容的 CBZ 即可补齐，保留原进度。其他缺少原件的书请先补齐再生成整库灾备。忽略 `--confirm` 永远只预览。

确认时使用这一次报告里的 64 位 `fingerprint`。重新读取源后指纹不同会停止。建议使用默认复制，便于两边独立保留。仅永久只读且同一文件系统的源才适合 `--link-mode hardlink`，修改硬链接任一端会影响另一端。无法链接时回退到复制，ZIP 始终复制。

```bash
docker compose -p anx-cloud run --rm \
  -v /srv/anx-source/anx:/import_src:ro \
  anx-cloud import --from-anx-dir /import_src --confirm "$FINGERPRINT"
```

核对 `applied` 为真。重复提交相同输入返回 `alreadyApplied`，不会重新覆盖书架。写入中断后，先重新预览再用同一目标重试。大文件可能已经保存，未完成的数据库事务不会发布部分书目。

## 3. 启动与检查

```bash
docker compose -p anx-cloud up -d
curl --fail --silent --show-error http://127.0.0.1:8080/api/health
```

示例只绑定本机端口。配置 [Nginx HTTPS 反代](nginx.conf.example) 后，从浏览器登录，抽查几本书的正文、封面、阅读进度、时长、想法、对话和可用附件。核对跨设备续读及空机恢复前保留旧库的独立副本。

## 4. 备份与换机恢复

网页「立即 SQLite 热备份」和命令行 `backup` 只保存数据库。**整库恢复请在服务器执行 `backup --to`。** 使用可信的私有目录，不要把备份置于网站根目录。备份包含登录配置和用于解密服务配置的密钥，清单校验文件完整性，不加密备份。建议在受保护的独立磁盘另存一份。

备份前等上传完成，避免同时改密码、服务配置或清理文件。以下示例中，宿主机目录 `/srv/anx-recovery` 需预先存在且容器可写。`snapshot-01` 必须尚未创建。

```bash
docker compose -p anx-cloud run --rm \
  -v /srv/anx-recovery:/recovery \
  anx-cloud backup --to /recovery/snapshot-01
```

核对目录中有 `manifest.json`、`db/anx_cloud.db`、被引用的原件、封面、附件和资源。配置过主密码时须有 `auth.json`，有加密服务配置时须有 `secrets/services.key`。请整目录保存。仅存于未联网设备上的材料、未上传的原件和草稿不在其中。

恢复需要一个全新目录。将快照只读挂载，先保留原卷。在原主机演练前停止现有容器，避免在确认前有设备写入。

```bash
docker compose -p anx-cloud stop anx-cloud
docker compose -p anx-cloud run --rm \
  -v /srv/anx-recovery:/recovery:ro \
  anx-cloud --data-dir /data/restored-01 restore --from /recovery/snapshot-01
```

校验通过才会出现 `/data/restored-01`。缺件、清单不全、文件内容变化、服务密钥不匹配或目标已存在时停止。恢复成功后，给本目录的 `.env` 新增或更新一行 `ANX_DATA_DIR=/data/restored-01`，保留其他配置。再次按第 3 节启动。确认服务所用目录，可运行 `docker compose -p anx-cloud config`。保留书库身份，首次打开生成新的恢复代次，各端须重新登录。确认本机待传修改前不要清除旧副本。

如需回到原卷，先停止容器，把 `ANX_DATA_DIR` 改回原值后重启。恢复期间产生的修改留在所选库中，两边不会自动互相覆盖。
