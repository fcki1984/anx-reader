# Anx Reader 2.1 自托管与恢复

容器运行 Dart 服务、网页和阅读引擎。手机和电脑也可以独立使用本机库。以下命令使用同一个 Compose 项目，路径为示例。

## 1. 初始化一个新库

在仓库根目录执行以下命令。后续示例均从 `deploy/cloud` 运行。

```bash
cd deploy/cloud
docker compose -p anx-cloud build
docker compose -p anx-cloud run --rm anx-cloud init-auth
```

妥善保存只显示一次的主密码。已有书库请勿重新初始化。恢复灾备时直接转到第 3 节。容器使用 UID 和 GID 65532，需能写入目标卷和备份目录。默认数据根目录为 `/data`。

容器自带 PDF 文字提取工具和 RapidOCR 运行环境。识别模型和嵌入模型按需安装。可将客户端对应版本的 `model.onnx` 和 `tokenizer.json` 放入只读模型卷的 `bge` 或 `e5` 子目录，两款可同时安装。Compose 会从 `/models` 查找。在「设置 → 书籍索引与检索 → 本地嵌入模型」中也可主动导入已下载的两个文件，服务器按[文件大小及摘要](../../server/lib/search/semantic_model.dart)校验后保存到数据目录下的 `search-models`。反向代理须允许这一请求通过，较大的 E5 文件合计约 129.1 MiB。只读卷优先，网页只能移除当前库自己安装的副本。也可在网页点击「从 Hugging Face 下载」并确认。此操作由服务器访问 Xenova 的固定版本和官方分发地址，下载支持暂停、续传及清理未完成的文件。网络受限时使用前述离线方式。

明确选择一款后，按本书、多选或全库建立语义索引。每批可选 2、4、8、16 段，默认 4 段。默认只用关键词。已有的 `ANX_LOCAL_ENCODER=bge` 或 `e5` 可提供初始选择，网页保存的选择优先。索引按本库、恢复代次、原件和模型隔离，保存在主数据库旁的 `.semantic` 文件中，包含原文片段和向量，须与书库同等保护。模型文件与可重建的语义索引不在书库备份内。请单独保留模型、部署配置和反代文件，恢复后重新建索引。

网页默认使用 RapidOCR，在「设置 → 文字识别（OCR）」或 PDF 识别面板的「安装或检查 RapidOCR」中安装中英文模型。确认后由服务器从 `files.pythonhosted.org` 获取固定版本 1.4.4，保存在 `/data/models/rapidocr-1.4.4.whl`。离线部署也可按[固定下载地址及校验值](../../server/lib/storage/rapid_ocr.dart)事先放入数据卷，文件大小应为 14,915,192 字节。工作进程校验后只读取两个 ONNX 模型，不安装 Python 包。扫描页在云库所在机器处理。模型缺失或损坏时仍可读取原识别缓存和校正。AI 文字识别或 MinerU 需另行选择，按页或区域确认后才发送图像。

自 2.1.1 起，网页设置中的 AI 模型、翻译、朗读、联网搜索和 MinerU 对同一云库生效。MinerU 位于「文字识别（OCR）」，联网搜索位于「AI 设置 → AI 工具」。已连接的手机、电脑在下一次同步后按已开启的偏好组使用云库服务。原先在客户端配置的本机服务仍保留，可到「设置 → 同步 → 云库服务」改成「仅用本机配置」。AI、朗读、搜索、翻译与 MinerU 的密钥由服务器保管，不会明文同步到客户端。登录和同步不会自动开放联网、工具或自动调用权限。新旧客户端同时使用时，2.1.0 仍需手动选择云库服务。

生产环境仅通过 HTTPS 登录。若需要按来源限制登录失败次数，令代理覆盖 `X-Real-IP`，并把容器直接看到的宿主机网关地址单独赋给 `ANX_TRUSTED_PROXY`，不能填客户端地址或一段网段。服务只接受来自这一地址的覆盖值。未配置时按直接连接的 IP 计数。

## 2. 启动与检查

```bash
docker compose -p anx-cloud up -d
curl --fail --silent --show-error http://127.0.0.1:8080/api/health
```

示例只绑定本机端口。配置 [Nginx HTTPS 反代](nginx.conf.example) 后，从浏览器用主密码登录，导入一本书。要在手机和电脑上续读，在客户端「设置 → 同步 → 连接云书库」填写站点地址、密码和设备名，查看云书库后选择下次启动时打开它。

### 从服务器扫描导入

Compose 将部署目录中的 `./import` 只读挂载到容器的 `/import`。例如将 Compose 放在 `/root/anx-reader-cloud` 时，待导入文件放在 `/root/anx-reader-cloud/import`。已有部署需在服务的 `volumes` 中加入 `- ./import:/import:ro` 并重建容器。请只放允许当前云库读取的副本，让 UID 65532 能进入目录并读取文件，不要挂载整个数据目录。

等文件传完后，在网页「设置 → 扫描导入」手动扫描，选择要导入的文件。只列出顶层的 EPUB、PDF、MOBI、AZW3、FB2、FB2.ZIP、TXT 和 CBZ，跳过隐藏文件、链接和临时文件。单个文件最大 2 GiB，TXT 最大 32 MiB。上传时建议先使用 `.part` 后缀，完成后改名。导入会另存原件，暂时需要两份空间。核对书架后可自行清理源文件。待导入目录不纳入云库备份。

也可以从服务器上的单个文件导入书籍。以下示例把宿主机目录只读挂载到容器内。

```bash
docker compose -p anx-cloud run --rm \
  -v /srv/books:/books:ro \
  anx-cloud import-file --file /books/sample.epub
```

## 3. 备份与换机恢复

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

校验通过才会出现 `/data/restored-01`。缺件、清单不全、文件内容变化、服务密钥不匹配或目标已存在时停止。恢复成功后，给本目录的 `.env` 新增或更新一行 `ANX_DATA_DIR=/data/restored-01`，保留其他配置。再次按第 2 节启动。确认服务所用目录，可运行 `docker compose -p anx-cloud config`。保留书库身份，首次打开生成新的恢复代次，各端须重新登录。确认本机待传修改前不要清除旧副本。

如需回到原卷，先停止容器，把 `ANX_DATA_DIR` 改回原值后重启。恢复期间产生的修改留在所选库中，两边不会自动互相覆盖。
