# 2.1 单书显示与翻译偏好复核

## 问题界定

原生端已能按原件同步 EPUB 翻译排版、PDF 阅读设置和漫画设置。网页此前只读书库默认值及浏览器缓存，打开同一本书时可能与手机不同。原生划词和全文翻译也可分别选语言和服务，网页只看云库服务时可能译成另一种语言。

本轮用合成书和临时云库验证。两个原生工作区运行 Flutter 的偏好同步和本地数据库代码，分别以 Android、Windows 的设备身份登录，中间分别使用 Chromium 138 和 158 打开网页。没有使用真机、个人书库、生产服务或付费翻译。

## 现在怎样使用

- 在网页阅读器打开原件，PDF 和漫画先采用这一本的设置。修改后其他设备能收到。恢复默认会清除本书覆盖。网页缩放、适配方式、漫画底色仍留在浏览器。
- EPUB 翻译菜单标出本书偏好的排版，显示窄屏上下对照选择。点选翻译模式才会按当前云库服务翻译。关掉译文保留排版。自动恢复需要在当前浏览器对这一本书单独确认，原生端的授权不会传来。使用云库翻译的原生阅读器也沿用该书排版。
- 在网页「设置 → 服务」分别修改划词和全文的源语言、目标语言。指定后优先使用该语言，跟随默认时网页采用云库服务默认值，原生端采用原有默认规则。全文译名表与全文目标语言对应。
- 原生端选中的服务和已添加的服务供核对。网页翻译使用云库实际配置的供应商。若划词时两边服务不同，网页显示实际目标并询问，取消不会发送选中文字。全文模式选择处同时显示云库服务、目标语言和原生端服务。修改语言不会改动服务、密钥或联网授权。

## 读写边界

[单书接口](../server/lib/routes/taxonomy_routes.dart)核对书籍状态、文件版本、原件摘要和格式。每次编辑携带已读版本，版本过期或有未解决的冲突时拒绝写入。未确认原件时只在浏览器调整，不把 TXT 来源摘要当作转换后 EPUB 的身份。服务端按原生版本记录合并新旧设备的提交。相同原件在两台设备上的本地编号可以不同。

[共享字段](../server/lib/services/shared_preferences.dart)按[原生单书规则](../lib/service/sync/v2/book_settings_codec.dart)限定范围。保存漫画设置时只更新用户改过的项。PDF 保存完整显示组合。EPUB 只存模式和窄屏排版，普通逐段双语且不开上下对照时恢复默认。翻译服务列表和选中项在网页的共享偏好入口只读。旧提示词沿用[原生迁移次序](../lib/service/sync/v2/work_preferences_codec.dart)，不覆盖已经清空的翻译要求。

## 合成回归

在仓库根目录准备 Flutter 依赖、服务端依赖、网页开发依赖及 Chromium，设置 `CHROME` 为浏览器路径、`PLAYWRIGHT_CORE` 为本地 playwright-core 的 index.mjs 绝对路径。可用 `EVIDENCE` 指定本次截图目录。测试自行启动和回收临时服务、书库、网页开发服务器及模拟翻译上游。

```sh
ANX_TEST_BOOK_PREFERENCES=1 flutter test --no-pub -r expanded test/service/cloud_book_preferences_test.dart
flutter test --no-pub test/service/book_settings_codec_test.dart test/service/cloud_service_server_test.dart test/service/epub_translation_resume_test.dart test/service/work_preferences_codec_test.dart
(cd server && dart test test/shared_display_test.dart)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run --maxWorkers=2)
PLAYWRIGHT="$PLAYWRIGHT_CORE" node scripts/cloud_browser_epub.mjs
```

[原生测试](../test/service/cloud_book_preferences_test.dart)与[浏览器步骤](../scripts/cloud_browser_book_preferences.mjs)共用同一个测试服务。证据位于复核目录的 `evidence/phase34/preferences/reading/`。

| 检查 | 结果和依据 |
| --- | --- |
| 7 本书和 5 个翻译字段 | 3 本 EPUB 分别显示平行、逐句、仅译文。1 本 PDF 显示双页、护眼和右向左。3 本漫画分别使用右向左双页、长条、左向右拆页，宽度和裁白独立。七册开书没有翻译 POST，打开页面没有回写偏好。见 `three-clients.log`、`chromium138/three-clients.log` 和对应截图。 |
| 反向修改及陈旧重传 | 网页改变 EPUB 上下对照、PDF 旋转和漫画方向，清除另一本漫画覆盖，把划词目标从法语改为日语。原生旧快照重传后，第二份原生库按 101 起的本地编号接收，保留其余字段。再次同步上传为零。 |
| 实际发送目标 | 云库默认简体中文，原生划词法语、全文德语。选择和取消不同服务的确认后，只有确认的划词与主动选择的宽屏全文模式发往本机模拟上游，语言分别为法语、德语。窄屏取消上下对照时按原规则点句才发送。 |
| 边界和回归 | `server.log` 检查异版、越界字段、过期写入、冲突、旧提示词和清空。`native.log` 检查按书授权隔离、云库服务及编码。`epub/run.log` 复查仅缓存、明确自动恢复、改目标暂停、按书清缓存和译名表。`tsc.log`、`vitest.log` 为网页类型检查和单元回归。 |

## 2.0.17 迁入后的书页

冻结版单机备份用 `readStyle` 保存排版，另有 `font`、`bgimg` 和 `readTheme`。自选字体按文件名识别。旧 ZIP 中的字体选择包括名称、标签和文件名，背景选择包括日夜两张图。仅靠当前共享接口的字段校验会漏掉这些本地格式。导入时由[偏好转换](../server/lib/services/shared_preferences.dart)一次性整理为分组记录，已存在的分组版本、清空和冲突优先。Web 和原生均按名称摘要查找可用资源，原设备的目录不能成为目标设备的访问路径。

| 检查 | 结果与边界 |
| --- | --- |
| ZIP 到真实网页书页 | 浏览器脚本（旧版 `git show 82eec24f:scripts/cloud_browser_legacy_reading.mjs`）使用合成设置（旧版 `git show 82eec24f:scripts/fixtures/legacy_reading_2_0_17.json`）、临时数据库、EPUB、自带字体和两张背景图，实际跑 CLI 导入预览与确认，再启动临时 Dart 云库。浏览器实测正文应用 SourceHanSerifSC-Regular.otf，字重 500、字间距 1.1 px、单栏、纸色 `#F1E2D3` 和墨色 `#16425A`，夜间图 bg2.jpg 请求成功，“汉字”转为“漢字”。代码高亮仅检查了主题值，合成书没有代码块。 |
| 两个独立浏览器配置 | 旧备份带有已开启的 CSS 和替换。新端先保留原始文字与墨色。勾选“在此浏览器启用”后正文变绿，预览分章并应用，手动启用替换后正文出现译名，刷新仍保留。另一窗口保持原字和原色。分章规则可共享，应用后的目录按本机、书库、代次、书籍和文件版本区分。选择时无偏好回写。 |
| 离线窗口重连 | 一端断网，另一端修改阅读配色、CSS、日夜模式和字体。断网端保留当前样式，重连后收到新墨色 `#133856`、新纸色 `#E9F2FA`、日间图 bg1.jpg 和系统字体。新 CSS 需重新同意，先前本机已选的替换仍有效。全程只出现一次主动偏好修改，无外站、模型或翻译请求。 |
| 原生收发及缺文件 | 复用[原生回环](../test/service/cloud_sync_test.dart)中的 `portable preferences survive CLI import` 和 `sync/preflight/native-prefs-1.log`。原生工作区读回字号 1.65、行距 1.7、有效文字颜色、字体标识和背景，CSS 保持关闭。关闭分组、重新启用、模拟另一台设备和原生端反向更新均有断言。缺少新字体时保留本机选择。实际启动书页的样式传参见[原生加载](../lib/utils/webView/gererate_url.dart)和[阅读中更新](../lib/page/book_player/epub_player.dart)。这是两组独立回环，原生只验证到偏好、资源解析与传参源码，没有拍摄 Android WebView 或 Windows 桌面窗口。 |
| 换库及同库恢复 | [作用域测试](../web_client/src/__tests__/reader-style-scope.test.ts)核对离线窗口遇到代次变化会拒绝切换。重新登录另一库或新代次不会带入原有字号、纸色、CSS 开关与替换启用状态，回到原库原代次可恢复。底图请求携带匹配的库和代次。 |

2.1.1 起不再提供旧库转换。使用当前版合成资料复跑读书偏好时，在项目根目录执行 `node scripts/cloud_browser_reading_preferences.mjs`。依赖本机 Dart、Python 3、网页依赖和 Playwright。`PLAYWRIGHT` 指向 playwright-core 入口，`CHROME` 指向待测程序，WebKit 另设 `ENGINE=webkit`，`EVIDENCE` 指向截图保存目录。合成回归证据以 `../anx-reader-2.1-review/evidence/phase34/` 为根，网页见 `preferences/legacy-reading/{138,158,webkit}/browser.log` 及各自的 `migrated.png`、`rules.png`、`reconnected.png`。未使用私库、外网服务或已安装的真实设备。Linux WebKit 测试不等同于真实 Safari。

Chromium 138、158 和 Linux WebKit 27.2 均通过上述网页检查，截图按此顺序见同一目录的 `contact.png`。网页作用域、样式、参考窗和阅读偏好 4 个测试文件 21 项通过，见 `vitest.log` 和 `tsc.log`。简繁转换验证的是读入和应用现有选项，原有转换表覆盖有限，例如合成书里的“标记”变成“标記”，并未覆盖所有简繁字。

### 简繁转换与原始定位

2.0.17 和 2.1 使用相同的[本机逐字转换](../assets/foliate-js/src/book.js)。[网页阅读框](../web_client/public/reader-frame.html)加载源码模块，[原生入口](../assets/foliate-js/index.html)在 Apple 或 Chrome 100 以上加载源码模块，在其他环境加载随包脚本。两版的转换函数摘要相同，两个随包脚本也都包含原来的 1,275 项简繁字表。未收录的字维持原字。例如“汉字书页”可变成“漢字書頁”，而“标记”变成“标記”，“標記”变成“標记”。本轮保留冻结版覆盖范围。

[双向切换测试](../scripts/cloud_browser_chinese_conversion.mjs)在 Chromium 138、158 和 Linux WebKit 27.2 分别打开 2.1 网页阅读框、两个版本的原生入口及各自随包脚本，共 15 次。用同一段合成 EPUB 依次切换原文、简转繁、繁转简和还原原文。每次都用初始 CFI 选回同一段，核对首尾上下文与重新生成的 CFI，还原后文字逐字一致。没有外部请求或转换引起的网页进度上报。原生入口由浏览器模拟不同 UA 来选择脚本，未在真机上执行。

复跑命令为 `node scripts/cloud_browser_chinese_conversion.mjs`，浏览器环境同上，另设 `FROZEN_READER_ROOT` 只读对照 2.0.17 的项目目录。证据见 `preferences/legacy-reading/{138,158,webkit}/chinese-conversion.log`。
