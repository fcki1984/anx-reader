# 2.1 阅读器逐项验收

> 本文是 2.1.0 的验收快照。2.1.1 的客户端跟随云库服务、网页补全、交互和旧库转换清理见[本轮核对](reading-2.1.1-verification.md)。

## 问题界定

读者从原生端换到网页，能否接着读同一本书、找回同一段、按习惯排版、核对第二出处，再回原设备继续？以下依据[接手记录](reading-2.1-takeover.md)与[计划中的阅读器条目](reading-2.1-plan.md#33-功能复刻对照表m1--m3--m4-路线清晰可核对)逐项比较。退役的本书读法、本书记忆、独立主题阅读、独立问书、固定快捷问题和防剧透不作为缺项。书架管理、跨库检索、同步协议、通用对话与部署另验。本表只查它们进出阅读器的位置、数据与返回行为。

- 冻结仓库本地没有 2.0.17 标签引用。按 `/root/anx-reader/docs/reading-2.0.17-verification.md` 记录的正式版 2.0.17+6865、`fork-2.0.17-0fd9f98` 定位提交 `0fd9f98ef7e8d3eb11a19fa99110b6ff327c190a`。与冻结工作区 `1dae4f7f` 比较仅四份文档不同。冻结版 Android WebView 和 Windows 的历史检查不能证明 2.1 真机表现。
- 以该提交对比 2.1 的 `lib/page/reading_page.dart`、`lib/page/book_player`、`lib/widgets/{reading_page,book_notes,context_menu}`、`lib/service/{translate,tts}` 和 `assets/foliate-js`。原生阅读入口保留，差异包括 EPUB WebView、书签进度解析与排序、网页翻译、搜索与摘录的库隔离。存储、偏好和同步另有变更。下表原生栏写源码核对结果，另列有运行记录的路径。
- 证据均在 `../anx-reader-2.1-review/evidence/phase34/`。本表复用已有合成样本结果。表内没有点明已测的子项均只核对源码。浏览器测试可能模拟选区、计时、语音、模型或接口，不能证明实机手势、发声质量、计费与断网冷开。网页首次取书需要在线。待传队列只保证已记入本浏览器的操作。

## 证据索引

| 代号 | 记录与适用范围 |
| --- | --- |
| N | `flutter/full-2.log` 原生套件 1223 通过、23 跳过。下列原生测试名省略 `_test.dart`。另见 `native/widget.log` 的过期译名编辑与 `native/regression.log`。不计退役功能用例。 |
| E | [网页 EPUB](reading-2.1-phase4-epub.md)的 `epub/check.log`、`epub/158/check.log` 及各 01–16 图。真实 Foliate、合成两书、模拟上游。另见 `webkit/epub/check.log` 覆盖的子集。 |
| H | [接读](reading-2.1-phase4-epub-progress.md)的 `epub/progress/{138,158}-current.log`、[队列](reading-2.1-phase4-progress.md)的 `web/progress/{,158/}browser.log` 和 `epub/handoff/handoff.log` 的两个 Flutter 临时库与网页往返。 |
| V | [阅读面板](reading-2.1-web-reader-recheck.md)的 `reader-nav/{138,158,webkit}/browser.log`、`reader-nav/server.log`。窄屏 390×844、宽屏 1250×840，核对返回栈、译名冲突和 PDF 搜索失败。 |
| A | `notes/README.md`、`notes/{browser,pdf}{138,158}.log`。EPUB 用接口替身，PDF 用临时库。[草稿](reading-2.1-phase4-drafts.md)另见 `drafts/{138,158}/browser.log`。 |
| R | [并排读](reading-2.1-epub-reference.md)的 `epub-reference/current/{138,158,webkit}/check.log` 与截图。模拟书库，双 Foliate 框，1280×800、390×844 与横屏 760×390。 |
| P | [PDF](reading-2.1-phase4-pdf.md)的 `pdf/{138,158}/browser.log`、`webkit/pdf/check.log`（子集）、`pdf/{native-probe,native-locator,native-ocr,vitest,server,remote}.log`。真实 PDF.js、Linux PDFium、临时库、本地识别，远端与发声为替身。 |
| M | [漫画、朗读和翻译](reading-2.1-phase4-media.md)的 `media/{browser,browser158,web,server}.log`。120 页 CBZ、临时 Flutter 库、浏览器模拟系统语音、回环 WAV 与假上游。 |
| X | [阅读操作复测](reading-2.1-epub-reference.md#跨格式核对和进度条复测)的 `reader-actions/actions-{138,158,webkit}.log` 和同名截图目录。使用合成书和拦截接口，桌面与窄屏分别检查。另见 `reader-actions/{unit,types,reference-158}.log`。 |
| G | [漫画手势复核](reading-2.1-phase4-media.md#漫画手势复核)的 `gesture/{138,158,webkit,unit}.log`。模拟接口，Chromium 另用 CDP 触控。 |
| B | `reader-actions/bookmarks-{138,158,webkit}/check.log` 和同目录截图。两个临时 Flutter 库、回环服务、Chromium 138、158 及 Linux WebKit 27.2，390×844。另有 `reader-actions/bookmark-{unit,types,provider,analyze-followup}.log`。Chromium 截图部分汉字缺字形，完整中文见 WebKit 截图。 |
| D | `reading-prefs/{138,158,webkit}/check.log` 和同目录截图。Chromium 138、158 及 Linux WebKit 27.2，1280×800 和 390×844。浏览器拦截接口，服务端另用临时库。另见 `reading-prefs/{server,unit,types}.log`。 |
| S | `selection-menu/` 的 `00-sketch.png` 为示意图。`SELECTION_MENU-{138,158,webkit}/check.log` 和截图为 Chromium 138、158 及 Linux WebKit 27.2 的实际操作。另见 `epub/`、`notes/`、`REFERENCE_REGRESSION-webkit/`、`READER_PREFS-158/`、`unit.log` 和 `types.log`。 |
| F | `pdf-selection/READER_ACTIONS-{138,158,webkit}/check.log` 和截图，另见该目录下 `PDF_TEST_PROTECTED-158/`、`READER_PREFS-158/`、`CHAT_REFERENCES-158/`、`SELECTION_MENU-158/`、`unit.log` 和 `types.log`。 |

## EPUB、目录和排版

| 读者操作 | 冻结版与 2.1 原生保留 | 网页路径和已测结果 |
| --- | --- | --- |
| 从另一台设备打开、接上次位置，刷新和切书 | `epub_player.dart` 按原书 CFI 定位，N 有 epub_controls、epub_page_input | `ReaderPage` 经 `foliateBridge` 加载同版引擎。H 验证初始化不回写首屏、接读与换版保护，E 验证错 SHA 不挂载。 |
| 点按、滑动、快捷键、章节与百分比跳转 | 原生分页、滚动、仿真、无动画，拖动预览，松手跳转。N 有 epub_reader_motion | `EpubStylePanel` 有四种方式。E/R 验证翻页和目录，未逐项实测 RTL、竖排、双栏仿真、鼠标与全部键位。X 核实拖动只预览，松手一次跳转，键盘继续调整，旧 seekId 的回调不能覆盖显示或保存位置。 |
| 选翻页区、前后页互换、九格自定义 | 原生 `types_and_icons.dart` 的五个预设，`coordinates_to_part.dart` 以 0.33 和 0.66 分界。自定义忽略左右交换 | D 验证 EPUB 无操作、左上下一页、改一格、预设反转，PDF 点击空白翻页和显隐菜单。EPUB 主窗和参考窗共用设置，参考菜单打开参考目录。PDF 不拦截文字拖选、框选、识别行或批注按钮。 |
| 设置页眉、页脚和日夜纸张 | 原生 `ReadingInfoModel` 两行各三格，`effectiveReadTheme` 与 `BgimgModel.getEffectiveUrl` 分自动和固定 | D 在 EPUB 实测章首页书名、时间、章节页码、百分比、字号、边距、清空一格和重开，验证固定夜间、自动切换及应用自选主题色。浏览器不可读取电量时略过电量。 |
| 扫目录、点章节、搜正文、返回 | 原生目录及查找、同章锚点和标题过滤。N 有 book_toc_title_filter、toc_search_isolation | 阅读栏打开目录或书内搜索。E 验证跨章命中与跳首章，V 验证返回逐层关闭。`toc/{flutter,large,test}.log` 验证锚点分段与大文件解析，不能替代 UI。 |
| 目录缺失时分章，预览、应用与还原 | 原生按标题、规则补章，保留原始书 | `ReadingRulesPanel` 补齐、按标题、五项预设、自定义。E 验证预览及按标记跨章跳转。规则可共享，已应用目录按本机、库代次、书和版本保存。 |
| 改字号、字重、行距、字距、段距、缩进、标题、边距、对齐与分栏 | 原生样式与更多设置，保留原排版、书写方向、简繁转换及代码配色 | `EpubStylePanel` 对应控件。E 核对单栏、居中、字重和实际正文样式，其余组合待测。 |
| 上传字体、换配色、底图、纸纹，启用 CSS | 原生字体与背景，N 有 reading_background | E 验证字体实际加载、配色、纸张、上传图片和 CSS。墨水屏隐藏底图。资源校验需要 HTTPS 或本机。外部 CSS 资源及导入禁用，异端规则须本机启用。 |
| 修正原文或译文中的字词，保留原引用 | 原生替换规则可刷新两个窗 | `ReadingRulesPanel` 按单书或全库、原文或译文预览。E 验证编辑、两书隔离，显示替换后高亮仍存原文 Nora 和原始 CFI。 |
| 点脚注、放大插图、聚焦和退出 | 原生 Foliate 弹层及逐句聚焦 | E 验证打开与关闭，V 验证多层弹窗返回。网页始终禁书内脚本，不迁移原生单次放行。 |
| 加撤书签、离线翻页、关页、远端跳转与撤销 | 原生书签、进度及跨日时长。N 有 reading_time_midnight | E、A 验证加撤及离线取消，H 验证断网重传、丢失确认与跨设备接读，E 验证 SSE 到达不抢位置、跳转再回原处。不能推断被系统强杀时一定落盘。 |
| 跨端添加书签、同页两枚独立删除 | `BookmarkModel` 将 0 到 1 的进度存入 `color`，百分比仅用于显示。原生列表按数值排序，未知进度显示「—」并排到末尾 | B 验证网页显示原生 25.00%，新增时保留 Foliate 原始 CFI 与小数。服务确认和另一会话删除同页第二枚书签时，网页无回删。主动取消只删除目标一次。 |

## 选文、想法与第二出处

| 读者操作 | 冻结版与 2.1 原生保留 | 网页路径和已测结果 |
| --- | --- | --- |
| 拖选、扩词句段、撤销、复制、书内或网页搜索、摘录 | `context_menu` 与 `pdf_context_menu.dart` 共用搜索、摘录等入口 | EPUB 选文栏。E 用 DOM Range 及 pointerup 验证扩句和撤销。S 用替身核对复制和搜索参数。系统剪贴板、外部结果页、系统分享及触摸手柄未实测。PDF 见下。 |
| 高亮、划线、改色、删除，再次点回原文 | 原生批注按原文位置保存，镜像同书 | `useEpubAnnotations`、笔记列表。E、A、R 覆盖持久化、离线改色、同书两窗增删和撤回，PDF 第二处选文见 P。 |
| 沿用默认标注颜色与方式 | 原生 `notesType` 区分高亮和划线，`notesColors` 有五种配色 | D 验证 EPUB 使用原生金色划线，参考窗改高亮和颜色，主窗与 PDF 继承。可在「排版与主题 → 选文标记」改回原生色。修改已有参考批注的颜色不改变默认颜色。 |
| 首条想法、气泡、楼内回复、编辑、删除、邀 AI | 原生 `book_notes`，N 有 private_thoughts、toc_thought、thought_review | `ThoughtThreadPanel`。H 实测气泡或高亮进楼、回复、模拟 AI、跨端回读与旧会话拒绝。A 核对待传导出，X 验证单独换出处、移除出处保留回复。未逐项实测正文修改、删除与并发冲突的所有组合。 |
| 断网起草、重新打开、换版、取回旧稿 | 原生保留原书批注和回复关系 | `AnnotationDrafts`。A 验证选文、回复、PDF 区域多稿，重开无需重选，换库或版隔离，入队失败保留，旧稿仅取回文字，取消及确认丢弃。 |
| 同书回看、异书核对，两边翻页与找句 | `reading_page.dart` 的 `_compare`、`_showReference` 与 `side_by_side.dart` | `ReferencePane`。R 验证同书/异书独立定位、目录与查找，窄屏上下、宽屏左右。V 验证参考目录或脚注先关闭。 |
| 关闭、重开参考，明确从此继续 | 原生 `ReferencePosition`、`_endCompare`、`_continueHere` | R 验证关闭不写进度、重开恢复、仅确认后接读、缺件或换版阻止。参考窗不另计时，选择与继续须联网校验。 |
| 暂存一段，给想法或回复加出处，预览并回原书 | 原生 `note_reference.dart`、`pdf_reference_preview.dart`，N 有 note_reference、staged_note_reference | R 验证 EPUB 暂存、已有笔记、草稿、气泡点回主书仍在参考窗、换版只看快照。暂存刷新清空。X 从 PDF 想法打开 EPUB，再将出处改为 PDF 第二处文字、预览并翻页，移除后保留回复。EPUB 想法同样可核对 PDF 选文与矩形，返回保留原讨论，核对过程中未提交进度。 |

## PDF 与漫画

| 读者操作 | 冻结版与 2.1 原生保留 | 网页路径和已测结果 |
| --- | --- | --- |
| 开 PDF、输错密码重试，查目录、缩略图、页码 | 原生 pdfrx，N 有 pdf_foundation、pdf214_acceptance | `PdfReaderView`。P 验证 206 分段、密码留浏览器、目录及物理页。缩略图逐项命中未单列。 |
| 原生和网页互读 PDF 书签、恢复旧书签进度 | 原生用从 1 开始的物理页码除以总页数 | B 验证原生第 1 页、网页第 2 页、手动恢复第 3 页在三页书中分别显示 33.33%、66.67%、100.00%。两库读回页码、排序和小数一致。 |
| 改单页、对开、连续、缩放、旋转、裁边与重排 | N 有 pdf_motion、pdf_rotation | P 在 390×844 和 1180×800 验证对开、连续、旋转选文、重排及断网重开，裁边与列顺序有单测。未覆盖手势全部组合。 |
| 搜中文、同页重复字、跨页失败重试 | 原生 PDFium 结构化文本、页号与 UTF-16 偏移 | P 核对 CID 中文第二处 4–8 与原生互认。V 验证坏页单计、可重试、最多 200 条命中。 |
| 选字、高亮、改色、写想法、朗读，矩形框选并回看 | 原生 `PdfLocator` 文本、区域和页锚点及选文工具栏 | P、A 验证第二处改色、框选标题颜色、缩略图、旋转坐标还原及原生读取。X、F 验证第二处划线、改色不重复、显式选择搜索引擎、想法第二出处。F 还核对文字层从选中处朗读、旋转后拖动识别手柄、矩形标注与加密文件复制限制。 |
| 扫描页识别、修订、检索、朗读，空校正回退 | 原生 RapidOCR 和远端协议。P 有 18 个协议与字框测试 | `PdfOcr`。P 验证本地 Tesseract、旋转后逐字拖选、机器缓存、校正优先、空白回退。机器缓存不跨端。 |
| 远程批量、暂停再开、逐行校对、并发修订 | 原生 MinerU 等协议 | P 用假上游核对范围确认、改目标拒绝、仅发送裁区 PNG、选用前草稿不变、冲突合并。没有真实服务证据。 |
| 漫画按页开、找缩略图、遇坏页重试或跳过 | 原生自然排序，N 有 comic_reader、comic_repair | `ComicReaderView`。M 验证未下载整本、12 张缩略图分组、坏页不写进度。V 验证设置与缩略图返回。 |
| 左右翻、整张与半页、封面和对开、裁白边、缩放 | 原生跟手、取消、双指缩放及默认值，N 有 comic_defaults | M 验证翻向、横页单显、双竖页、半页、缩放和重开。G 补验跟手反向、取消、双击、放大平移、工具栏和跨页方向。Chromium 另验多指，WebKit 未验多指。 |
| 长条滚动到半页，离线退出后另一端接读 | 原生 `ComicProgress` 页顶和百万分比 | M 验证临时手机库第 5 页 36% 到网页第 6 页约 25%，联网后两个临时库均读回 `cbz:1:6:120:249581`。未测长时 GPU 内存。 |

## 翻译、双语和朗读

| 读者操作 | 冻结版与 2.1 原生保留 | 网页路径和已测结果 |
| --- | --- | --- |
| 选文翻译、临时解释、点句、逐句与平行双语 | 原生 `epub_translation.dart`、Foliate parallel，N 有 sentence_translation、translation_services | E、M 核对窄屏点句或上下、宽屏左右、同段两句对齐与退出、临时解释不写聊天和翻译缓存。原生 WebView 网页译器未移植。 |
| 调整源语言、目标语言、要求和本书译名，删除或解决冲突 | N 有 book_glossary，原生改译名后重新开翻译 | `GlossaryModal`。E、M、V 验证中英和书间隔离、删除末项、并发整表冲突及共享要求。服务支持语种和质量未实测。 |
| 仅缓存、手动、确认自动恢复、清除缓存 | 原生按翻译会话授权 | `useBookTranslation`。E、M 验证缺句不补发、确认后重译、改目标回手动、旧配置拒绝、按书清理。云端与原生缓存独立。 |
| 从阅读工具栏听、逐句高亮、暂停继续、切章页、切音色和速率、定时 | 原生 `tts`、Foliate tts，N 有 epub_narration、system_tts、online_tts_playback | `TtsControlBar`、`PdfTtsControl`。M 用模拟语音核对 1.5 倍速、换音色、跨章 CFI、定时及切引擎保留句位。P 核对 PDF 校正和回退。F 用模拟语音核对 PDF 选文的起读句。 |
| 试听、断网重播、失败重试、退出 | 原生在线语音可用磁盘缓存与预取 | M 验证真实 HTMLAudio 解码本地 WAV、取消和释放。网页仅当前朗读条缓存 8 MiB 或 64 段。退出不保留播放，系统音色、锁屏按钮、后台和音量需实机验证。 |

## EPUB 选文菜单复测

对照冻结版 `lib/widgets/context_menu/excerpt_menu.dart`、`context_menu.dart` 和 `selection_scope.dart`。[网页菜单](../web_client/src/reader/EpubSelectionMenu.tsx)主行提供复制、写想法、翻译、解释、问 AI、标记和更多。朗读留在顶部工具栏。下方默认调整选词、整句、整段、加上段和撤销。点“更多”时，同一区域改为网页搜索、摘录卡、暂存为出处、替换净化和标记样式。点“标记”用当前方式和颜色直接保存。也可在标记样式中切换高亮或划线，点颜色保存。再点已有标注可以改色和删除。主窗和参考窗同书镜像，改旧标注不改默认颜色。

翻译或解释在原处显示原文与结果，切换后旧回复不会盖过新回复。关结果回到选文范围，点顶部或底部工具栏会收起选文。脚注没有正文锚点，隐藏想法、标记、范围、出处和替换。参考窗不提供问 AI，想法、解释、标注和正文替换使用参考书键。替换规则默认仅本书，保存后重新打开参考窗，保留主书位置。明确选择全库规则时沿用原有规则范围。

[网页搜索](../web_client/src/reader/SelectionSearch.tsx)可选 Google、必应、百度或 DuckDuckGo。本浏览器按库和代次只记引擎名。打开菜单和改引擎均不发送选文，点“在新标签页搜索”时才把编码后的文字交给所选网站。沿用网页新标签页行为，未移植原生内嵌网页、全屏网页或自定义搜索模板。

S 的[合成浏览器脚本](../scripts/cloud_browser_selection_menu.mjs)使用 1280×800、390×844 和 320×640 深色图标模式。验证热区至少 48 像素、按钮标题及无障碍名称、整句和撤销、标记直存、脚注、解释与翻译、参考窗单独写想法和替换、零额外进度与偏好写入。搜索窗口和剪贴板使用替身，服务请求由本地拦截。另以临时 Dart 书库及回环模拟上游完成 EPUB 全流程，覆盖真实 DOM 选区、保存高亮、关结果后转入双语设置和恢复原文。网页九组 52 例及类型检查通过。应用内嵌网页、真实触摸长按、外部搜索结果和第三方服务均未验证。

## PDF 选文菜单复测

对照冻结版 `pdf_context_menu.dart`、`pdf_reader_overlays.dart`、`pdf_annotation_manager.dart`。[PDF 菜单](../web_client/src/reader/PdfSelectionMenu.tsx)保留复制、问 AI、网页搜索、翻译、解释、从选中处朗读、写想法、标记、更多和关闭。翻译和解释在原处显示选文和结果。更多里可以制作摘录分享卡、暂存出处、切换高亮或划线并选择颜色。主行标记用上次的方式和颜色。选择识别行后可拖动两端按字调整，按原页矩形保存。识别行没有正文偏移，隐藏从选中处朗读。手工框选仍可填写区域标题与想法。

F 在 Chromium 138、158 和 Linux WebKit 27.2 核对 1280×800、390×844 及 320×640 纯图标。复制失败可重试。展开网页搜索时不外发，明确点击才请求打开所选网站。逐层返回、Esc、关闭和点空白不误翻页。关闭标签后按钮仍有名称，热区至少 48×48。PDF 和 EPUB 共用本浏览器的搜索引擎选择。搜索、剪贴板、翻译、解释和发声用替身验证，未访问外部网站。

另用 Chromium 158 和临时回环库验证旋转后识别选字、矩形标记和输入密码重试。按 PDF.js 的 COPY 权限隐藏选文复制与分享卡复制文本，并阻止在文档视区内的复制事件。保留冻结版允许的图片分享等操作。此处遵循阅读器操作限制，不能防止截屏或导出所有内容。跨页锚点允许至多八页标记、写想法与暂存出处，八页与九页边界只用组件用例核对。未实测系统触控选区、移动 Safari 与复杂跨页排版。

## 阅读偏好复测

冻结版以 `slide` 和 `pageCurlEnabled=true` 表示仿真，网页兼容旧的 `curl` 写法。选回平移时同步关闭仿真。墨水屏和减少动态效果限制动画，保留原选择。`pageTurnMode` 连同 `pageTurningType`、`swapPageTurnArea` 和 `customPageTurnConfig` 决定点击动作。没有菜单区时可用右上角按钮找回隐藏的工具栏。页眉和页脚显示当前排版位置，刷新时间、改变主题和页眉不会提交阅读位置。主窗、参考窗和 PDF 共用 `annotationType` 与 `annotationColor`，选中颜色有描边，第一次选文不产生标注或偏好写入。

D 使用合成样本。浏览器运行 `READER_PREFS=1 node scripts/cloud_browser_epub_reference.mjs`，环境与并排读测试相同。EPUB 通过阅读器桥接发送点击与选文事件，PDF 点击原页并构造文字范围。核对仿真属性、页面实际样式、页眉页脚 DOM、实际标注和对外请求。两次主动 EPUB 翻页与一次 PDF 翻页共写三次进度，其他操作没有额外进度写入。每次主动改偏好检查补丁只含相关字段。未实测触屏仿真曲面、所有翻页区组合、系统电量权限或多台实体设备。

服务端以 `dart test test/shared_display_test.dart test/legacy_import_test.dart` 核对原生分组、旧本地备份、合法范围、冲突及旧快照。旧备份的 `anx_shared_prefs.json` 可能只有 `legacy_settings`，从中降级读取已知阅读项，兼容旧的扁平页眉页脚与内置纸纹路径。分组已有值、冲突和显式删除都优先于旧值，读出不会生成新设置。旧设备专用页边距不作为跨端字段。网页单测覆盖五种预设、边界、仿真开关、纸纹日夜切换、未知颜色和无效项。

D 的服务端两组 19 例与网页九组 54 例通过，阅读偏好涉及的服务端文件静态分析和网页 TypeScript 类型检查通过。时间跨分钟、电量变化、权限不可用及卸载清理用模拟时钟和电量接口验证。Chromium 158 复测选文、松手跳转、编辑第二出处与版本保护，WebKit 复测并排阅读、同书标注镜像和切换主书，两种宽度均通过，见 `reading-prefs/reg-158/check.log` 和 `reading-prefs/reg-webkit/check.log`。首次 WebKit 检查在新书排版结束前读取了暂时位置，保留 `first/`，复测等待排版结束后核对实际落点。

日夜纸张有一项限制。应用色、内置纸张和明确日夜图可以按选择显示。原生自定义配色以本机主题表前两行作为日夜色，云端仅保存颜色内容和散列键，不能推断原顺序。若只有原厂两组配色，按已知颜色匹配。其他无明确日夜身份的自定义配色保留原色，排版面板提示可选跟随主题或日夜纸张。

## 跨端书签复测

旧网页以高亮色 `66CCFF` 充当书签进度。EPUB 原文位置不足以还原当时的版面进度，保留原锚点和原值。PDF 只有在书键与原文件 MD5 匹配、版本信息齐全且物理页锚点规范有效时，才在「笔记与批注」提供按原页恢复。点击后重新核对文件版本再更新这一枚。B 验证查看不会自动改值，未知 EPUB 在两个原生库仍保留原值。单测覆盖缺文件、版本信息不足、页码超界、非书签、已有正常进度等反例。

实测曾发现网页新书签收到服务确认后自行消失。待传编号变成正式编号时，网页撤下旧标记，Foliate 会为当前页书签发送取消事件，同页另一枚也可能受影响。现在以书内 CFI 保持书签渲染标识，网页清理渲染时忽略同步触发的取消事件。B 用第二会话在同页另一位置添加再删除，检查首个网页的实际标记、取消事件、HTTP DELETE 及服务端存量。另直接调用 Foliate 下拉结束方法作正例，验证仅有一次取消事件和一次针对临时书签的删除。未模拟完整触摸下拉过程。

原生端也用 Foliate。B 在真实页面内分别执行旧的撤标方式与 Flutter 生成的书签命令，拦截原生桥接消息核对。旧方式会要求删除同页另一枚，修正后只发一次 `onBookmarkRendered` 更新图标，保留另一枚书签和被撤书签同位置的高亮，也没有发送阅读进度。原生工具栏现在直接按书签位置取消，列表按编号取消，写库同时匹配书、编号、类型和 CFI。`flutter test --no-pub test/providers/bookmark_test.dart test/utils/epub_js_test.dart` 共 4 项通过，临时 SQLite 验证未开列表时取消、同页两枚、跨书同位置、同位置高亮及同步后旧编号均只影响预期记录。

复测用 `ANX_TEST_BOOKMARKS=1 flutter test --no-pub test/service/cloud_sync_test.dart --plain-name 'bookmark fractions round-trip'`。Linux 需 Node、网页依赖、`pdftoppm`、`PLAYWRIGHT` 模块路径与 `CHROME` 可执行文件路径，WebKit 另设 `ENGINE=webkit`。测试通过 `scripts/cloud_browser_bookmarks.mjs` 实际操作网页，再由 Flutter 同步到原库与空库，倒序输入原生列表解析函数核对排序。没有在 Android 或 Windows 真机运行。网页聚焦单测 7 组 48 项通过，TypeScript 检查通过。Dart 局部分析有 11 条已有的 material 导入弃用和条件分支花括号提示，无错误或警告。

## 仍需核查

优先在实体触屏上核对系统选文手柄、手势取消与翻页，复测锁屏和后台语音，确认固定版式 EPUB 与加密 PDF 出处。其余仅有源码或合成替身的项已在各行标明。原生专属系统行为和网页安全限制单列为差异。此表不代替编译前或发布前的全计划复核。
