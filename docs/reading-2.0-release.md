# Anx Reader 2.0 发布与验收

当前正式版为 [2.0.0](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.0-3ae0af1)。建议先备份书库和设置，再覆盖安装。后续 2.0.x 继续完善 Android 和 Windows 的书籍与漫画阅读，2.1.x 增加并完善 Web 阅读端，详见[开发路线](roadmap.md)。

## 2.0.0 正式版验收

[正式构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49838700981) · 应用提交 `3ae0af18`，版本码 6817。四个 APK 使用与 1.19.5 和 RC2 一致的签名，Windows 安装包和便携版未签名。六个附件均已从公开链接下载并核对 SHA-256。应用内检查更新仍指向上游，请从本仓库获取后续版本。

- 首次验收复现一项 P1。设备查完目录后，另一端向同一路径上传的 EPUB、PDF 或封面可能被覆盖。[首次构建](https://github.com/fcki1984/anx-reader/actions/runs/49837485320)已取消。新版本在补传缺失文件时禁用预先删除，要求 WebDAV 服务器仅在文件不存在时写入。保护依赖服务端支持条件请求。冲突时两份原件各自保留，重试会重新读取目录，不自动合并不同内容。
- 修复后重新验收，未发现未解决的 P0 或 P1。632 项本地 Flutter 测试、34 项 Windows 测试通过。另用本机 HTTP 服务做了四项并发写入检查和一项漫画上传、释放与回读检查。静态分析无新增诊断，原有两条警告仍会导致严格分析返回非零。
- Android 14 模拟器通过全新安装、从 1.19.5 直接升级和第十六轮经 RC1、RC2 连续升级。两条路径均检查了书架布局、更新说明和重启。13 项阅读集成测试通过，覆盖 EPUB、原生 PDF 和漫画。旧书库、笔记恢复和断网合并使用独立测试数据验证。
- 实体手机、Windows 桌面实际操作和真实双端 WebDAV 未实测。2.0.x 优先跟进跨端续读、离线想法合并和关闭漫画文件同步后的进度保留。

[覆盖升级脚本](../scripts/android_upgrade_test.py) · [书库恢复](../test/service/reading_library_upgrade_test.dart) · [并发上传与离线合并](../test/service/sync_v2_and_font_fix_test.dart)

## 2.0.0-rc.2 验收

**使用 WebDAV 请先备份书库和设置，覆盖升级后再使用「释放空间」或批量下载。** RC1 可能依据过期的同步状态移除本机唯一副本，批量下载还可能覆盖已有文件。

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49829590566) · 应用提交 `f56ab109`，版本码 6815。四个 APK 的签名与前版一致。Windows 安装包和便携版未签名。六个文件均从公开链接下载并核对了 SHA-256。

- 「释放空间」会完整读取云端副本，与本机文件逐块计算的 SHA-256 比对。缺少远端副本时先尝试上传。校验不通过、断网或切换账号会保留本机文件。核验需要约一个文件大小的下载流量，大文件建议使用 Wi-Fi。
- 单本和批量下载保留本机已有文件。带有效原始 MD5 的 CBZ 和 PDF 还会校验临时文件，失败后可重新下载。部分旧版 EPUB 记录的是转换前的摘要，未强制套用这项下载校验。
- 本地 Flutter 628 项和 Windows 30 项通过。用临时书库验证了两端已有缓存、断网重试和关闭漫画文件同步，另用本机 HTTP 服务验证上传、核验、释放和重新下载，并单测 128 MiB 分块读取。见[文件与同步测试](../test/service/sync_v2_and_font_fix_test.dart)和[WebDAV 请求测试](../test/service/comic_webdav_test.dart)。
- Android 14 模拟器通过全新安装、从第十六轮经 RC1 覆盖升级至 RC2、书架设置保留、重启和 13 项阅读集成测试。实体手机、Windows 桌面交互和实际双端 WebDAV 仍待体验。下一步优先在两端核对同一本 EPUB 和 CBZ 的续读位置、离线想法合并，以及关闭漫画文件同步后已有文件是否保留。

## 2.0.0-rc.1 验收

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49814093705) · 应用提交 `4524b4a9`，版本码 6814。四个 APK 的签名与第十六轮一致。Windows 安装包和便携版未签名。六个文件均从公开链接下载并核对了 SHA-256。

- Android 14 模拟器通过全新安装、从第十六轮签名包覆盖升级、书架列表设置保留、关闭更新说明后重启，以及 13 项阅读集成测试。第十六轮内置版本为 1.19.5，升级来源按此显示。候选版已对齐安装包和应用内版本。
- 首次构建的模拟器测试发现 EPUB 跨段引用偶发高亮缺失。修复后增加阅读页恢复显示的场景，重排与固定版式均通过。首次构建未发布。
- 本地 Flutter 618 项、Windows 19 项通过。用模拟旧库演练了升级、写入新想法、从独立副本恢复及重新打开，核对书籍文件、进度、分组、字号和批注。备份时点之后的变更不会留在恢复后的书库中。
- 实体手机、Windows 桌面交互和实际双端 WebDAV 仍待体验。先备份书库和设置，在一台设备核对常读 EPUB、既有想法与会话，再升级第二台。优先检查离线写入后交叉同步，及关闭漫画文件同步时的进度恢复。

[覆盖升级脚本](../scripts/android_upgrade_test.py) · [升级与备份恢复](../test/service/reading_library_upgrade_test.dart) · [版本检查](../test/service/app_version_test.dart) · [EPUB 跨段引用](../test/epub_passage_test.html)

## 第十六轮试用重点

[安装包](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.16-d2b852b) · [构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49800630998) · 应用提交 `d2b852b9`，版本码 6812。四个 APK 的升级签名与上一轮一致，Windows 安装包和便携版未签名。六个文件均已从公开链接下载并核对 SHA-256。

1. 在书架点「＋」导入 CBZ，检查「漫画」页签、分组、搜索和独立的「继续看」。没有漫画时不显示页签。EPUB、MOBI 和 PDF 仍按书籍打开。
2. 轻点画面中央切换工具栏，试左至右、右至左、长条、双击和双指缩放。在长条中间退出，重新打开检查停留位置。每册的阅读模式保存在本机。单图上限为 32 MiB、3200 万像素，暂不支持加密 CBZ。
3. 建议两台设备一起升级。「设置 → 同步 → WebDAV → 同步漫画文件（CBZ）」按设备和账号保存，默认关闭。关闭时书目、封面和进度仍可同步，已有文件保留。另一台设备可直接导入同一份 CBZ，核对续读位置。开启后下次同步可上传当前账号的全部缺失漫画，另一端也须开启才能下载。

本地 Flutter 615 项、Windows 12 项和 Android 14 模拟器 13 项集成测试通过。模拟器覆盖 CBZ 导入、自然排序、翻页及进度落库。本机模拟 WebDAV 覆盖双端已有缓存、断网重试和传输中途关闭开关。实体手机、Windows 桌面交互以及真实双端同步仍待体验。

[阅读器测试](../test/widgets/comic_reader_test.dart) · [本地补档](../test/service/comic/comic_library_test.dart) · [同步开关](../test/widgets/comic_sync_test.dart) · [中断传输](../test/service/comic_webdav_test.dart) · [Android 模拟器](../integration_test/comic_smoke.dart)

## 第十五轮试用重点

[安装包](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.15-d5d4cb5) · [构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49791014697) · 应用提交 `d5d4cb5e`，版本码 6811。四个 APK 使用相同的升级签名，Windows 安装包和便携版未签名。六个文件的公开下载均已核对 SHA-256。

1. **EPUB 替换净化**。选文后点「更多 → 替换净化」带入查找内容，或从阅读页右上角「更多」管理已有规则。普通文字按字面匹配，正则可使用 `$1` 等分组。替换留空即可删除匹配的字串。可按书或所有 EPUB 生效，正文与译文分别设置。规则按列表顺序执行，可拖动排序和单独停用。当前章节用原文预览单条规则，译文用输入的样例离线预览。
2. **再引一处**。从书甲选文，在「更多」里暂存为出处，回到书乙写想法时添加这段选文。也可直接挑选已有标注。点引文先预览，再决定是否看原文。第二出处跟随想法同步。暂存的选文在当前应用会话内可用。两端都升级后再测试离线修改和删除引文。
3. **导出和恢复**。沿用书籍笔记原有导出入口、所选范围、排序和合并章节选项。Markdown 按讨论整理作者、回复和两处引文，JSON 保留 v1 版本且附加可选的第二出处。CSV 只在有第二出处时追加字段。复制和纯文本仍可用。仅导出部分回复时不会带出未选中的父帖。对同一份 JSON 重复导入可避免重复记录。
4. **篇章想法**。点 EPUB 目录里卷、章、节行尾的气泡。无链接的卷借用首个可定位子项，按目录路径区分讨论。变更目录后旧路径的讨论仍可从笔记页查看。
5. **PDF 裁边与栏序**。单页试自动逐页裁边和手动左右裁边，双页对开保持完整页面。扫描件使用文字重排和 OCR 选字核对左右栏顺序。缺少位置的文字回退到原顺序。原生 PDF 选字和朗读顺序沿用原实现。

替换参考 [Legado 规则定义](https://github.com/LegadoTeam/legado/blob/330e606c4d57e08adc056ff8ab7a4132c784da9a/app/src/main/java/io/legado/app/data/entities/ReplaceRule.kt) 和 [正文处理](https://github.com/LegadoTeam/legado/blob/330e606c4d57e08adc056ff8ab7a4132c784da9a/app/src/main/java/io/legado/app/help/book/ContentProcessor.kt)。本轮适用于可重排 EPUB 的连续文本块，不跨标签、跨段匹配，也不处理书架元数据。规则留在本机，原书文件、原文索引及翻译缓存不变。旧的翻译术语表继续参与生成译文，替换规则可处理已经缓存的译文。

自动验收覆盖 [替换和预览](../test/widgets/text_replacement_page_test.dart)、[选文坐标](../test/epub_sentence_test.html)、[笔记导出](../test/service/notes/export_notes_test.dart)、[离线合并](../test/service/sync_v2_and_font_fix_test.dart)、[目录讨论](../test/service/toc_thought_test.dart) 和 [PDF 栏序](../test/service/pdf_page_layout_test.dart)。实体 Android 手机和 Windows 的跨书跳转、长期书库升级、同账号双端 WebDAV 仍需实测。

## 第十四轮回归项目

| 场景 | 预期结果 | 验证边界 |
| --- | --- | --- |
| 选一段恰好跨页的长段落 | 手拖至页尾，停两秒仍在本页。复制结果止于最后一个可见字。点「段」仍能取到完整段落。横屏时以整个可见区域为界 | 本地真实书样和匿名样例通过。物理手机长按和系统选区手柄待试 |
| 找回一次讨论 | 「最近」、单书和阅读页优先展示最新回复。点开定位到那条回复。搜早先发言，优先显示匹配发言。纯标注保留原文 | 本地数据库与组件测试。建议用长期积累的笔记再看一次 |
| 换翻译服务 | 只列添加、配置过或明确选过的服务。选文和全文各自保留当前选择。阅读缓存归入翻译，仍能分别清理音频与译文 | 已测迁移、取消添加、切换、移除和网页服务限制。未调用付费接口 |
| 续聊及离线合并 | 气泡下方显示发送时间和编辑按钮，旧消息没有时间则留空。双端离线续聊后重试，时间、引用与用量仍跟随对应消息 | 已用模拟 WebDAV 测试双端缓存与断网重试。实体设备跨端实测另记 |

## 第十四轮实测结果

[第十四轮预览版](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.14-64151cf)已公开。版本码 6810，四个 APK 的升级签名一致，Windows 安装包和便携版未签名。公开下载的六个文件与构建产物逐个核对 SHA-256，全部一致。

本地 Flutter 566 项测试通过。Android 14 模拟器通过安装冒烟测试和 12 项集成测试，Windows 12 项测试通过。原书仅用于本机 Chromium 验证，自动化构建使用独立编写的匿名样例。浏览器中覆盖源码和打包脚本，五组拖选测试均停在可见页。静态分析无错误，旧版分析插件及第三方 WebDAV 库各有一条警告。

## 发布顺序

1. 用最新预览版覆盖安装，确认原有书籍、进度、阅读样式、想法、会话和已配置的服务可用。试用期间优先修复丢失数据、错位、异常翻页和设置失效。
2. 保留一份可恢复的旧库和设置备份。用工作副本验证 Android、Windows 各自升级，离线编辑后交叉同步，检查冲突提示，打开同一本书比对原文位置。回退演练使用备份，避免直接用旧包打开新库。
3. 候选版固定功能范围。复核 EPUB 横竖屏、连续滚动、PDF 识别校正稿、对话收起后续传、并排读书退出后的主进度。分开记录自动化测试与物理设备体验。真实 MinerU 与第三方模型的效果只按已实际验证的范围说明。
4. 正式发布前对最终提交重新执行构建和模拟器测试。核对 Android 包名、版本码递增、升级签名、四个 APK 及 Windows EXE 和 ZIP。先用草稿核对六个文件的校验值和版本号，再按批准的发布类型公开并复验下载。

[第十四轮构建记录](https://github.com/fcki1984/anx-reader/actions/runs/49781534489) · [升级测试](../test/service/reading_library_upgrade_test.dart) · [离线会话合并](../test/service/sync_ai_history_deletion_test.dart) · [EPUB 选文回归](../test/epub_focus_test.html)

## 旧计划取舍

沿用 [历史路线](roadmap.md) 和 [19 项验收记录](reading-19-validation.md)。第十五轮已落实双书引文、通用替换、笔记导出、目录讨论和 PDF 改进。

- **个人知识库**。先沿用 Markdown、JSON，不直接写入 Obsidian 或 Logseq。后续若要增量写入，需在独立目录验证重复导出、手动改写和移动文件时不会误覆盖。Logseq 还要验证移动讨论块后的层级。
- **本地嵌入**。[量化 E5 对照](embedding-comparison.md)中，Base 在 64 道跨语言题里多命中 3 个首位，前三命中均为 61，向量空间接近翻倍。现有 small 保留，Base 暂不加入应用。Linux 结果不能推算手机的内存和延迟。

保留暂缓决定。离线 MDX / StarDict、生词本、FSRS 和 MCP 暂不排期。防剧透仅记录。不恢复独立问书、摘要分类、旧主题综述入口或独立 AI 起草按钮。
