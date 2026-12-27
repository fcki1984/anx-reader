# 第四阶段 · 网页 EPUB 续读位置

## 问题界定

同一段文字在两块屏幕上的页首不同。用[合成长段落](../scripts/cloud_browser_epub_fixture.mjs)复现时，A 在 1080 × 758 翻两页后保存的 CFI 起点为 1852，B 在 395 × 720 上能看到 1666 到 1941。原起点已在屏内，但 B 只打开书，约 1.5 秒后就把起点写成了 1666，进度从 4.1667% 变为 2.9167%。这两个百分比只对应这本合成书。另一个反例是打开后重复应用相同的简繁设置。给文本节点重新赋值会让浏览器中已有的 Range 偏移归零，下一次重排就可能跳回段首。

## 实现

[网页阅读框](../web_client/public/reader-frame.html)在初始化完成后监听 Foliate 对翻页、手势、跨章和滚动的报告，以及主动跳转产生的导航历史。只有阅读操作会通过[网页桥接](../web_client/src/reader/foliateBridge.ts)报告新的阅读位置。重复的简繁设置直接跳过，切换转换后用原文 CFI 在当前章重新建立定位。未改动 Foliate 引擎。

[阅读页](../web_client/src/pages/ReaderPage.tsx)分开保留当前可见范围和上次阅读位置。翻页后立即调整窗口或返回书架时，计时保存和退出保存都使用此次翻页的位置。接受其他设备的位置时使用对方的 CFI 和百分比，撤销或留在原处可以恢复原来的两项值。在线从书架重新进入时先读取最新详情，避免短期查询缓存中的旧进度被用于初始化。离线冲突在阅读框就绪后应用所选位置，详见[多标签和离线进度](reading-2.1-phase4-progress.md)。

## 合成回归

在 2.1 根目录运行。需要已安装的网页依赖、Node.js、Python 3、Playwright Core 和 Chromium。脚本启动回环 Vite，拦截 API、模拟同步消息和读写回执，使用临时浏览器上下文。不会连接实际书库或模型。

```sh
review=/root/anx-reader-2.1-review
export TMPDIR="$review/work/tmp"
PLAYWRIGHT=/tmp/curl170/node_modules/playwright-core/index.js CHROME=/tmp/chromium node scripts/cloud_browser_epub_progress.mjs
PLAYWRIGHT="$review/work/pdf/node_modules/playwright-core/index.mjs" CHROME="$review/work/pdf/chromium" node scripts/cloud_browser_epub_progress.mjs
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{epub-phase4.test.ts,reader-handoff.test.tsx,web_client.test.ts,reading-outbox.test.tsx,progress-conflict.test.tsx,epub-reference.test.ts,reader-back-search.test.tsx})
```

[浏览器脚本](../scripts/cloud_browser_epub_progress.mjs)核对的结果见下表。判断可见性时比较原始 CFI 起点与当前页面 CFI 区间，另查实际发出的进度请求和浏览器待传队列。

| 操作 | 结果 |
| --- | --- |
| B 打开后立即断网，等过自动保存时限再返回书架 | 进度待传为零 |
| B 在线打开、改变窗口和字号、切换简繁转换、触发 pagehide、刷新 | 原始起点仍可见，B 无进度回写，阅读时长单独提交 |
| 收到模拟跨端更新、跳转、撤销、留在这里 | 确认跳转仅移动书页，撤销和留在这里按原 CFI 及百分比写入 |
| 断网后调整尺寸、翻页、立即再调整尺寸并返回书架 | 首次调整不产生进度，翻页产生一条待传，联网后补交的是翻页时的位置 |
| 返回书架后设备更新位置，未收到同步消息就重开 | 读到更新的位置 |
| 点击目录、移动进度条、打开带版本和 CFI 的继续阅读链接、滚轮滚动、聚焦模式下一句 | 均保存新位置，单独切换到滚动模式不写进度 |
| 延迟 EPUB 文件响应，先发出冲突选择事件，再完成加载 | 打开后所选起点可见，返回书架也没有额外回写 |

Chromium 138.0.7204.0 和 158.0.8127.0 均通过表内检查，TypeScript 类型检查通过，7 个单测文件共 45 项通过。证据保存在工作区外的 `../anx-reader-2.1-review/evidence/phase34/epub/progress/`。修复前的回写见 `before.log`，当前两版浏览器见 `138-current.log` 和 `158-current.log`，类型与单测见 `types.log`、`unit.log`。

本轮只覆盖合成可重排 EPUB、浏览器进度和相关队列。冲突用例直接发送选择完成事件，独立检验阅读框的接收时序。未覆盖整站离线冷启动、强制结束进程、固定版式 EPUB、物理触屏、真实朗读服务、Safari、正式编译或发布。

## 大段换行和图片封面的追加复核

在获准使用的独立副本中，一册只有一个正文文件的 EPUB 曾超过 75 秒仍没出现首屏。抽取布局特征另造样本，单章约 2 MiB，19,076 个换行标记。普通段落和等长纯文本都能打开，正文与大量 `br` 混排再分栏才会复现。固定相同 Chromium 与同一合成样本，仅去掉分段处理即超过 20 秒。

- [分页](../assets/foliate-js/src/paginator.js)只对同一块内至少 512 个换行的长流，每 128 个换行补一个不占高度的布局边界。[CFI](../assets/foliate-js/src/epubcfi.js)忽略该边界。原文、换行计数、章节与已有锚点保持不变。分栏时个别换行的矩形会落到第一栏，按可见的文字或图片校准范围。
- [单章回归](../scripts/cloud_browser_large_chapter.mjs)在 Chromium 138、158、Linux WebKit 分别约 1.59、2.32、5.78 秒出现首屏。检查分隔处、章中、最后一页的 CFI、朗读和移除边界的反例。实书开发态一次首开约 2.02 秒。另在 0%、50%、99% 重开，均回到原页，没有因测量或重开覆盖进度。
- 部分图片封面的端点在 `img` 或 SVG `image` 内，折叠到起点测得的矩形为空。原先会停在前方空白页。现在优先保留非折叠图片范围，缺矩形才回退容器。[封面回归](../scripts/cloud_browser_epub_cover.mjs)覆盖四种组合，三种浏览器分别用源码和跟踪的打包文件复测。真实副本原本异常的三册均可在封面重开，停留时不写进度，主动翻页后恢复新落点。
- 证据在工作区外 `evidence/phase34/large-chapter/`、`epub/cover-*-bundle2.log` 与受限的迁入演练目录。读者书籍、书名与页面截图不在仓库。耗时是一次服务器本机样本，手机和桌面安装版另验。
