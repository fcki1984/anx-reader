# Anx Reader 2.1.x 开发计划（云端中枢 + 全功能 1:1 Web 复刻 + 去除 WebDAV）

> 本文保留分支早期 M1–M4 范围以便核对。现行取舍见[接手计划](reading-2.1-takeover.md)。禁止据此直接迁入真实书库或停旧服务。

## Goal Description

将个人自用分支的 Anx Reader 全面重构为**自托管云端中枢架构（方案 B）**：

1. **云端即阅读器、云端即唯一数据中心**：在现有云端 VPS 上运行单一 **Dart 服务端**（`shelf` + `sqlite3` WAL + 内容寻址文件库），直接托管 **TypeScript + Vite + React Web 阅读端**，并向 Android / Windows 提供轻量增量同步（`push` / `pull?since=seq` + SSE 实时推送 + Blob 按需下载与秒传）。
2. **VPS 同机零上传迁入**：针对你当前在 VPS 上运行的 [`anx-calibre-manager`](https://github.com/ptbsare/anx-calibre-manager) 目录结构（`/webdav/<user>/anx/`），提供**同机只读转换工具**，支持直接读取 `sync_v2/`、`database7.db`、`data/file/`、`data/cover/`、`data/font/`、`data/bgimg/` 并可选 `hardlink` 模式，秒级完成 GB 级书库迁移，彻底避免从本地慢速上传。
3. **彻底去掉 WebDAV**：在 M2 升级 Android / Windows 客户端时**直接移除 WebDAV 同步层与相关依赖**，不保留双同步栈；旧设备先做本地备份，安装 2.1.0 新客户端后填写云端地址和主密码即可直接拉取云端书库投入使用。
4. **Web 端完整复刻设备端设计与全部功能**：从 M1 第一行样式开始就 1:1 还原设备端的 [`ReaderPalette`](../lib/utils/reader_palette.dart#L5) 6 套主题配色 / 纯黑 OLED / 墨水屏、[`AnxUi`](../lib/utils/anx_ui.dart#L5) 字阶圆角与 [`HomePage`](../lib/page/home_page.dart#L250-L345) 响应式五栏壳（书架、统计、AI、笔记、设置），并按 **M1 → M2 → M3 → M4** 四个紧凑里程碑全速补齐 EPUB / PDF / CBZ 漫画 / 统计 / 笔记中心 / AI 伴读 / 双语翻译 / 朗读 / 全库检索与完整设置同步。

```mermaid
flowchart LR
  subgraph VPS_Legacy["VPS 现有目录（只读一次性迁入）"]
    ACM["/webdav/&lt;user&gt;/anx/<br/>sync_v2/ · database7.db · data/"]
  end

  subgraph Core["共享纯 Dart 核心 (packages/anx_sync_core)"]
    HLC["HLC · SyncKeyBuilder · ThoughtVersions<br/>NoteExcerpts · 字段级合并器"]
  end

  subgraph Cloud["Anx Cloud 单容器服务 (server/, 127.0.0.1:8080)"]
    Auth["鉴权<br/>Web Cookie / 设备可吊销 Token"]
    BizAPI["业务 API + 服务端代理<br/>书架·阅读·笔记·统计·AI·翻译·TTS·FTS5"]
    SyncAPI["增量同步 + SSE<br/>pull · push · blobs · /api/events"]
    DB[("anx_cloud.db<br/>SQLite WAL + FTS5 + change_log")]
    Blobs[("blobs/<br/>SHA-256 书籍·封面·字体·背景图")]
  end

  subgraph Clients["多端（HTTPS via Nginx）"]
    Web["Web 端 (React+TS+Vite)<br/>1:1 复刻视觉 + 全部功能<br/>复用 assets/foliate-js"]
    And["Android 2.1.0<br/>纯 Anx Cloud 增量同步（无 WebDAV）"]
    Win["Windows 2.1.0<br/>纯 Anx Cloud 增量同步（无 WebDAV）"]
  end

  ACM -. "同机 import_library<br/>(hardlink/copy 零上传)" .-> Cloud
  Web -- "Cookie + REST/SSE" --> Auth
  And -- "Bearer Token + Delta Sync/SSE" --> Auth
  Win -- "Bearer Token + Delta Sync/SSE" --> Auth
  Auth --> BizAPI --> DB
  BizAPI --> Blobs
  Auth --> SyncAPI --> DB
  SyncAPI --> Blobs
  Core -. "编译期唯一源码" .- Cloud
  Core -. "M2 统一引用" .- And
  Core -. "M2 统一引用" .- Win
```

---

## User Review Required

> [!IMPORTANT]
> **与 2.0.17 零冲突并行策略**
> - **M1 阶段**严格只新增独立目录（`packages/anx_sync_core/`、`server/`、`web_client/`、`deploy/cloud/`），**不触碰仓库现有 `lib/`、`pubspec.yaml`、`assets/foliate-js/`**，现在即可直接开始开发并上线 VPS 试读，与正在开发的 2.0.17 完全隔离。
> - **M2 阶段**待 2.0.17 合入后切 `2.1.0` 分支，再执行客户端 WebDAV 移除与 `Anx Cloud` 接入。

> [!WARNING]
> **直接去掉 WebDAV 与停用 `calibre-web` / `anx-calibre-manager` 后的切换流程**
> - 在 VPS 上用 `anx_cloud_server import --from-anx-dir /webdav/<user>/anx --link-mode hardlink` 一次性零上传导入现有全量书库后，完成对账、灾备和恢复验证，并经用户确认后才可停掉旧 `calibre-web` / `anx-calibre-manager` 容器。
> - 后续新书直接经 Web 端拖拽上传、手机/电脑客户端导入，或 VPS 本地 `anx_cloud_server import-file` 入库，不再维护 Calibre 桥接。

> [!IMPORTANT]
> **全功能复刻的分阶段交付纪律**
> 设备端目前沉淀了约 644 个 Dart 文件（含 EPUB/PDF/CBZ 三套阅读器、AI 伴读工作台、双语翻译、TTS、统计热力图、笔记中心与 15+ 设置子页）。为了避免做成“两个月看不到可运行界面”的巨型半成品，计划采用 **4 个连续且每个都可真库运行的里程碑**：
> - **M1（2.0.17 期间即可完成）**：共享核心 + Dart 云端服务 + VPS `anx/` 零上传导入 + **Web 1:1 视觉底座 + 书架全貌 + 完整 EPUB 阅读器（含段评与冲突、排版、目录/搜索/摘录卡）+ 设置页基础**；
> - **M2（2.0.17 合入后）**：Android / Windows **彻底移除 WebDAV**，切换纯 `Anx Cloud` 增量同步（含书籍、进度、笔记段评、时长、分组标签、AI 会话、阅读记忆与偏好），实现三端实时闭环；
> - **M3（2.1.1）**：Web 端补齐 **PDF 阅读器、CBZ 漫画架与阅读器、统计页（热力图/图表/排行/时长编辑）、笔记中心页**；
> - **M4（2.1.2）**：Web 端补齐 **AI 伴读工作台与书内问书、划词与平行双语翻译、TTS 朗读、全库 FTS5 搜索、完整设置页同步**，达成设备端全功能 1:1 复刻。

---

## Proposed Changes

---

### 组件 1（M1）：共享纯 Dart 同步核心（`packages/anx_sync_core/`）

零 Flutter / 零 SQLite 依赖的纯 Dart 包，M1 先由 `server/` 使用并通过跨包黄金测试集与 [`lib/service/sync/v2/`](../lib/service/sync/v2) 逐项对拍，M2 由根 Flutter 工程直接 path 引用成为全仓唯一合并核心。

#### [NEW] `packages/anx_sync_core/pubspec.yaml`
- 仅依赖 `crypto`、`path`。

#### [NEW] `packages/anx_sync_core/lib/src/`
- `hlc.dart`：承接 [`HlcTimestamp`](../lib/service/sync/v2/hlc.dart#L8) 与 `HlcClock`。
- `note_excerpts.dart` & `thought_versions.dart`：承接 [`NoteExcerpts`](../lib/models/note_excerpts.dart#L39) 与 [`ThoughtVersions`](../lib/service/sync/v2/thought_versions.dart#L9)（多版本段评 CRDT、`combineAppends`、冲突检测与保留）。
- `sync_keys.dart` & `sync_records.dart`：承接 [`SyncKeyBuilder`](../lib/service/sync/v2/sync_v2_models.dart#L17)、[`NoteReference`](../lib/models/book_note.dart#L5)、段评类型解析（`BookNote.thoughtPrefix` / `replyTo` / `isAiThought`）及全部核心实体模型（Book / Note / Group / Tag / BookTag / Theme / ReadingTime / OptionalModule）。
- `record_merger.dart`：导出确定性单记录合并函数（`mergeBook`、`mergeNote`、`mergeGroup`、`mergeTag`、`mergeBookTag`、`mergeTheme`、`computeReadingTotal`），与现有 [`SyncV2Merger`](../lib/service/sync/v2/sync_v2_merger.dart#L50) 语义 100% 一致。

---

### 组件 2（M1 起建，M3/M4 按模块扩接口）：Dart 自托管云端服务（`server/`）

单一原生 AOT 二进制（`dart compile exe`），统一负责认证、SQLite WAL 主库、内容寻址文件库、业务 API、增量同步、SSE 实时广播、VPS 本地转换导入、以及 M3/M4 的服务端能力（CBZ 按页解档、FTS5 全文检索、AI/翻译/TTS 代理）。

#### [NEW] `server/pubspec.yaml`
- 依赖：`anx_sync_core`、`shelf`、`shelf_router`、`sqlite3`、`crypto`、`archive`、`xml`、`path`、`uuid`、`http`（供 M4 服务端代理 AI / 翻译 / 在线 TTS）。

#### [NEW] `server/lib/db/schema.dart` & `cloud_database.dart`
- 数据库开启 `WAL`、`foreign_keys=ON`、`busy_timeout=5000`；所有写事务经单进程串行执行，确保 `server_seq` 严格单调无间隙。
- **一次性建齐 M1–M4 所需全部表**（避免后续反复迁移表结构）：
  - **系统与鉴权**：`server_meta`、`devices`（独立设备 Token 哈希与 `revoked_at_ms` 吊销时间）、`web_sessions`（HttpOnly Cookie 会话）。
  - **文件存储**：`blobs`（`sha256` 主键、`md5` 索引、`kind` 区分 `book / cover / font / bgimg / note_thumb`、`ext`、`size_bytes`、`mime_type`、`rel_path`）。
  - **核心阅读库**：`books`（`book_key` 主键，含 `file_md5`、`file_sha256`、`cover_sha256`、`format` 标记 `epub/pdf/cbz/mobi/txt`、三域独立 HLC、`deleted_at_ms`、`server_seq`）、`notes`（`note_key` 主键，含 `thought_versions_json`、`excerpt_sources_json`、`reference_json`、四域独立 HLC、`server_seq`）、`groups`、`tags`、`book_tags`、`themes`（全部独立规范化表，不再沿用客户端历史 `tb_styles` 哨兵行）。
  - **阅读统计**：`reading_time_counters(device_id, book_key, date, seconds, server_seq)`、`reading_time_cleared(writer_device_id, book_key, date, cleared_seconds, server_seq)`。
  - **同步与幂等**：`change_log(seq, entity_type, entity_key, source_device, summary_json, created_at_ms)`、`push_idempotency(idempotency_key, device_id, response_json, created_at_ms)`。
  - **M3/M4 扩展数据（M1 即建表并在导入时保留源数据，零丢数据）**：
    - `ai_sessions` & `ai_messages`（对话元数据、按书关联 `book_key`、置顶/归档、消息分支 `parent_id`、引文证据 JSON、HLC、`server_seq`）；
    - `reading_data_items`（书籍记忆/章节摘要、角色、阅读技能、本书读法、分章规则、正文替换规则、OCR 校正、个人记忆、主题阅读记录）；
    - `user_preferences`（按组存储外观配色、默认排版、AI/翻译/朗读服务配置与密钥、主设备设置，服务端明文落盘在受保护卷中，不再经前端暴露密钥）；
    - `fts_passages`（SQLite `FTS5` 虚拟表，供 M4 全库正文 + 笔记 + 会话秒级检索）。

#### [NEW] `server/lib/import/anx_dir_importer.dart` & `server/bin/import_library.dart`
专门针对你 VPS 上现有 `/webdav/<user>/anx/` 结构设计：
- **精确识别源目录真实布局**：
  - `sync_v2/devices/<deviceId>/manifest.json` & `state.json`；
  - `sync_v2/devices/retired.json` 与 `sync_v2/retired/<deviceId>-<stateHash>.json`；
  - `sync_v2/devices/<deviceId>/ai_history.json`、`reading-<kind>.json`、`preferences-<group>.json`、`settings.json` 及 `sync_v2/settings_source.json`；
  - `database7.db`（自动比对补齐仅存在于旧库/Calibre 推书而尚未进入 `sync_v2` 的书籍与封面）；
  - `data/file/`、`data/cover/`、`data/font/`、`data/bgimg/`。
- **同机零上传、秒级转换**：
  - `--link-mode hardlink`（同文件系统直接硬链进 `/data/blobs/`，几乎 0 额外磁盘、GB 级书库数秒完成）或 `--link-mode copy`（默认安全复制），两种模式均计算 SHA-256 + MD5 校验并**严格只读对待源 `anx/` 目录**；
  - 支持 `--dry-run` 预检：打印检测到的设备数、合并后书目数（分 EPUB/PDF/CBZ）、笔记与段评数（含待处理冲突数）、总阅读秒数、AI 会话数、以及缺文件/仅在 `database7.db` 中的差异明细；
  - 同工具也兼容 `--from-local-backup <dir>` 作为备用入口。

#### [NEW] `server/lib/storage/blob_store.dart` & `server/lib/routes/`
- **M1 核心 API**：
  - 认证与设备：`POST /api/auth/login`（Cookie 或设备 Token）、`POST /api/auth/logout`、`GET /api/auth/me`、`GET/PATCH/DELETE /api/devices`。
  - 书架与文件：`GET /api/books`、`POST /api/books/import`、`GET/PATCH/DELETE /api/books/:key`、`POST /api/books/:key/restore`、`PATCH /api/books/:key/progress`、`POST /api/books/:key/reading-time`、`GET /api/books/:key/file/:fileName`（**保留原扩展名以兼容 `foliate-js` 格式探测**，支持 HTTP `Range` / `206` / `ETag`，并保留 `/api/books/:key/file` 别名）、`GET /api/books/:key/cover`、`GET/POST/DELETE /api/fonts`、`GET/POST/DELETE /api/bgimgs`。
  - 笔记与段评：`GET /api/books/:key/notes`、`GET /api/notes`（跨书筛选）、`PUT/DELETE /api/notes/:noteKey`、`POST /api/notes/:noteKey/resolve-conflict`。
  - 分组/标签/主题/偏好：`GET/PUT/DELETE /api/groups|tags|themes`、`PUT /api/books/:key/tags`、`GET/PATCH /api/preferences`。
  - 增量同步与 SSE：`GET /api/sync/status`、`GET /api/sync/pull?since=<seq>`、`POST /api/sync/push`、`POST /api/blobs/check`、`HEAD/GET/PUT /api/blobs/:sha256`、`GET /api/events?since=<seq>`。
  - 运维热备：`POST /api/admin/backup`（SQLite `VACUUM INTO` 热备）。
- **M3 新增 API**：
  - `GET /api/statistics`（按日/周/月/年/全部汇总热力图、时段柱状图、单书排行）与 `PATCH/DELETE /api/reading-time`（时长明细编辑）；
  - `GET /api/comics/:key/manifest` & `GET /api/comics/:key/page/:index`（服务端用 `archive` 按页解档 CBZ 并做缩略图/原图缓存，浏览器秒翻漫、绝不整册下载）。
- **M4 新增 API**：
  - `POST /api/ai/chat/stream`（SSE 流式代理调用用户在设置中配置的 OpenAI / Anthropic / Gemini 供应商，保护 API Key 不下发前端且规避 CORS）、`GET/PUT/DELETE /api/ai/sessions`、`GET/PUT /api/reading-data/:kind`；
  - `POST /api/translate`（代理调用 AI / DeepL / Google / Microsoft 翻译并缓存）；
  - `POST /api/tts/synthesize`（代理在线 TTS 返回音频流）；
  - `GET /api/search?q=&scope=`（服务端 SQLite FTS5 全库正文、书目、笔记、会话检索 + 后台 EPUB/PDF 文本建索引任务）。

---

### 组件 3（M1 落地核心 + M3/M4 补齐全功能）：Web 端 1:1 复刻设备端设计与功能（`web_client/`）

技术栈：`TypeScript` + `Vite` + `React 19` + `Tailwind CSS v4` + `@tanstack/react-query` + `react-router-dom` + `lucide-react` + `recharts`（M3 统计图表）+ `pdfjs-dist`（M3 PDF 阅读）。

#### 3.1 1:1 视觉设计系统复刻（M1 第一步即落地）
#### [NEW] `web_client/src/theme/readerPalette.ts` & `theme.css`
- 精确移植 [`lib/utils/reader_palette.dart`](../lib/utils/reader_palette.dart#L5-L198) 的全部 6 套专属色板（`pine`、`indigo`、`clay`、`violet`、`sea`、`amber`）的亮/暗 15 个色值 + 专属阅读纸色/墨色 `readingColors(dark)`，以及 [`lib/utils/color_scheme.dart`](../lib/utils/color_scheme.dart#L14-L32) 的 **纯黑 OLED 模式** 与 **墨水屏 E-Ink 模式**（纯白底、纯黑字/边框、零动画），映射为完整 CSS Variables（`--md-primary`、`--md-surface`、`--md-surface-container`、`--md-primary-container`、`--md-on-surface-variant`、`--md-outline-variant` 等）。
- 精确移植 [`lib/utils/anx_ui.dart`](../lib/utils/anx_ui.dart#L5-L40) 的几何与排版 Token：圆角 `panelRadius: 18px`、导航栏 `20px`、图标 `24/22/18px`、最小触控 `48×48px`、完整字阶与中文字体栈（兼容 `SourceHanSerif` 阅读字体）。
- **1:1 复刻 [`HomePage`](../lib/page/home_page.dart#L250-L395) 响应壳**（`AppShell.tsx`）：
  - 宽屏（`> 600px`）：左侧浮空圆角 `20px`、`margin: 16px`、`surfaceContainer` 底色的 `NavigationRail`，顶部 Anx Logo，底部对齐 5 项一级导航（**书架、统计、AI、笔记、设置**，支持像设备端一样在设置里开关显示项）；
  - 窄屏（`<= 600px`）：底部 Material 3 `NavigationBar`（支持滚动自动隐藏），AI 页滑入展示；
  - 同步遵循系统与设置里的“减少动画 / 墨水屏模式”。

#### 3.2 `foliate-js` 零分叉同源桥接（M1）
#### [NEW] `web_client/public/reader-frame.html` & `web_client/src/reader/foliateBridge.ts`
- 开发态 Vite 中间件直挂仓库根 [`assets/foliate-js/`](../assets/foliate-js) 到 `/foliate-js/`，生产态由 Docker 打包同源服务。
- 在 `reader-frame.html` 注入 ~30 行 `window.flutter_inappwebview.callHandler` 垫片（带同源 `origin` 与随机 `frameToken` 校验），零改动直接驱动 [`assets/foliate-js/src/book.js`](../assets/foliate-js/src/book.js#L1717-L1720) 的全部功能：翻页（分页/滚动/仿真/无动画）、双栏、竖排、CFI 精确定位、高亮与段评气泡渲染、脚注弹窗、插图点击放大、阅读聚焦、正文替换、双语对照（`parallel.js`）及 TTS 高亮（`tts.js`）。

#### 3.3 功能复刻对照表（M1 → M3 → M4 路线清晰可核对）

| 设备端模块 | 交付里程碑 | 1:1 复刻范围 |
| --- | --- | --- |
| **登录与五栏外壳** | **M1** | 密码登录、6 套 `ReaderPalette` + OLED + 墨水屏 + 宽屏 `NavigationRail` / 窄屏 `NavigationBar` |
| **书架页** | **M1** | 继续阅读卡片、书籍/漫画分区筛选、文件夹（新建/展开/拖拽整理/排序）、标签筛选、搜索、上传/导入书籍、书籍详情与元数据编辑、回收站恢复、实时同步状态徽标 |
| **EPUB 阅读器** | **M1** | `foliate-js` 零分叉渲染；顶部/底部阅读栏；完整排版面板（字号/字重/行距/字距/段距/边距/缩进/字体选择与上传/背景图/自定义 CSS/阅读主题/翻页模式）；目录 + 书签 + 书内搜索；划词菜单（复制、高亮、写想法与楼中楼段评、离线冲突版本解决、网页搜索、摘录分享卡）；脚注与大图预览；阅读聚焦与正文替换；SSE 实时跨端进度跳转提示与撤销；`visibilitychange`/`pagehide` 防丢进度与精准时长计费 |
| **设置页（基础 + 设备）** | **M1** | 外观配色与主题模式、导航栏显隐、阅读默认样式、自定义字体管理、云端设备列表与 Token 吊销、一键 SQLite 热备份 |
| **阅读统计页** | **M3** | 年度热力图、周/月/年/总览切换、阅读时长柱状/趋势图、书籍阅读排行、单书详情与每日时长编辑 |
| **笔记中心页** | **M3** | 跨书笔记列表、按书/类型/颜色/标签/关键词筛选、段评楼中楼查看与冲突处理、导出 Markdown/JSON/CSV、点击引文直跳阅读页精准 CFI |
| **PDF 阅读器** | **M3** | `pdf.js` + HTTP Range 流式加载、目录/缩略图/页内搜索、单双页与缩放、文本高亮与框选区域批注（与设备端坐标/缩略图互认） |
| **CBZ 漫画架与阅读器** | **M3** | 独立漫画架、服务端按页流式出图、单双页/左右翻向/长条漫/缩放/裁分半页、进度与设备端互通 |
| **AI 伴读和书内续聊** | **M4** | 全局 AI 对话页（最近/按书/置顶/归档/搜索/导出）+ 阅读页右侧分屏/底部面板续聊，按需查书和笔记；回答带可点击引文回跳原位；流式输出；自定义模型/供应商（服务端代理保护 Key）、角色、按需技能、工具、个人记忆、保留原文的上下文压缩 |
| **翻译与平行双语** | **M4** | 划词译文、点句查看、左右/上下平行双语（复用 `foliate-js/src/parallel.js`）、译名表、服务端代理与译文缓存 |
| **TTS 朗读** | **M4** | 复用 `foliate-js/src/tts.js` 逐句高亮与跨章播放、支持在线 TTS（服务端代理）与浏览器语音、语速/音量/定时停止 |
| **全库搜索 & 全量设置同步** | **M4** | 服务端 SQLite FTS5 全库正文/书名/笔记/会话检索；全部偏好设置跨 Web/Android/Windows 自动同步 |

---

### 组件 4（M1）：Docker 单容器部署与 Nginx（`deploy/cloud/`）

#### [NEW] `deploy/cloud/Dockerfile`
- 多阶段构建：Node 22 编译 `web_client/dist` → Dart 3.x `dart compile exe` 编译 `anx_cloud_server` → `debian:bookworm-slim`（`libsqlite3-0`，非 root UID `65532`），内置 Web 静态文件与仓库 `assets/foliate-js/`。

#### [NEW] `deploy/cloud/compose.yaml` & `nginx.conf.example` & `README.md`
- 仅监听 `127.0.0.1:${CLOUD_PORT:-8080}:8080`，挂载持久化数据卷 `/data` 与可选 VPS 本地导入卷（`--from-anx-dir` 转换时只读挂载现有 `/webdav/<user>/anx:/import_src:ro`）。
- `nginx.conf.example` 完整配置 HTTPS 反代、`client_max_body_size 2g` 及 `/api/events` SSE 零缓冲透传。

---

### 组件 5（M2，2.0.17 合入后执行）：移除 WebDAV，Android / Windows 切换至纯 Anx Cloud

#### [MODIFY] `pubspec.yaml`
- 新增 `anx_sync_core: { path: packages/anx_sync_core }`；
- **移除** `webdav_client` 依赖（并清理 `third_party/webdav_client/`，同步确认无其他代码引用）。

#### [DELETE] 旧 WebDAV 同步层与专属 UI（确保客户端彻底单栈）
- 删除：`lib/service/sync/webdav_client.dart`、`lib/service/sync/account_sync_client.dart`、`lib/service/sync/sync_client_base.dart`、`lib/service/sync/v2/sync_v2_engine.dart`、`lib/service/sync/v2/retired_devices.dart`、`lib/service/sync/v2/legacy_library.dart`、`lib/service/sync/v2/settings_source.dart`、`lib/service/sync/v2/settings_source_view.dart`、`lib/widgets/settings/webdav_switch.dart`、`lib/widgets/bookshelf/legacy_sync_permissions.dart`、`lib/widgets/bookshelf/settings_source_tile.dart`、`deploy/webdav/`（可在确认停用旧服后移除，或归档）。
- 保留并迁移到 `anx_sync_core` 或云端同步复用的纯本地辅助：`SqliteSnapshotCodec`（改为增量读写适配）、`SyncMetaStore`、`ReadingTimeCheckpoint`、`SyncDirtyTracker`、`SyncChangeMonitor`、`SyncBookChange`、`SyncV2Report`、`ThoughtConflicts`、`DeletionReview`。

#### [NEW] `lib/service/sync/cloud/`
- `cloud_sync_client.dart`：封装 HTTPS + 设备 Bearer Token 鉴权、Pull/Push、Blob 秒传探测与流式下载（支持 `CancelToken` 与进度回调）、SSE 订阅（前后台自动停启与重连）。
- `cloud_sync_engine.dart`：
  - 基于本地 `cloud_last_seq` 游标与脏记录快照，实现**亚秒级增量双向同步**；
  - 覆盖核心书库（书、进度、笔记与段评冲突、时长、分组、标签、主题）以及扩展模块（AI 会话、个人记忆、字体、偏好设置）；
  - 书籍原件保持按需下载（封面自动拉取，书文件打开时流式下到本地并校验 SHA-256），导入新书时先按 SHA-256 查云端秒传去重。

#### [MODIFY] `lib/enums/sync_protocol.dart`、`lib/service/sync/sync_client_factory.dart`、`lib/providers/sync.dart`、`lib/page/settings_page/sync.dart`
- 简化同步设置页为**单入口「云端同步（Anx Cloud）」**：输入自托管 URL 与主密码（登录换取本机独立设备 Token 后即刻丢弃明文密码）、查看同步状态与最近 30 条分模块报告、管理全部已连设备并支持吊销、查看/释放本机书籍缓存。
- 新装客户端空库首次登录时，自动走 `pull?since=0` 全量拉取书目/封面/进度/笔记/时长/AI 会话/设置，开箱即用。

---

## Verification Plan

每个里程碑均需自动化测试通过 + 实测证据齐全后才进入下一阶段。

### Automated Tests

1. **M1 — 共享核心与跨包对拍**
   ```bash
   cd packages/anx_sync_core && dart test -r expanded
   ```
   - 覆盖 HLC、三域书籍合并、`ThoughtVersions` 离线冲突/追加合并、G-Counter 时长扣减与恢复，并用黄金测试用例核对与原 [`lib/service/sync/v2/`](../lib/service/sync/v2) 结果 100% 一致。

2. **M1 — Dart 云端服务与 VPS `anx/` 导入回归**
   ```bash
   cd server && dart test -r expanded
   ```
   - 覆盖认证与单设备吊销、SQLite WAL 串行事务、Pull/Push 增量游标与幂等重试、SSE 广播、Blob `Range`/`304`/断传清理、`VACUUM INTO` 热备；
   - **专门模拟 `anx-calibre-manager` 目录测试**：构造同时包含 `sync_v2/devices/*`、`sync_v2/retired/*`、`database7.db`（含仅存在于 Calibre 推书中的额外书籍）、`data/file/`、`data/cover/`、`data/font/`、`ai_history.json` 的合成 `anx/` 目录，分别验证 `--dry-run`、`--link-mode hardlink`、`--link-mode copy`，逐条核对合并数据、逐字节核对文件 SHA-256，并断言源目录 0 改动。

3. **M1/M3/M4 — Web 端类型检查、单测与端到端浏览器验收**
   ```bash
   cd web_client && pnpm typecheck && pnpm test && pnpm build
   ```
   - Vitest 单测：`ReaderPalette` 6 套色板/OLED/E-Ink 切换、`foliateBridge` 同源消息鉴权与超时、进度防抖与离页上报、阅读时长暂停、段评冲突 UI；
   - Playwright E2E（连本地真实编译启动的 Dart server + 导入样本 EPUB/PDF/CBZ）：
     - **M1**：登录 → 书架 5 栏壳（宽屏/窄屏切换 + 主题切换）→ 打开 EPUB → 翻页/改排版/跳转目录 → 刷新回到精确 CFI → 划词高亮与楼中楼段评 → 外部模拟手机 `push` 进度后 1 秒内弹出跳转提示并可撤销 → 离线冲突段评展示与解决；
     - **M3**：统计热力图与时长编辑、笔记中心筛选/导出/回跳原位、PDF 流式打开与区域批注、CBZ 漫画逐页加载无整册下载；
     - **M4**：模拟 LLM 端点验证 AI 流式问书与引文跳转、平行双语对照、TTS 高亮、FTS5 全库检索。

4. **M2 — 客户端 WebDAV 清理与三端全链路自动化回归（2.0.17 合入后）**
   ```bash
   flutter analyze && flutter test test/service/cloud_sync_test.dart -r expanded
   ```
   - 断言仓库内无残留旧 WebDAV 同步调用；
   - 启动本地真实 Dart 服务端 + 两个独立 Flutter 测试进程（模拟 Android A 与 Windows B）+ 模拟 Web 写入，复刻 250 本书基准：
     - 验证三端进度往返、段评离线冲突保留、阅读时长累加与中断恢复、新书按需下载与秒传去重、单设备吊销立即 401；
     - 计量纯进度双向同步流量与请求数（验收标准：单端推送 ≤ 2 请求、HTTP 总字节 < 2 KB，显著优于 2.0.16 WebDAV 的 487 KB）。

### Manual Verification

- **M1 上线 VPS 实测（不改动现有手机/电脑 2.0.17 客户端）**：
  1. 在 VPS 上用只读卷挂载现有 `anx-calibre-manager` 的 `/webdav/<user>/anx`，先跑 `import --dry-run` 核对书数、笔记数、阅读时长与差异；
  2. 正式执行 `--link-mode hardlink`（或 `copy`）秒级导入到 `anx_cloud_data` 卷并拉起容器，配置 Nginx HTTPS；
  3. 用电脑浏览器和手机浏览器登录，对照当前设备端实际检查视觉配色、书架、EPUB 翻页/排版/段评/目录与多标签页实时进度同步。
- **M2 切换 2.1.0 新客户端实测**：
  1. 先在 Android / Windows 旧客户端做好本地备份；
  2. 安装 2.1.0-alpha 新客户端，输入云端域名与主密码注册设备并自动拉取全库；
  3. 实测手机离线阅读与写段评 → 联网自动增量同步 → 浏览器毫秒级弹出进度更新并回复段评 → Windows 立刻同步看到完整楼层与准确今日时长。
- **M3 / M4 逐版在 VPS 真实书库复验** PDF、CBZ 漫画、统计热力图、笔记中心、AI 伴读、双语翻译、朗读与全库搜索。
