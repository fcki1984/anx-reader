# 第四阶段 · 网页书架与笔记中心

## 问题界定

原实现能筛出一个标签、能创建文件夹，但无法直接给书加标签、调整卷序或补图。书籍详情只有 EPUB 能打开。笔记页把楼中楼从展示列表中移走后，继续用这份列表导出，默认漏回复。旧库中有封面与进度、原件暂缺的漫画仍属于书架，不能因为文件名相同就把别的版本挂上去。

按[接手计划](reading-2.1-takeover.md)和[原计划第 3.2 节](reading-2.1-plan.md)的书架、标签、笔记中心核对。对照冻结版的 `providers/book_list.dart`、`page/home_page/bookshelf_page.dart`、`page/book_detail.dart`、`page/home_page/notes_page.dart` 和 `service/sync/v2/thought_conflicts.dart`。只用新建的合成库，未读写实际存档。

## 使用与回归

| 目标 | 实现和判断依据 |
| --- | --- |
| 找书、续读 | 书籍和漫画分区、书名与作者、未读／在读／已读完／缺原件、同时满足多标签及无标签。普通书按 2% 和 98% 分界，漫画按真实最后一页，舍入不越界。续读排除缺原件和读完的书。可按书名、作者、最近阅读、进度、导入时间升降序排列，列表和网格沿用云库共享偏好。连接状态由导航外壳显示。 |
| 整理 | 选择文件夹查看，书可拖入文件夹或根目录，窄屏用「整理」多选移动或加标签。文件夹内拖动或按前后箭头调整，排序存为原生的书籍键数组，清空为 `[]`。筛选后调整只替换可见位置。文件夹和标签可新建、改名、删除，标签可改色。改名按原生派生键更新关联，包含最近删除中的书。删除文件夹让书回根目录，删除标签同时移除关联，重建同名标签不恢复旧关系。 |
| 书籍详情 | 可修改书名、作者、简介、半星评分、归档和标签，选图预览后保存。封面在浏览器转为最长边 1600 像素的 JPEG，服务端核对尺寸和版本后连同书目提交，旧页面不会覆盖新元数据。读书进度与书目分开。详情和卡片共用打开判断，支持 EPUB、PDF、CBZ、FB2、MOBI、AZW3，TXT 上传后走 EPUB。可下载原件、转入该书笔记。 |
| 缺原件 | 14 本合成漫画都有封面和 60% 进度，书架显示「缺原件」。直接导入匹配 CBZ 或在详情里点「补原件」都会补回原书。单书补件对照原文件 MD5 和格式，同名不同内容拒绝写入。普通导入不同内容视为另一本。验证了补回前后键、书名、分组、封面、阅读位置、进度版本和笔记数不变。 |
| 上传与最近删除 | 浏览器传 File，Dart 按写盘速度流式计算摘要、写入临时文件，EPUB 从文件读取目录和元数据。按代理配置限制单次请求 2 GiB。TXT 转 EPUB 要解码全文，网页单独限 32 MiB。导入结果分新书、补件、重复、仍在最近删除、失败。30 天内可恢复，删除书的笔记退出正常列表。 |
| 笔记和讨论 | 最近与按书两种入口，宽屏按书分栏。支持书名、书籍、关键词、标签、颜色、类型、创建时间及书内位置，纯划线排除含想法的批注。书签单列，PDF 区域复用缩略图。匹配集保留每个回复，再排成两级，能单独搜索回复，打开原有讨论面板继续回复。只改颜色不改正文。冲突支持选择、合并、全部保留为独立想法。沿用原生派生 ID 和原作者、回复对象、引用及摘录来源，整次处理带版本检查。 |
| 导出与出处 | Markdown、JSON 和 CSV 覆盖全部匹配项，含子楼、AI 身份、回复关系和未解决版本。支持复制及独立导出排序。预览显示保存的原文、书名、作者、位置、版本，关闭不进阅读器，点「从这里继续读」才传定位和版本。实测 CBZ 第 3 页打开第 4 页的笔记，关预览仍第 3 页，确认继续后读取第 4 页图片。 |

## 复跑和证据

在 2.1 工作区根目录运行。脚本自行启动回环 Dart 服务、Vite 和新浏览器上下文，用完关闭并删除合成库。浏览器依赖在审查目录的 `work/pdf` 下。

```bash
export PATH=/tmp/flutter/bin:$PATH
export TMPDIR=/root/anx-reader-2.1-review/work/tmp
ev=/root/anx-reader-2.1-review/evidence/phase34/shelf
(cd server && dart analyze lib/routes/{library,notes,taxonomy}_routes.dart lib/import/book_importer.dart lib/storage/{epub_metadata,blob_store}.dart test/{shelf_test,fixtures/shelf_fixture}.dart)
(cd server && dart test test/shelf_test.dart test/server_test.dart -r expanded)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{reading-outbox.test.tsx,web_client.test.ts,shelf-notes.test.ts})
node "$ev/browser.mjs"
CHROMIUM=/tmp/chromium node "$ev/browser.mjs"
```

- `analyze.log`、`types.log` 无错误。冷启动环境的 Dart 格式化提示找不到根目录 Flutter lint 配置，服务端目标文件分析无问题。
- `server.log` 共 19 项通过，1 项可选本地 ONNX 未配置跳过。独立 `server-shelf.log` 6 项通过，含 64 MiB 分块上传、multipart、传输中断临时文件清理、错误版本和超限回归。`oversize-before.log` 记录旧失败，提前取消流会让分块请求拿不到 HTTP 响应。现丢弃超限部分并返回 413，32 MiB 加 1 字节 TXT 无残留书目。
- `web.log` 21 项通过，包含断线保存、删除、草稿、分类和导出。浏览器实际解析下载内容，JSON 以 `isAiThought` 标记作者，最初脚本误找大写字面量 AI，已修正断言后重跑。
- `browser.log`、`browser138.log` 记录 Chromium 158 和 138。图见 `missing-shelf.png`、`missing.png`、`detail.png`、`shelf-narrow.png`、`shelf-wide.png`、`notes-wide.png`、`conflict.png`、`preview.png` 和 `large-list.png`。宽度 390 与 1280。最后一项模拟返回 2500 本书，首轮渲染 72 本，能找到第 2500 本，列表偏好重载保留。其他步骤走临时服务端。

## 追加核对 · 原生漫画补件

原生端关闭漫画传输后，封面、列表和续读仍能显示「缺原件」。只有云端有文件时不误报双缺，点书会提示传输开关。目录未知时只解释本机状态。补件先核对临时副本摘要，兼容旧 Windows 路径。原件缺失而封面仍在的书不需要改动书目，直接标记该书待同步并更新打开的卡片，保留用户手动设置的漫画传输权限。只有用户开启传输后，同步引擎才可发送 CBZ。

```bash
flutter gen-l10n
flutter test --no-pub -r expanded test/service/comic/comic_library_test.dart test/widgets/bookshelf_layout_test.dart
flutter test --no-pub -r expanded test/widgets/comic_repair_test.dart
```

- `native-shelf.log` 23 项通过。含确认后换成同名不同内容的有效 CBZ 被拒、临时目录清理、补回后封面字节和书目逐字段保留、重复导入不产生待传记录。
- `native-repair.log` 1 项通过。用临时 SQLite 数据库和模拟云目录建 14 本两端都缺原件的书，另加 1 本仅云端有原件的对照。通过实际导入入口补回 1 本改过文件名的 CBZ，14 变 13，原卡片立即可读，仍在第 3 页，待传登记当前书。云目录只查一次。该测试未连接真实服务器或使用用户存档。

## 仍需区分的范围

以上网页与原生组件回归均用合成数据。2500 本检查覆盖浏览器列表与查找，服务端仍整表返回书目和笔记，未测真实大库的传输时延或接近 2 GiB 的极限。浏览器脚本实际打开漫画，其他格式的详情入口共用判断已单测，实际解析、EPUB 定位、PDF 区域和原生端回传需结合对应路径报告。没有生产迁移、实机、Safari、正式编译或发布。按现有原生书架提供单层文件夹，若迁入已有子目录，服务端阻止直接删除或改名其父目录以保住归属。

## 追加核对 · 会话中的修改提议

对照 2.0.17 的八类工具。模型每次只能提交结构化草稿。服务端从已保存的回答中取出原提议，核对提议 ID、待确认状态、会话与版本、所属书、当前授权和受影响记录。浏览器按条确认或取消，不回传可执行补丁。状态和书库变更在同一 SQLite 事务中提交，取消无需继续授权。全局会话按精确书键指定目标，书内会话不能转给另一本书。

| 已确认的操作 | 实际范围 |
| --- | --- |
| 书架整理、标签 | 按书移动、移出、新建缺少的目标目录或标签，全局可改名、删除空目录、管理标签颜色。可按书审阅，或在全局会话按一批确认。已有标签及最终列表可对照。改名复用书架接口的关联迁移。 |
| 书内笔记 | 保存为有 AI 身份的想法。定位来自阅读器。没有定位会明示，不由模型编造跳转位置。 |
| 会话 | 改标题、增减标签、归档或取消归档，保留消息、无关标签和字段变更时间。无删除会话权限。另行授权查标题和标签，不返回消息正文。 |
| 角色、技能、个人记忆 | 限自定义角色或技能的新建、修改和删除。记忆支持新增、修改、合并、忘记。涉及旧项时按版本在界面核对原内容，不把旧指令、旧记忆写入提议或作为工具结果发给模型。合并涉及的任一原项变更时整次拒绝。 |
| EPUB 规则 | 仅当前 EPUB 可提议。分章规则支持自定义项的新建、修改和删除，保存规则与应用到本书分开。显示替换支持本书新建或修改，不写全库替换或改原文。确认后链接携带书键、文件摘要、规则 ID，在既有阅读规则面板定位。用户可预览，另行决定是否应用。分章定义随库同步，本机目录与启用状态保持独立。查询分章规则名或本书替换内容分别授权，均不读取正文。 |

复跑和证据仍在本页所述目录。工具查询每次至多 20 个匹配项，可用关键词缩小范围。一轮最多 24 张草稿，单批至少 1 项、至多 20 项。过期或有冲突时需要重新核对。取消不会自动重试。没有接入付费模型。

```bash
(cd server && dart analyze lib/services/reading_proposals.dart lib/routes/taxonomy_routes.dart test/reading_proposals_test.dart)
(cd server && dart test -r expanded -j 1 test/reading_proposals_test.dart test/shelf_test.dart)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/reading-proposals.test.tsx)
```

- `proposals-server.log` 10 项提议与 6 项书架回归通过。回环 HTTP 验证错误授权、错书、旧版本、取消后重放均返回 409。同一提议并发两次确认，只有一次 200，另一次 409。另验替换原件后旧分章提议失败。
- `proposals-web.log` 5 项组件检查通过，包括逐条确认与取消、防连点、授权撤回、原记忆版本变化、按书籍版本和分章 ID 进入规则面板、预览与应用分两步。`proposals-analyze.log` 和 `proposals-types.log` 无错误。
- 这些检查使用合成云库、模拟工具参数及组件内的阅读器桥接替身。完整会话授权入口、模型协议和真实 EPUB 扫描需结合会话与阅读器专项结果核对。没有把组件测试当成整页浏览器或真机验证。

## 追加核对 · 网页单书详情与整理

对应[书架清单](reading-2.1-acceptance-library.md) L03、L06–L10、L12、S06 和 G03 的书架部分。另查冻结树的 `dao/reading_time.dart`、`widgets/bookshelf/book_opened_folder.dart`、`page/settings_page/appearance.dart` 和 `service/book.dart`。

| 操作 | 实际行为和边界 |
| --- | --- |
| 书架和统计页打开详情 | 显示导入日期、上次阅读日期、首次阅读序号及每日时长条形图，按秒列出每天合计。只计已提交的正时长，旧记录按日期前十位归入当天，没有记录不排序。原生同一天按本机书号，云端没有该编号，网页以导入时间、书籍键决定同日先后，没有在架书目的时长仍参与排序。漫画和 PDF 续读及详情有页码。沿用冻结版 `LocalBookChapter` 的本机规则，网页在保存进度后记下章节名，按库、代际、原件摘要和精确位置匹配。新设备没有本机标签时不猜章节。保存原始 TXT 的条目标注「TXT 转 EPUB」，下载使用 TXT 后缀。 |
| 恢复原封面 | 选择后可取消，保存才提交。EPUB、CBZ、PDF 分别复用书内图片、漫画封面和 Poppler 第一页。FB2、FB2.ZIP 只读内嵌图片，不追踪外链。MOBI、AZW3 用同源 Foliate，和 FB2 一样在浏览器生成 JPEG 预览。云端在修改前后核对书目版本、原件和旧封面摘要。失败保留旧封面和此次编辑。缺原件先补回。 |
| 整理 | 在全部文件夹或根目录，把一本书拖到另一本书上，确认名称后才建组和移动。两本任一本已变，整次拒绝。文件夹内保持拖动和箭头快捷调整，筛选时只替换可见位置。「手动排序」可查看包含隐藏书在内的完整列表，取消不写，保存时核对文件夹版本和成员。 |
| 标签与导入 | 详情新建标签后自动选中，保存详情时绑定。删除前显示全库关联本数，含最近删除。确认后关联有变化则拒绝，需重新打开。批量导入逐项列出全部失败文件及原因，可按原目标文件夹只重试失败项。清单只留在当前书架页面，刷新后需重新选文件。 |
| 设置 → 外观 → 书架外观 | 网格宽度 80–260、步长 10、默认 120，随屏幕和最小字号适配，和原生一样为设备设置。浏览器按库与代际保存。叠放／四格预览使用当前筛选和手动顺序。列表、文件夹样式、默认封面书名和作者、原图完整显示按共享偏好逐项保存。 |

合成数据复跑目录为 `../anx-reader-2.1-review/evidence/phase34/shelf-detail`。使用新建临时库、回环服务及全新浏览器上下文，阻止非本机请求。Dart 测试需 Poppler 的 `pdftoppm` 才会运行 PDF 项。

```bash
export PATH=/tmp/flutter/bin:$PATH TMPDIR=/root/anx-reader-2.1-review/work/tmp
ev=/root/anx-reader-2.1-review/evidence/phase34/shelf-detail
(cd server && dart analyze lib/routes/{taxonomy,library}_routes.dart test/shelf_test.dart && dart test test/shelf_test.dart test/shared_display_test.dart test/reading_proposals_test.dart -r expanded)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{shelf-detail.test.ts,shelf-notes.test.ts,visual-settings.test.ts,reading-outbox.test.tsx,progress-conflict.test.tsx,library-conversation.test.tsx})
node "$ev/browser.mjs"
CHROMIUM=/tmp/chromium node "$ev/browser.mjs"
WEBKIT=/root/anx-reader-2.1-review/work/webkit/webkit.sh node "$ev/browser.mjs"
```

- `analyze.log` 和 `types.log` 无错误。`server.log` 共 22 项通过，含原图摘要恢复、拒绝错误书目／原件／封面版本、无可用封面、原件缺失、排序期间移走书、标签确认后改变关联。测试环境提供本地 Poppler，PDF 项实际执行。`web.log` 共 36 项通过，含无时长、同日排序、跨库和代际宽度、FB2 外链不访问、旧位置章节名隐藏及离线队列回归。
- `regression.log` 为原书架脚本的 Chromium 158 复跑，含 2500 本模拟书目、删除恢复、旧的快捷重排和重载。扩展用例另存为 `browser.mjs`。首次 jsdom 测试使用了缺少 `text()` 的 Blob，改用 Node Blob。首次合成 FB2.ZIP 使用了只读解包模块，改用 Python 标准库生成样本。修正后均重跑。
- 各格式仅覆盖合成样本。MOBI 与 AZW3 用最小 PalmDB 数据验证内嵌封面，未据此推断所有电子书变体的整书可读性。FB2.ZIP 单个展开的 FB2 超过 128 MiB 时不提取封面。单书详情复用全库时长查询，未压测真实大库。WPE WebKit 未替代 Safari。没有实机、正式构建、发布、真实档案和外部服务操作。
- `final138.log`、`final158.log`、`final-webkit.log` 为 Chromium 138、158、WPE WebKit 27.2 的最终扩展回归。三者均通过 12 组检查。书架实际打开详情，验证阅读序号、逐日条形图、断网恢复重试、四种 FB2／Kindle 内嵌封面、六项失败全量重试、TXT 来源、筛选重排保留异类书位、拖叠建组及外观重载。章节名用浏览器进度接口写入合成位置，再修改云端位置，重载后旧标题消失。截图按引擎分目录保存，见 `daily.png`、`appearance.png`、`failures.png`、`wide-cover.png` 和 `narrow-cover.png`。

## 追加核对 · 网页另存新版

对应[书架清单 L14](reading-2.1-acceptance-library.md)。核对冻结树 `lib/service/book_replacement.dart` 的共享书分支以及 2.1 的 `lib/service/sync/v2/sqlite_snapshot_codec.dart`。云库书保留原记录。书籍详情中「另存新版」先比较文件和书库关系，显示旧书和所选文件的格式与大小、阅读进度、笔记及批注数。未保存的详情须先处理。漫画仍只补原件。

- 同一文件不另存。缺原件且摘要、书键及格式匹配时，用户确认后走已有补件接口，重新校验文件。其他书和最近删除中的相同版本都不合并。没有可靠摘要时不能由文件名判断相同。
- 不同内容确认后新建《原书名（新版）》。沿用作者、简介、评分、封面及文件夹。跟冻结版的共享书一样，标签关联、阅读时长、会话留在原书。书号由各设备独立分配，云端以文件摘要作为跨设备标识。TXT 沿用云端导入约定，以源文件摘要建键，保留原文用于下载，提供转换后的 EPUB 阅读。
- 同一阅读格式且文件后缀相同，才可分别勾选复制进度和笔记，默认均不选。仅复制云库已有记录，待传内容继续属于旧书。包含书签、划线及想法，重新生成单书笔记键，保留回复关系、冲突版本和原有引用。冻结版在异格式时仍复制笔记，本次按确认的兼容范围收紧。换格式或新选 TXT 时从头阅读，旧进度和笔记都留在原书。即使格式相同，页码和章节也可能变化，预览会提醒核对，没有自动重定位。
- 预览临时文件按当前库、代际、登录会话、设备及旧书绑定。关闭或重选时请求清除，连接中断后由服务端超时清理，10 分钟后失效。确认时重新检查上传内容、书籍版本、选中复制的笔记版本和目标是否出现。书、笔记和同步记录在同一事务提交。若写入内容存储后发生事务冲突，未被引用的文件由现有停服清理流程识别，避免并发误删共享文件。

合成验证目录沿用 `../anx-reader-2.1-review/evidence/phase34/shelf-detail`。命令使用本地 Poppler 和 libmobi-tools。

```bash
ev=/root/anx-reader-2.1-review/evidence/phase34/shelf-detail
(cd server && dart test test/edition_test.dart test/shelf_test.dart test/shared_display_test.dart test/reading_proposals_test.dart -r expanded -j 1)
(cd server && dart test test/fts_search_test.dart -n MOBI -r expanded)
flutter test --no-pub -r expanded test/service/cloud_sync_test.dart --plain-name 'web edition keeps separate native'
node "$ev/edition.mjs"
CHROMIUM=/tmp/chromium node "$ev/edition.mjs"
WEBKIT=/root/anx-reader-2.1-review/work/webkit/webkit.sh node "$ev/edition.mjs"
```

- `edition-server.log` 28 项通过。其中 [换版服务测试](../server/test/edition_test.dart) 6 项，覆盖取消、跨设备或错书令牌、缺原件补回、复制选项四种组合、讨论及冲突分支、重复与回收站、跨格式强制复制被拒、书目或笔记并发变化、暂存内容变化和笔记键冲突回滚。另有 `edition-kindle.log` 两项检索回归，复用同一 MOBI 头部和保护标志检查。服务端与原生专项静态检查见 `edition-analyze.log`、`edition-mobile-analyze.log`。网页类型检查和 36 项相关回归结果在 `edition-types.log`、`edition-web.log`。
- `edition138.log`、`edition158.log`、`edition-webkit.log` 在全新浏览器上下文和回环临时库各通过 5 组。核对漫画无入口、未保存修改、同文件、坏文件、取消、勾选复制后新旧书及标签、重复、TXT、确认前其他写入改变进度、FB2.ZIP 和两类 Kindle 预览与取消。窄屏截图按引擎分目录保存，见 `edition-epub.png`、`edition-txt.png`、`edition-stale.png`。首轮脚本刷新后在书架还没有载入时提前调用接口，库标识校验拒绝了请求。改为等书卡出现后再继续。`edition-shelf158.log` 为加入换版入口后 Chromium 158 复跑上一节 12 组书架检查，均通过。
- [原生同步联测](../test/service/cloud_sync_test.dart) 见 `edition-mobile.log` 及最终复跑 `edition-mobile-final.log`。通过网页接口在临时服务另存 EPUB，原本已同步旧书的 Android 配置客户端和新 Windows 配置客户端调用 CloudSyncEngine 及本机 SQLite。旧书原有本机 ID 保留，两书的 ID 和路径不同，两本都有 37% 进度及笔记，标签和 75 秒阅读时长只在旧书。手机配置端仅把新版改到 62%，同步后桌面配置端旧书仍为 37%，新版为 62%。
- 以上未涉及真实设备或用户书库。联测针对原生同步元数据，未以此验收设备端读新版和实际页内命中。FB2 和压缩包内的 FB2 展开后上限 128 MiB，Kindle 检查 PalmDB 结构及保护标志。未覆盖全部电子书变体、超大书、长期断网及真机文件选择器。没有正式构建、发布或外部服务调用。

## 追加核对 · 会话批量整理书架

冻结版 `bookshelf_organize_tool.dart` 和 `bookshelf_organize_service.dart` 支持多书分组、移出与移空后的目录清理。`apply_book_tags_tool.dart` 和 `repository/tag_proposal.dart` 可以在同一份方案里合并、改色和指定每本书的完整标签。原来网页只支持逐条确认，多本书共用新目录或标签时，确认第一条后可能改变后续提议的依据。

- [书架查询](../server/lib/services/library_tools.dart)须授权「书架和分组」。可单列空目录，或按返回的目录键找书。标签字典和按书查询标签分别授权。模型调用整理工具只得到待确认方案数。界面从服务端接收预览，不接收私有执行参数。
- [整批方案](../server/lib/services/shelf_proposals.dart)限全局会话。分别勾选「调整分组」「调整标签」才有对应的工具。传入 `atomic: true` 时，1 至 20 项操作生成一张卡，缺少的目标目录或标签作为新建项单列。分组和标签分别确认。不传该参数时沿用逐项审阅。书内会话仍限本书。
- 网页按书键和目录名核对。先改名，再按最终名称移动或移出，最后复核并删除空目录。最近删除里的书和子目录仍会阻止清理。标签预览显示原列表、最终完整列表和删除全部的情况。全库合并要明确指定 `merge`，普通重名编辑会拒绝。预览显示来源与目标各自关联本数、最近删除也受影响以及可选目标颜色。
- [确认入口](../web_client/src/components/ReadingProposals.tsx)提供「确认整批应用」「取消整批」。确认时在同一事务内复核原提议、会话、书库、书籍和目录或标签关联等，任一项过期都拒绝。中途失败连同同步变更一起回滚。独立更新的阅读进度会保留。

合成数据证据在 `../anx-reader-2.1-review/evidence/phase34/shelf-proposals/`。未使用外部模型、实际账户或安装包。

```bash
(cd server && dart analyze test/shelf_proposals_test.dart lib/services/{shelf_proposals,library_tools,conversation_codec,reading_proposals}.dart)
(cd server && dart test test/shelf_proposals_test.dart test/reading_proposals_test.dart test/library_tools_test.dart test/model_transport_test.dart -r expanded -j 1)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/reading-proposals.test.tsx)
# 指定本机 PLAYWRIGHT、CHROME 或 WEBKIT、空的 EVIDENCE 目录。
CHECK_SHELF_PROPOSALS=1 DETAIL=1 node scripts/cloud_browser_assistance.mjs
```

- `analyze.log` 和 `types.log` 通过。`server.log` 的 37 项含原始查询权限、无写入预览、第二本书移动失败时的整批回滚、并发进度保留、改色合并与关联变动拒绝。`web.log` 的 7 项含整批预览、确认、撤回权限后取消。
- `{138,158,webkit}/browser.log` 和同目录截图记录 Chromium 138、158 及 WPE WebKit 27.2，窗口 390 × 800。[专项脚本](../scripts/cloud_browser_shelf_proposals.mjs)使用临时服务端、合成 TXT 和本机模拟模型，检查工具权限、空文件夹、改名、移动、移出、移空后删除、完整标签、全库合并标签与改色去重、撤权、取消及另一端改名后的整批拒绝。每轮只有预期的一次 409，未观察到站外请求。未验证实际供应商会如何选择参数或多端安装版互传。
