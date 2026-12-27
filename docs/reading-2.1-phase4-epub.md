# 第四阶段 · 网页 EPUB 阅读

## 问题界定

读者从另一台设备接着看书，需要保留原来的位置、原文和讨论。调整排版或修正译名后仍应找到同一句。换版引文、自动翻译和其他设备传来的进度都需要避免误操作。按[接手计划](reading-2.1-takeover.md)第三、四阶段和[旧计划的 EPUB 条目](reading-2.1-plan.md)核对，沿用 2.0.17 的 Foliate 阅读引擎。未改动引擎源码或打包文件。

下图为 Chromium 158 中 390 × 844 的实际网页。依次是排版、应用前预览分章、窄屏上下对照。服务只连本地合成书库和模拟模型，图中的译文用于核对位置与译名。

![网页排版、分章预览和双语对照](images/reading-2.1-phase4-epub.png)

同书回看与异书核对见[并排阅读复核](reading-2.1-epub-reference.md)，包括参考位置、换版拦截和接读。

## 使用和验证

还没发出第一条想法时也能直接续写，详见[选文与回复草稿、旧稿取回和换版验证](reading-2.1-phase4-drafts.md)。

| 路径 | 已核对的行为 |
| --- | --- |
| 排版和纸张 | 阅读栏和设置共用[排版面板](../web_client/src/reader/EpubStylePanel.tsx)。支持字号、字重、行距、字距、段距、缩进、标题、边距、自动或指定分栏、书写方向、对齐、简繁转换、代码配色、保留原排版、四种翻页方式。墨水屏保留原配色设置，显示时关闭背景图。浏览器实测单栏、居中、字重、保存配色、内置纸张、上传字体和图片，并核对真实字体加载状态和正文 CSS 计算样式。 |
| 共享设置 | [偏好转换](../web_client/src/reader/useEpubStyle.ts)只提交改过的字段，保留原生字号配置中的其他值。内置背景沿用 6 张图片和 6 组日夜纸纹，上传资源按原生文件名标识对应。只同步通过检查的 CSS 文本，外部资源及导入语句不执行。首次启用或换入其他端的新 CSS 时要在本浏览器勾选。单书规则及上传资源的标识计算需要 HTTPS 或本机地址。 |
| 原文、聚焦和批注 | 脚注可关闭，插图可放大，阅读聚焦可切换句子。[选文菜单](reading-2.1-acceptance-reader.md#epub-选文菜单复测)提供词、句、段与撤销、高亮或划线、想法、翻译、解释、替换、搜索、复制、摘录和带原文提问。朗读从顶部工具栏开启。浏览器用真实 DOM Range 和 pointerup 触发 Foliate，核对整句、撤销、持久化高亮、解释和翻译。把 Nora 显示成 Nora（测试）后，高亮仍保存 Nora 和原文 CFI。 |
| 分章、替换和译名 | [规则面板](../web_client/src/reader/ReadingRulesPanel.tsx)提供补齐目录、按标题、五种预设和自定义规则。先测试样例、预览，再应用或恢复原目录。定义按库同步，已应用目录按本机、库代次、书和文件版本保存。替换可限单书、全库、原文或译文，预览和实际替换使用同一 Worker，超时保留原文。异端规则要在本浏览器启用。实测新建分章、按标记跨章跳转、编辑替换、两书隔离、中英译名隔离、改译名及删除最后一项。 |
| 逐句与平行翻译 | 窄屏默认点句，可改为上下对照，宽屏左右对照。两句同段各自对齐，关闭后还原。用模拟上游核对译名和临时解释。按[原生翻译会话](../lib/service/translate/epub_translation.dart)区分手动、仅缓存和确认后自动恢复。重开仅缓存时上游计数不变，选择自动并确认后清空缓存再开会重译。切换目标语言回到手动。单书清除后用仅缓存接口复查未命中。授权留在本浏览器，按库代次、书、原件、目标语言、模型与译名等隔离，服务端逐次检查设置。 |
| 目录、定位和进度 | 书签可加可撤销。书内搜索能跳回命中章节。全库结果携带的章节链接和版本都匹配才进入指定章，版本不符时不挂载阅读框。另一浏览器会话提交位置后，当前页面保持不动，读者可留在这里，也可跳过去再回到原处。实测跨会话 SSE、跳转和撤销。引文默认预览、楼内回复和时长沿用[第三阶段复核](reading-2.1-phase3-recheck.md)。 |

## 复跑和证据

在 2.1 根目录运行。需要已安装的网页、服务端和 Flutter 依赖，另用 Python 标准库生成两本 EPUB。脚本启动回环 Dart 服务、Vite 和模拟上游，结束时清理临时数据。证据在工作区外的 `../anx-reader-2.1-review/evidence/phase34/epub/`。根目录对应 Chromium 138，`158/` 对应 Chromium 158，每套保留 `check.log` 和编号 01 至 16 的原图。

```bash
review=/root/anx-reader-2.1-review
ev="$review/evidence/phase34/epub"
export TMPDIR="$review/work/tmp"
export PATH=/tmp/flutter/bin/cache/dart-sdk/bin:/tmp/flutter/bin:$PATH
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{epub-phase4.test.ts,reader-handoff.test.tsx,web_client.test.ts,reading-outbox.test.tsx})
PLAYWRIGHT=/tmp/curl170/node_modules/playwright-core/index.js CHROME=/tmp/chromium EVIDENCE="$ev" node scripts/cloud_browser_epub.mjs
PLAYWRIGHT="$review/work/pdf/node_modules/playwright-core/index.mjs" CHROME="$review/work/pdf/chromium" EVIDENCE="$ev/158" node scripts/cloud_browser_epub.mjs
(cd server && dart analyze test/epub_handoff_test.dart && dart test -r expanded test/epub_handoff_test.dart test/legacy_import_test.dart --name 'missing chat image|damaged local attachment')
mkdir -p "$ev/handoff"
CHROME=/tmp/chromium EVIDENCE="$ev/handoff" flutter test --no-pub -r expanded test/service/cloud_sync_test.dart --plain-name 'legacy TXT through phone'
```

[网页专项脚本](../scripts/cloud_browser_epub.mjs)和[七项新增单测](../web_client/src/__tests__/epub-phase4.test.ts)可单独复查。四个单测文件共 31 项通过，TypeScript 检查通过。复核中验证了两个反例。退出聚焦后有时只返回一个位置点，区间判断会漏掉该处书签，现同时核对起点相等。旧脚本只发 mouseup 不触发真实桥接，改用引擎实际监听的 pointerup。详见 `bookmark-before.log`、`bookmark-cfi.log` 和 `mouseup-fixture.log`。

[跨端接力单项](../test/service/cloud_sync_test.dart)用 Chromium 138 和 Linux Flutter 独立临时库复跑通过。合成旧 TXT 转 EPUB 后从手机进度续读，实测断线关页、重开草稿、恢复后丢失一次回执仍只保存一条想法。实际点击气泡和高亮回到讨论，邀请 AI 后追加回复，预览引文关窗前后进度一致，过时会话或不匹配消息被拒。翻译关闭期间直接调用桥接不会请求上游，选择窄屏点句后，逐句和平行两次读取共用同一批两句译文。新电脑和从备份恢复的空库也能读回原进度、时长、四条讨论、追问和旧图。见 `handoff/handoff.log` 和同目录七张截图。

首次复跑停在迁入预检。旧断言寻找文件名，现行导入器对缺图会明确报告数量并保存原有对话。测试改为核对退出码、错误、警告、会话数和内嵌图片数。另在[附件专项](../server/test/epub_handoff_test.dart)用相同引用模拟两种情况。缺图保留完整文字、回复、书籍归属和缺图标志，同名文件内容不符会拦截。两项服务端测试通过，新增测试文件分析无误。见 `handoff/old-assertion.log`、`handoff/legacy-images.log` 和 `handoff/legacy-analyze.log`。

另见[Linux WebKit 对照检查](reading-2.1-phase4-webkit.md)。复测发现 WebKit 无法通过书页 CSS 加载受保护的字体，已改为由登录页所在的同源阅读器读取并释放临时地址。增补一项字体回退单测后共 32 项通过。Chromium 138、158 及 WebKit 27.2 三组 EPUB 脚本均通过，复跑结果分别在 `../anx-reader-2.1-review/evidence/phase34/webkit/{138,158,epub}/`。

## 验证边界

测试使用本机 Chromium 的宽窄视口和合成资料。未经过 Android 长按、软键盘、Windows 安装包、Safari、实际外部翻译服务或生产部署。标题正则沿用原引擎扫描，未测极端复杂表达式与大型分章书的耗时。规则冲突存在时网页阻止覆盖，仍需在原生端处理。设置中的全部方向、翻页手势、配色组合未逐项做三端画面对照。未进行正式编译、打包和发布。
