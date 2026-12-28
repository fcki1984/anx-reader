# Anx Reader 2.1.1 开发核对

> 此页保留 2.1.1 当时的验证结果。后续网页、云库及客户端配合调整见[网页第一阶段开发核对](reading-2.1-web-polish.md)。

## 问题界定

基线是 2.1.0+7018 的 `82eec24f`，范围见[本版计划](reading-2.1.1-plan.md)。下面记录开发工作树中的行为和本地验证。旧安装包和线上网站不会随本地改动自动更新。

7018 的配置问题可以复现。电脑先连空库，网页随后配置服务，服务保存在云端。客户端同步普通偏好时只拿到服务选择，却仍然要求在本机找到这个供应商或密钥。另一个入口需要逐端手动接受云库服务。两条路径叠加，导致网页可以使用，电脑仍提示缺配置。另有一个容易混淆的情形，服务已同步，停留在同步页却看不到状态变化。

## 云库的边界

| 操作 | 本轮行为 | 复核入口 |
| --- | --- | --- |
| 电脑连空库，网页稍后保存 AI、翻译、朗读、搜索或 MinerU | 下次同步按已启用的偏好组取一次脱敏清单。服务可直接选用，调用经原云库转发。供应商密钥、认证头不发给设备。同步页原地刷新。只有进度变化时仍走短路径。 | `test/service/cloud_service_handoff_test.dart`、`cloud_follow_services_test.dart`、`test/widgets/cloud_sync_controls_test.dart` |
| 电脑原有供应商，或希望保留不同服务 | 单机库沿用本机配置。连云后可在「设置 → 同步 → 云库服务」逐项选择「仅用本机配置」。该选择和本机密钥不会被云库覆盖，重新跟随可获取当前服务。 | `lib/service/sync/cloud/cloud_service_profile.dart`、`lib/service/sync/v2/preference_sync.dart` |
| 云端暂时不可达、撤销服务、切库或退出 | 提示暂停、缺项或重试，旧任务不得静默转发给另一个服务。旧请求遇到库或配置变化会被拦下。 | `test/service/cloud_service_profile_test.dart` |
| 选择场景模型或设定追问、记忆、压缩、两类子代理的推荐模型 | 设备可以使用云端模型选择。是否允许自动调用、联网、工具和上传内容仍由当前端决定。换到新目标才重新核对相应许可，修改无关的朗读音色不清空 AI 授权。 | `server/test/optional_models_test.dart`、`lib/service/ai/cloud_task_preferences.dart`、`lib/service/ai/ai_routing.dart` |
| 网页「设置 → 外观 → 书架外观 → 打开网页主页时显示」 | 默认为「书架（仅书籍）」，可选漫画或全部。重新进入采用保存值，返回列表保留刚才的筛选、滚动位置。晚到的设置不抢用户刚点的分类。 | `scripts/cloud_browser_shelf_home.mjs`、`server/test/shared_display_test.dart` |

实际交接使用临时空库、浏览器和独立 Flutter 目录。先同步空库，网页点选模型并保存，刷新检查不回显密钥，再触发客户端同步。通过本地模拟的上游检查实际请求里的模型、任务和服务。Chromium 与 Linux WebKit 都走过这条路径。另用 Wine 下的 Windows x64 Flutter 测试引擎和 Android 17 完整调试包核对，见下方记录。同步过程中，上一轮成功或失败的结果只留在历史里，当前状态单独显示。

旧库配置也做了一次反向核对。在 7018 网页打开合成云库并保存对话、OCR 和推理强度，停止服务后用 2.1.1 可执行文件打开同一目录。新客户端重新同步，原先保存的服务端密钥仍能完成两项本机模拟请求。客户端没有接收供应商密钥。没有执行重新导入，也没有操作正式云库。只升级服务器、仍用 7018 的客户端，会保留旧客户端的手动选择流程。

网页在「设置 → AI」管理模型和场景，在「设置 → 服务」管理翻译、语音、搜索与 MinerU。登录云库时各偏好组默认开启，已手动关闭的组维持原选择。客户端 AI 偏好组包括 MinerU，翻译、朗读、搜索各有独立偏好组。跟随云库保留本机服务原值。默认使用系统语音的设备会显示可选的云朗读服务，第一次使用仍需选择。新的联网服务不能继承先前的联网许可。搜索暂停期间也能撤销本机许可。

几个容易找错的网页入口

- 在「设置 → AI → 本浏览器的工具与技能权限」设置本浏览器允许的范围，再到会话「工具与记忆」决定本次能用什么。已经选择工具后，此处显示所选内容。
- 在「设置 → AI → 管理与试用阅读技能」或全局「AI → 角色与记忆 → 技能」查阅、试用和修改技能。
- 「设置 → 文字识别」管理 PDF 识别方式。选择 AI 时到「设置 → AI → 按用途选择模型」指定支持看图的模型。选好服务后，在 PDF 内选择页码或框选区域。
- 「设置 → 服务 → 本地嵌入模型」管理云库服务器上的 BGE、E5 和索引。这里的本地指服务器。电脑或手机离线独立使用的模型仍由所在设备管理。

另测两个操作中途收到的变化。在电脑编写本机供应商时收到同标识的云库配置，旧的保存、删除和模型测试不再作用于新服务。留在编辑页切回本机可继续写草稿。联网搜索设置开着时也会刷新当前地址，不把本机草稿带给云库。相关测试在 `test/service/cloud_ai_test.dart`、`test/widgets/cloud_search_settings_test.dart`。

## 交互和阅读路径

| 使用情形 | 修正和反例 | 复核入口 |
| --- | --- | --- |
| Android 全屏阅读、划回一半取消、连续反向、展开目录再返回 | 分开处理顶部状态栏和底部手势空间。书页退出前保留阅读样式，取消不重排。先关闭当前层。补查了 PDF、漫画、固定版式和竖排页脚遮挡，漫画取消后不保留半翻状态。 | `test/widgets/reader_route_test.dart`、`reader_drawer_test.dart`、`comic_reader_test.dart`、`integration_test/reader_motion.dart` |
| 写想法或 AI 对话，键盘弹出又收起 | 面板展开后顶部保持，收键盘把空出来的空间留给内容。首次唤起中途取消仍保留原高度，物理键盘聚焦不强行展开。嵌套菜单、草稿、恢复阅读的返回顺序单独检查。 | `test/widgets/reader_ime_integration_test.dart`、`reader_panel_geometry_test.dart`、`reader_ai_sheet_test.dart` |
| 原生阅读器的网页渲染进程退出 | 首次开书提供重试，阅读中断后从已确认的位置继续。旧页面迟到的事件不能覆盖新进度。网页翻译和外部搜索等待用户点重试，导入和索引走已有失败提示。Windows 仅在主页面进程退出时替换画面。 | `test/widgets/epub_reader_motion_test.dart`、`startup_and_stale_reader_test.dart` |
| Windows 读书、切侧栏和缩放 | 宽屏目录与讨论可在正文两侧展开。窄窗和触屏仍可进入。处理 Esc、键鼠焦点、指针滚动、重新选中同一出处及尺寸变化。设置页宽屏分类与内容并排，窄屏保留所选详情。 | `test/widgets/reader_desktop_test.dart`、`settings_desktop_test.dart` |
| 手机横屏、平板或 Windows 缩窗 | 本次开书时，Android 窗口短边至少 600、长边至少 900 个逻辑像素才复用大屏侧栏。随后调整窗口时，侧栏按可用空间停靠或覆盖，不重建书页。手机上的 AI 自动分栏同时要求宽度至少 600、高度至少 480。主动选择弹窗或分栏仍优先。 | `test/widgets/epub_reader_motion_test.dart`、`reader_desktop_test.dart`、`tablet/before2.log` 和 `tablet/after3.log` |
| 大目录、书签、同章重复命中与预览 | 延迟构建长列表。保留真实目录位置，命中相同文本时按实际位置区分。预览不记进度，主动跳转后可返回。书内刷新不丢当前笔记筛选。 | `test/widgets/reader_toc_motion_test.dart`、`reader_search_preview_cancel_test.dart`、`scripts/cloud_browser_book_navigation.mjs`、`cloud_browser_bookmarks.mjs` |
| PDF 选字、框选、开想法、取消 | 返回先收当前菜单。PDF 取消选区的通知有延迟，曾导致打开想法后快速返回要按两次。现按实际选区处理。未确认时不提前创建批注。切换工具、临时离开、重复点击保存都需保留正确的文本与位置。 | `test/widgets/pdf_selection_layers_test.dart`、`pdf_motion_test.dart` |
| 漫画最后一组双页、单页或损坏页 | 看完最后一组时按实际可见末页记进度，重开回到同组，加载失败不能当作已经读完。 | `test/widgets/comic_reader_test.dart`、网页漫画组件测试 |

## 网页逐项补查

| 功能 | 实际使用与限制 | 复核入口 |
| --- | --- | --- |
| 工具与技能 | 浏览器允许范围、会话覆盖、工具发现和调用、书目范围、技能候选、试用、恢复、变更前确认和运行记录。授权撤销后旧会话也须生效。 | `scripts/cloud_browser_assistance.mjs`、`cloud_browser_tool_revocation.mjs`、`cloud_browser_scene_permissions.mjs` |
| 伴读设置的跨端冲突 | 旧页面要求在客户端处理。网页现可展开角色、技能或记忆的待核对版本，显示实际文本、标签或一端已删除的状态。关闭或取消不写入。另一端先处理、版本不存在或名称已被占用时拒绝覆盖。保留技能仍要手动启用。已删除的记忆不会随旧记录重放而恢复。 | `server/test/shared_display_test.dart`、`scripts/cloud_browser_preference_conflicts.mjs`、`checks/companion-{chrome,webkit}.log` |
| 对话和写想法 | 补查场景开关、模型和角色切换、回复建议、会话管理、压缩管理、引用与附图草稿。另一端续聊，空闲时更新当前正文。有草稿则先保留并提示核对。 | `scripts/cloud_browser_book_sessions.mjs`、`cloud_browser_chat_drafts.mjs`、`cloud_browser_compaction.mjs`、`cloud_browser_chat_references.mjs` |
| 另选书籍查原文 | 本轮明确授权另一本书后，可独立选择关键词或指定语义模型。需要检索子代理时另行开启，只能收到这次允许的候选原文，不继承主会话或笔记权限。正文或服务发生变化时终止，下一轮不继承临时授权。 | `scripts/cloud_browser_reading_tools.mjs`、`cloud_browser_book_citations.mjs`、`server/test/library_tools_test.dart`、`cross/browser-*/flow.log` |
| 文字识别 | 现有本地 OCR 之外，可在云库机器运行 RapidOCR，或明确选用 AI、MinerU。核对当前页、范围、全书、局部框选、文字与公式、失败重试、按行校正和缓存版本隔离。AI 校对结果需另行采纳、保存。 | `server/lib/storage/rapid_ocr.dart`、`server/tool/rapid_ocr.py`、`web_client/src/reader` 下的 OCR 组件 |
| 索引与检索 | BGE 中文 512 维与多语 E5 384 维均可选。成对校验模型及分词器，支持导入、主动下载、暂停续传、按书/多选/全库和批量大小。云端独立建索引。两组改写问题已用真实模型查到原文，混合名次未必高于单独语义。 | `server/tool/semantic_search.py`、`server/test/server_test.dart`、[部署说明](../deploy/cloud/README.md) |
| 翻译和朗读 | 选文可跟随全文或单独配置，校验源语言、目标语言、要求和缓存。选文支持复制与朗读。补查 PDF 朗读、速度、音色、换服务的授权和音频缓存。 | `scripts/cloud_browser_selection_menu.mjs`、`cloud_browser_service_forms.mjs`、`cloud_browser_tts_voices.mjs` |
| 阅读、笔记和书库 | 检查 EPUB、PDF、漫画、FB2、MOBI、AZW3 的导入和查找。补查原地核对、跨书引用、旁窗更新替换规则、书内详情、笔记导出、偏好冲突和前台计时。 | `scripts/cloud_browser_import_matrix.mjs`、`cloud_browser_epub_rule_refresh.mjs`、`cloud_browser_notes.mjs`、`cloud_browser_preference_conflicts.mjs` |

### 三端实际对应关系

[共同清单](../scripts/fixtures/reading_capabilities.json)记录客户端的 23 项工具、8 项内置技能、3 种识别方式和 2 个嵌入模型。网页使用 26 项工具权限，会话管理、分章、替换各自拆开查看和写入。网页另有 Tesseract。客户端、服务端和网页分别从实际注册表、模型清单和权限定义检查对应项。核对入口见[客户端](../test/service/reading_capabilities_test.dart)、[服务端](../server/test/reading_capabilities_test.dart)与[网页](../web_client/src/__tests__/reading-capabilities.test.ts)。清单只能发现条目漂移。实际使用另以浏览器操作、服务端断言和模拟供应商收到的请求为准。

用 120 段合成原文测试「人在野外怎样确定方向」「怎样抵御严寒」，BGE 与 E5 都在语义第 2 条、混合第 3 条命中，关键词未命中。精确编号 QXZ992 在三种检索中均排第 1。见 `cross/route2-{bge,e5}.log`。网页分别走过另一本书只查关键词、用 BGE 查、用 E5 查三条流程。查到的 PDF 第 2 页可原地查看，关闭时两本书的位置都不变。这些例子不足以给出整体命中率或保证混合总排得更高。

不恢复独立问书、摘要、旧阅读指导、WebDAV、Manager 或主从设备。按既定取舍，网页保留简体中文，内嵌第三方网页译器留在客户端，浏览器的文件选择、语音缓存与锁屏能力有平台差异。旧库转换已完成，移除一次性转换和旧安装覆盖流程，日常导入与 Anx Cloud 备份恢复保留。

## 连续操作和加载开销

- **Android 16 和 17**。本地诊断页使用工程原有的路由、全屏控制、目录、面板及键盘处理代码。系统软键盘收起，两个版本的面板内容顶边都停在 118.67 dp，30 字符草稿和各自的光标位置不变，可用内容区增加。再次返回只关面板。Android 17 另走系统侧滑，打开目录时先关目录，退出中途反向并松手，书页截图与操作前一致。完成退出后才回到上一页并显示系统栏。另用本地完整调试包检查入口。软件模拟器截图不能证明真机每一帧都无阴影或卡顿。
- **长目录**。同章 500 个命中原先会一次构建 500 行，修改后 EPUB 首屏构建 12 行、PDF 构建 15 行，最后一行仍能滚到。切换页签会停下离开页的惯性滚动，返回保留原位置。另测 2,000 章的嵌套目录。Linux 调试环境下的计时有波动，只用实际构建行数和位置核对本项。
- **网页首屏**。PDF 阅读器和统计图表改为按需加载。相同打包方式下入口脚本从 2,407.83 kB 降到 1,295.49 kB，gzip 从 750.40 kB 降到 413.81 kB。这是脚本体积，不能据此推算首页打开耗时。仍有超过 500 kB 的资源。旧版 Chromium 会记住首次失败，故只在用户重试时更新失败模块的请求地址。对统计页、PDF 分别模拟一次 HTTP 503，三种浏览器均能原地重试，页面没有重载。

## 本地验证和交付边界

核对日期为 2026 年 12 月 27 至 28 日 UTC。仅用合成临时数据、回环服务及本地模型。开发机记录根目录为 `/root/anx-reader-2.1-review/evidence/2.1.1`。网页与服务端测试目录分别为 `web_client` 和 `server`。

| 检查 | 结果与证据 |
| --- | --- |
| Flutter 全量 | 1,567 通过，Linux 跳过 2 个 Windows 文件系统专属用例。见 `checks/flutter-run9.log` 和 `checks/whole9.sh`。本次开启跨端配置、笔记、书签、书籍偏好和计时的浏览器用例。 |
| 静态检查 | `flutter analyze --no-fatal-infos --no-pub` 零错误，既有 legacy analyzer plugin 弃用警告使退出码为 1，保留仍在工作的规则。见 `checks/analyze10.log`。服务端和共享库分析通过，网页 TypeScript 通过。 |
| 网页、服务端和共享库 | 网页 58 个文件共 353 项通过，服务端 277 项通过，另一个条件模型用例分别指定 BGE 和 E5 后均通过。共享库 7 项通过。见 `cross/web-run9.log`、`cross/server-run6.log`、`cross/route2-*.log` 和 `checks/shared3.log`。 |
| 浏览器 | Chromium 和本地 WebKit 跑过应用流程、服务交接、书架设置和混合导入。浏览器测试使用隔离目录，没有连接正式书库。见 `checks/source-*.log`、`cloud`、`home` 及各专项的截图和记录。 |
| 跨端配置 | 空库后配服务见 `cloud/handoff-1.log` 和 `cloud/handoff-2.log`，7018 同目录升级见 `carry/final.log` 和 `carry/final-webkit.log`，打开设置时收到变更的对照见 `cloud/editor-before.log`、`cloud/editor-after.log`、`cloud/offline-search-and-triad.log`。 |
| 本地镜像中的服务和网页 | 从本机 Docker 镜像提取服务与网页，隔离运行于回环地址。Chromium 138、158 及 Linux WebKit 27.2 均通过按需加载重试、登录、中文 EPUB 拖选和保存想法、中断进度上传后重开补交、再次登录、CBZ 翻页和恢复。检查了 18 个背景、7 个摘录底图和字体。见 `plan/pre-image7.md`、`image2/build.log`、`image2/web-assets.log` 及 `image2/{chromium138,chromium,webkit}.log`。 |
| 容器内实际模型、登录和恢复 | 隔离容器内运行 RapidOCR，检查整页文字、位置和局部识别。BGE 和 E5 各为一份 48 章的合成资料建立索引，同一个改写问题首项都定位到目标第 20 章。重启后再次核对模型和索引。这是单个样例，不能推算自然提问的整体准确率。另检查未登录不可取文件、无公开注册、密钥不回显。用新目录恢复后原会话已失效，重新登录核对两本原件及设置。见 `image2/out.log`、`image2/synth.py`。 |
| 系统软键盘和返回 | Android 16、17 两台独立 AOSP 模拟器，诊断页和交互截图见 `android-lab/README.md`、`android-lab/ime-check.log`。长列表对照见 `toc/README.md`。 |
| Android 17 完整调试包 | 实际打开临时云库，浏览器后配模型后手机同步，用模拟服务从 PDF 发出一轮对话。键盘收起前后面板顶边均为 136 物理像素。取消退出、关闭对话、收起工具栏后 PDF 与初始画面逐像素一致。见 `full-android/pdf-compare.log`、`full-android/README.md`。 |
| Windows 代码路径 | Windows x64 Flutter 测试引擎在隔离 Wine 环境中共 118 项通过。包括 Linux 跳过的两条文件操作、临时空库后配服务、Windows 版 SQLite 和 PDFium、目录、侧栏和 WebView2 退出事件模拟。与 Flutter 全量有交集。没有用这些结果代替真实 Windows 11 的窗口、输入和 WebView2。见 `local-win/README.md`、`local-win/logs/win-ui-9.log`、`local-win/logs/handoff9.log`。 |
| 安装与构建脚本 | 两端走全新安装。Android 16、17 模拟器改为可选排查，默认关闭。核对 8 种工作流开关组合，跳过模拟器仍要完成签名、Windows 安装、浏览器交接和 6 个安装文件核对。见 `checks/finish/graph-after.log`。新增无需模拟器的 55 项阅读交互检查，提取工作流中的命令在本机运行通过，计入 Flutter 全量，见 `checks/finish/reader.log`。Actions 语法、PowerShell 解析及相关脚本检查见 `checks/workflow5.log`。本机按工作流命令执行网页首页、跨端服务、普通导入和空库恢复，见 `checks/handoff/gate4.txt`。未触发托管构建。 |

### 本轮收尾

按 12 月 28 日的决定，平时只测修改点和直接受影响的功能。复用已有结果，仅在发布前或确有必要时做一次全量回归。为本轮复核从 Git 树导出空目录，离线解析依赖、生成本地化与代码，55 项交互检查通过。生成器仍提示所用分析库的语言版本低于 SDK，和 7018 相同。另一次重复生成和桌面复测已停止，未计入通过数。见 `checks/clean/clean-codegen.log` 和 `checks/clean/clean-ui.log`。

### 复查发现的问题

| 复查情景 | 已验证的结果 | 关键证据 |
| --- | --- | --- |
| 选 A，改为整句 B，关闭侧栏再选 A | 写入的是这次实际选择的 A。打开同书参照时想法不遮住正文，隐藏的会话历史不再抢 Esc | `desktop/followup/README.md`、`test/widgets/epub_reader_motion_test.dart` |
| 书内输入、目录切换、PDF 批注 | 窄窗、键盘收起和菜单切换保留草稿，笔记刷新保留筛选。手势取消可恢复当前漫画页 | `pdf-selection/README.md`、`note-filters/README.md`、`android/README.md`、`panel/README.md` |
| 另一个网页撤销工具，或更新已在电脑启用的同名技能 | 发出请求前复查授权。同步后的技能若有实质改动，要重新启用 | `tools/permission-review.md`、`scene-permissions/README.md` |
| 三章合用一个 XHTML、跨书核对、引用超过 160 条 | 按目录边界取本章，核对原书和文件版本，跨端保留第 161、162 条出处。核对时不挪动阅读位置 | `toc/README.md`、`citations/README.md`、`cross/browser-*/flow.log` |

### 真机体验由用户在安装后反馈

按本轮决定，Android 模拟器仅用于诊断，不再是编译或发布条件。已有的诊断记录有两项局限。

- Android 17 模拟器上的 EPUB 渲染器异常退出。曾经清理页面时会再次打开空白页并导致应用退出，已改为直接释放。最后一份本地调试包连续遇到三次中断，均能显示重试或回书架再读 PDF。这里只验证了中断恢复。
- Android 16 的 Google APIs 镜像中，系统自带 HTMLViewer 和本应用初始化 WebView 时均在同一动态库、同一位置退出。重开应用后能读 PDF，且收到另一设备的进度。两台 x86 模拟器均未正常读完 EPUB 打开流程。证据见 `full-android/README.md`。随后补充的平板和 PDF 快速返回按组件回归和 Windows 测试引擎验证。

建议在常用手机上打开一本文字 EPUB，试一次侧滑到一半再松手、一次真正退出，留意顶栏是否提前出现。然后写一条较长想法或打开长对话，收键盘看原回复，检查位置与草稿。Windows 11 可以在同一页开想法，把窗口从宽屏缩到半屏再放大，检查书页和编辑位置。

尚未核对正式安装包、物理 Windows 11 和 WebView2、Android 真机状态栏和输入法动画、生产服务器升级。未使用付费模型，商业服务只验证协议和本地模拟响应。发布需按最终提交、正式产物与上述边界重新核对。
