# 原生 EPUB 续读位置复核

## 问题界定

两台设备屏幕大小不同，同一段原文在两边的页首和百分比会不同。原生阅读器原来收到 `onRelocated` 就保存，暂停、窗口关闭和路由退出时也会用当时屏幕上的位置落库。即使没有翻页，另一台设备留下的精确位置也可能被覆盖。

修复前用真实 Flutter 阅读路由、临时 SQLite 和模拟 WebView 回调复现。库里存的是 `remote`、42%，打开就变为 `cfi-0.39`、39%，重排和保存后又变为 `cfi-0.37`、37%。另用 Chromium 加载原生 Foliate 的合成长段落，在 1080 × 758 翻两页后，起点是第 6106 个字符，进度 13.6364%。在 395 × 720 恢复时，屏幕能显示第 5721 到 6671 个字符，页首进度 10%。原起点已在这一屏中。

## 处理方式

[原生 WebView 监听](../lib/utils/js/epub_progress.dart)在首次定位完成后安装。渲染器仍会报告所有可见范围，供页码、标题、书签和参照窗使用。翻页、实际滚动、目录及历史跳转、进度条、聚焦移动和朗读跟随另报阅读位置。检索核对和滑块跳转过程中的中间位置不写库。

[原生阅读器](../lib/page/book_player/epub_player.dart)收到确认位置后立即写入 SQLite。暂停、系统返回和窗口关闭等待已有写入，不把重排后的页首当成新的阅读结果。普通重开只更新本机书架的最近阅读时间。第一次打开未读书仍记录第一屏，一屏读完也能保存完成状态。若加载期间同步已写入其他设备的进度，首次定位不能覆盖它。引用预览和对照窗不落主阅读进度。主动从引文继续时，先核验原文。提升对照窗或撤销同步跳转时，保留原来的 CFI 和百分比。

[原生增量同步](../lib/service/sync/cloud/cloud_progress.dart)将只改本机最近阅读时间的 SQLite 更新计入本连接的操作数，原来的进度书号保持不变。这样既能让书架按最近阅读排序，也能避免下次翻页因出现未知数据库写入而重新传送整库。

## 验证

工作区证据目录为 `../anx-reader-2.1-review/evidence/phase34/epub/native-progress/`。全部使用合成书和临时状态。

| 证据 | 验证结果 |
| --- | --- |
| `before.log` | 修复前实际数据库断言失败，原来 42% 的记录被覆盖。 |
| `native.log` | 6 个测试文件，54 项通过。含模拟 WebView 驱动的真实路由、系统返回、后台与窗口关闭保存、首次打开一屏完成、加载时远端进度抢先到达、预览与核对、对照窗提升、手动接读、书架继续阅读、滑块、路由和同步提醒。系统返回测试发送最后位置后立即返回，没有先等写入完成。 |
| `native.log` 中 250 本一项 | 真实临时 Anx Cloud CLI 和书架监听。普通重开后主动轮询 1016 B，云端序号不变。再翻一页 1 请求，HTTP 1507 B + SSE 380 B，共 1887 B。远端进度 1 请求共 1707 B，丢回执重试及发送中继续翻页也通过。 |
| `138-current.log`、`158-current.log` | Chromium 138.0.7204.0 和 158.0.8127.0 加载原生入口与当前 `src/book.js`。跨屏重开、字体和窗口重排均无进度事件。翻页、章节、书签、前进后退、定位、核验成功与失败、滚动、聚焦和朗读跟随均通过。翻页后重排保留翻页位置，朗读预取不修改位置。 |
| `138-bundle2.log`、`138-bundle-current.log`、`158-bundle-current.log` | 兼容入口原有的旧包仅收到第一次滚轮事件，没报位置变化。更新后的 `dist/bundle.js` 在两个浏览器上重跑相同步骤均通过，滚轮使当前位置从 139 移到 507，预取不移动，朗读跟随保留目标。测试时包的 SHA-256 为 `bec53b66d8ef3ccad9944e08e2b9a52aeb22cb77530e348f30efd74359097015`。 |
| `analyze.log` | 本次涉及的 8 个 Dart 文件没有错误或警告。余下 12 条信息涉及既有 Material 导入和单行条件体样式。 |

从仓库根目录运行，指定已准备好的 Chromium 和 Playwright Core 入口。浏览器测试拦截全部请求，直接提供仓库资源和合成 EPUB。

```sh
flutter test --no-pub -j 1 -r expanded test/widgets/epub_reader_motion_test.dart test/widgets/epub_controls_test.dart test/widgets/reader_route_test.dart test/widgets/side_by_side_test.dart test/widgets/bookshelf_layout_test.dart test/service/cloud_incremental_test.dart
export CHROME=/path/to/chromium
export PLAYWRIGHT=/path/to/playwright-core/index.mjs
node scripts/native_epub_progress.mjs
node scripts/native_epub_progress.mjs --bundle
```

这次把原生路由和实际 Foliate 拆开验证。没有在 Android 或 Windows 安装包里跑两者的集成，也未验证物理触屏、真实系统锁屏及强杀、外部语音服务或固定版式 EPUB。暂停和恢复用 Flutter 生命周期回调模拟，朗读只执行本地文本迭代与高亮。浏览器脚本的 `--bundle` 通过用户代理切换到旧引擎兼容入口，仍运行在现代 Chromium 上。
