# 网页 EPUB 并排阅读复核

## 问题界定

读者想回看前文或核对另一本译本。主窗仍按正常阅读记录进度。参考窗可以独立翻页、查目录和搜索，只有选择“从这里继续读”才把参考位置用于正式阅读。两个版本由读者手工对照。需要自动跟随原文的译文时，沿用[平行双语](reading-2.1-phase4-epub.md)。

下图依次为 Chromium 158 窄屏下的同书高亮、想法出处预览和跨书核对。

![同书高亮、出处快照和跨书核对](images/reading-2.1-epub-reference.png)

## 对照冻结版 2.0.17

按冻结工作区 `/root/anx-reader` 的 `1dae4f7f` 核对现役代码，未修改该工作区。

| 冻结版入口 | 网页实现与使用差异 |
| --- | --- |
| `lib/page/reading_page.dart` 的 `_compare`、`_showReference`，以及 `lib/models/book.dart` 的 `copyWith` | [阅读页](../web_client/src/pages/ReaderPage.tsx)的“并排阅读”可选本书，也可按书名或作者查找当前库中有原件的其他 EPUB。优先恢复本机参考位置。首次对照本书从主窗当前位置打开，其他书从该书已有进度打开。网页选择和继续时需要在线核对原件。 |
| `lib/widgets/reading_page/side_by_side.dart` 的 `ReadingPanes`、`ReferenceToolbar` | [参考窗](../web_client/src/reader/ReferencePane.tsx)常显“参考”，点击书名可换书。横屏宽度至少 640 像素或宽度达到 900 像素时左右并排，其余上下排列。两个 Foliate 阅读框分别处理翻页、目录和搜索，使用独立消息令牌。正文禁止执行书内脚本。逐层返回另见[阅读器复核](reading-2.1-web-reader-recheck.md)。 |
| `lib/service/book_player/reference_position.dart`、`_endCompare`、`_continueHere` | [参考位置](../web_client/src/reader/referencePosition.ts)按库、代次、书籍、原件路径和 SHA-256 保存在当前浏览器。参考窗不启动第二套时长或进度队列。关闭后保留主窗，选择继续时，同书跳转到参考位置，异书携带版本和位置打开。书已删除、缺件或版本不一致时保留两个阅读框并提示重选。 |
| `lib/page/reading_page.dart` 的 `mirrorMark`、`lib/page/book_player/epub_player.dart` 的 `addAnnotation` 和 `removeAnnotation` | [两个阅读框](../web_client/src/reader/useEpubAnnotations.ts)订阅相同书籍的批注和待传改动。两边都能新增高亮和划线、替换颜色或删除。参考窗不接管主窗书签。点参考窗的想法气泡可以查看对应讨论和出处。 |
| `lib/widgets/book_notes/note_reference.dart`、`lib/models/book_note.dart` 的 `NoteReference`、`_showReference` 和 `openNoteReference` | 在主窗或参考窗选文后点“更多 → 暂存为出处”，写想法或回复时用[添加出处](../web_client/src/reader/ThoughtReference.tsx)选取暂存内容或已有 EPUB 或 PDF 笔记选文。暂存按当前库隔离，仅留在页面内存。附上后随草稿保存，发送时保留原生 v1 格式的原文快照。点出处先看快照，再选“在参考窗打开原书”。即使从参考窗点回当前主书，也只在参考窗定位。 |

### 出处和进度保护

[出处解析](../web_client/src/reader/noteReference.ts)识别原生 v1 的书籍标识。旧路径型出处按文件名、书名和作者核对，只接受唯一匹配。新存的网页出处另带原件 SHA-256。原件缺失或换版时保留可读快照。阅读框加载后通过消息交给 Foliate 核对选文，避免把用户原文放进地址。位置与原文不符时提示无法核对，禁止把这次失败定位当作接读位置。

## 复现及回归

[浏览器脚本](../scripts/cloud_browser_epub_reference.mjs)通过回环 Vite 运行实际网页与 Foliate，用 Playwright 拦截 API，分别从两份[合成 EPUB](../scripts/cloud_browser_epub_fixture.mjs)核对正文中的 Line 和 Wave。每个尺寸使用全新浏览器上下文。检查项包括两窗各自翻页和目录跳转、同书关窗重开、异书按作者筛选、搜索 Wave 0042 后跳转、同书和异书接读、换版拦截再重试、两份原件请求的库与代次、每个正文框的 sandbox 属性及进度提交次数。每轮只有 5 次正式进度提交，依次来自主窗翻页两次、同书接读、主窗目录跳转和异书接读。

复测还在正文内创建真实 Range 并派发 pointerup。主窗高亮后检查两边的 SVG 图层与标注记录，再点击参考窗高亮改色和删除。反向从参考窗划线，在主窗改色并删除。后一次[选文菜单复测](reading-2.1-acceptance-reader.md#epub-选文菜单复测)还核对了参考书写想法、解释与替换。两本书分别暂存第二章选文，将它们附给主书第一章同一处的两条想法。关闭想法再重开草稿，发送后预览，模拟异书换版被拒，恢复原件后分别打开。再从参考窗的两条想法气泡中点回主书第二章，主窗保持第一章。整段组合操作的进度提交计数为零。截图中 `mirror` 为双窗标注，`preview` 为出处快照，`source` 为打开后短时标亮的原文，`nested` 为参考窗内再次核对。

换版提示曾挤压正文，导致继续时采用重排后的可见范围。桌面样本的参考位置尾端从 1336 变为 1290。现单独保留最后一次主动导航的位置，重试时核对完整 CFI。早期模拟回执缺少 `progressHlc`，队列会重试同一条请求。脚本现返回带版本的书籍记录。单测另验删除、缺件、改名、换版、跨库、同库新代次、迟到的消息和站点存储写入失败。

在 2.1 根目录运行。需要本机已安装的网页依赖、Python 3、Playwright 和对应浏览器。

```bash
review=/root/anx-reader-2.1-review
export TMPDIR="$review/work/tmp"
ev="$review/evidence/phase34/epub-reference/current"
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{epub-reference.test.ts,reader-handoff.test.tsx,epub-phase4.test.ts,reading-outbox.test.tsx,pending-notes.test.ts,reader-back-search.test.tsx})
PLAYWRIGHT=/tmp/curl170/node_modules/playwright-core/index.js CHROME=/tmp/chromium EVIDENCE="$ev/138" node scripts/cloud_browser_epub_reference.mjs
export PLAYWRIGHT="$review/work/pdf/node_modules/playwright-core/index.mjs"
CHROME="$review/work/pdf/chromium" EVIDENCE="$ev/158" node scripts/cloud_browser_epub_reference.mjs
ENGINE=webkit CHROME="$review/work/webkit/webkit.sh" EVIDENCE="$ev/webkit" node scripts/cloud_browser_epub_reference.mjs
```

## 结果和边界

TypeScript 检查和 6 组 38 项单测通过，含[并排阅读单测](../web_client/src/__tests__/epub-reference.test.ts) 5 项。Chromium 138、158 及 Linux WebKit 27.2 均通过 1280 × 800 与 390 × 844 的整套流程。窄屏另切换到 760 × 390 再恢复，核对原参考位置仍然可见。证据目录下的 `web.log` 记录单测，`138/`、`158/`、`webkit/` 各保留 `check.log` 和 17 张成功截图。

这轮仅验证可重排 EPUB 的手工核对、批注、想法出处和继续阅读。跨格式核对与编辑复测见下节。未在本专项验证固定版式、真实服务器同步、实体设备触摸、iOS 或 macOS Safari。未接触现役书库、调用外部模型、编译或发布。

## 跨格式核对和进度条复测

按冻结版 `note_reference.dart`、`pdf_reference_preview.dart`、`pdf_context_menu.dart` 和 `epub_player.dart` 对照。与前面的并排读分开检查，避免预览原书时误动主书位置。

- [PDF 选文菜单](../web_client/src/reader/PdfSelectionMenu.tsx)点“标记”可直接保存，也可在“更多 → 标记样式”中切换高亮和划线、选择颜色。检查第二处「海上明月」的原文偏移 4–8、划线及改色，确认只改原标记。网页搜索与 EPUB 共用引擎选择，复测打开新窗口的参数与 `noopener,noreferrer`，未访问搜索服务。窄屏菜单移至首行选文下方，保留被选文字可见。见[新菜单复测](reading-2.1-acceptance-reader.md#pdf-选文菜单复测)。
- PDF 与 EPUB 的想法、回复都可从暂存或已有笔记选取另一出处。[编辑想法](../web_client/src/reader/ThoughtThreadPanel.tsx)可保留、更换或移除出处。只改出处时不传新的正文或删除回复指令，离线待传区分未改、替换和明确移除。实测主楼已有回复时换成 PDF 选文再移除，回复仍在。离线三种状态用单测核对。
- [PDF 出处](../web_client/src/reader/PdfReferencePreview.tsx)先看快照，再核对原页。复用 PDF.js 的选文定位与页面渲染，可翻页、回出处页和放大。实测 PDF 与 EPUB 分别打开 PDF 第二处选文，EPUB 再换成区域并放大，换版拒绝后仍可看快照。[从 PDF 打开 EPUB](../web_client/src/reader/EpubSourcePreview.tsx)沿用参考窗，覆盖当前页面，关闭后返回原来的 PDF 讨论。检查期间两书均无额外进度提交。此入口使用 EPUB 阅读样式和系统字体，未加载自定义字体文件。
- [进度条](../web_client/src/reader/EpubProgressSlider.tsx)从约 10% 拖至 70%，拖动过程只显示预览。记录 Foliate 调用次数，松手一次、落在第二章。随后按方向键递增请求编号，由原阅读框补发上一编号的位置与保存回调，核对新位置仍保留。
- 使用临时生成的中文 PDF、两本 EPUB、实际 Foliate 与 PDF.js，Playwright 拦截 API。Chromium 138、158 和 Linux WebKit 27.2 分别跑 1280 × 800 与 390 × 844。EPUB 用 DOM Range 与 pointerup，PDF 用 Range 与 mouseup。没有实测系统触控选文、加密 PDF 出处的输密重试、固定版式、真实跨端同步或外部服务。主阅读器处理加密文档的结果另见 [PDF 专项](reading-2.1-phase4-pdf.md)。

证据保存在 `../anx-reader-2.1-review/evidence/phase34/reader-actions`。三个 `actions-*.log` 与同名截图目录对应上述浏览器。另有 `reference-158.log` 复跑原双窗流程，`unit.log` 为 6 组 45 项通过，`types.log` 为无输出的 TypeScript 检查。设置浏览器环境同上，另需 Dart、pdftoppm 和中文字体。复跑时在仓库根执行以下命令，WebKit 增设 `ENGINE=webkit`。

```sh
READER_ACTIONS=1 EVIDENCE="$review/evidence/phase34/reader-actions/actions-158" node scripts/cloud_browser_epub_reference.mjs
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{epub-reference.test.ts,pdf-reader.test.ts,reading-outbox.test.tsx,reader-handoff.test.tsx,epub-phase4.test.ts,web_client.test.ts})
```
