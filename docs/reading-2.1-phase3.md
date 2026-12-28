# 2.1 旧库恢复与跨端续读

## 问题界定

这次验证的关键是读者换设备后能继续读到同一处。用一个临时旧库把迁入、网页断网、补交、客户端接读和灾备恢复连起来。只处理合成数据，冻结版 2.0.17 保持原样。[接手计划](reading-2.1-takeover.md)第三阶段仍在进行。

![网页从第二章接读、离线写想法、补交后看到两条想法](images/cloud-handoff.png)

从左到右，网页打开客户端上次读到的第二章，在第三章断网写下一条想法并留下另一份草稿，恢复连接后提交第二条想法。点顶部提示可以[查看具体等待同步的内容](images/cloud-pending-list.png)。

## 如何迁入和恢复

| 合成旧库里的情况 | 处理与实测 |
| --- | --- |
| 旧数据库只有 TXT，没有阅读用的 EPUB | 预览检查能否解码，拒绝空白文件。确认后保留原始 TXT 及其书籍标识，生成阅读用 EPUB。再次备份、恢复后核对原件摘要、书籍归属和转换文件。源目录快照不变。 |
| Windows 路径和容易冲突的名字 | 使用 `旅途.TXT`、`旅途.txt` 和 `CON.txt`。三本内容不同，三个独立客户端各自按需下载，逐本核对版本。测试文件系统为 Linux，Windows 安装包另验。 |
| 缺三张封面和一张会话附图 | 缺附图时预览报告对应会话文件，尚未建立目标库。补回原图后预览列出三张缺封面，使用此次预览的指纹确认迁入。客户端核对会话所属书籍和图片内容。 |
| 有自定义字体和纸张背景 | 三个客户端都核对资源字节。Chromium 解码迁入的字体和图片，在网页排版面板实际选用该字体，验证书页载入成功。 |
| 灾备恢复 | 停服务，重新备份，在空目录恢复并用空客户端连接。书库标识保持，恢复代次改变。核对第三章位置、两条想法、时长记录、三个版本、会话图片、字体和背景。旧代次待提交数据不会自动进入恢复后的库。 |

只读迁入（旧版 `git show 82eec24f:server/lib/import/anx_dir_importer.dart`） · [转换前校验](../packages/anx_sync_core/lib/src/epub/text.dart) · 旧库测试（旧版 `git show 82eec24f:server/test/legacy_import_test.dart`）

## 断网时能做什么

1. 网页需要先在线打开书库和书籍。已打开的书页可以继续阅读。浏览器按书库和恢复代次保存修改。进度只保留同一本书最后一次待交位置。登录时校对服务器时间，迟到的旧进度不会盖掉另一端较新的位置。
2. 想法、回复、批注、书签的新增、编辑和删除先存到当前浏览器。网页顶部列出待同步项。回到前台、恢复网络、定时检查或点击重试都会尝试补交。未收到回执时沿用原操作编号，避免重复生成楼层或时长。
3. 同一条笔记已在另一端修改时，过期的编辑或删除会停在待核对列表。可以先复制文本，核对云端版本后再编辑。主动放弃只移除该条本机操作，需要确认。其余独立操作仍可继续提交。
4. 草稿按书籍、选文、回复对象、笔记版本或对话区分。在同一浏览器重新进入对应位置可继续写。提交后只清理已经发送的版本。恢复网络不会因为存在草稿自动向模型发问。
5. EPUB、PDF、漫画共用网页计时逻辑。单段前台阅读达到 5 秒后按本地日期拆分，30 秒一批，隐藏或离开时提交尾段。无操作超过 3 分钟暂停。强制杀掉浏览器时，尚未写入的尾段可能丢失。

浏览器站点数据被清除后，未提交的记录和草稿会丢失。若存储空间不足，会显示警告，保存失败的想法保留在输入框。完整断网时重新加载整个网页、打开未缓存的书页仍需要网络。笔记冲突核对依赖云端可用。

[本地待同步记录](../web_client/src/api/readingOutbox.ts) · [网页提示](../web_client/src/components/ReadingSyncStatus.tsx) · [计时](../web_client/src/reader/useReadingClock.ts) · [笔记版本与回执](../server/lib/routes/notes_routes.dart) · [进度比较](../server/lib/routes/library_routes.dart)

## 验证流程与证据

- 手机测试库先同步第二章定位。Chromium 138 登录同一临时库，实际打开 Foliate 书页，核对正文与窄屏列宽。从目录进入第三章，以真实 DOM 选区计算 CFI，通过阅读器回调触发选文菜单。未模拟 Android 手指长按。
- 通过浏览器调试协议断网，提交第一条想法，再留一份未发送草稿。核对待交想法、位置、时长。恢复网络后让代理继续对写请求返回 HTTP 503，重载网页后检查正文位置和草稿。读请求在重载阶段可用。
- 恢复写入，故意丢掉服务器已成功写入的第一条想法回执。再次提交后云端仍只有一条，阅读秒数等于待交秒数。再发送第二条，原手机测试库和全新电脑测试库都得到同一第三章 CFI 和两条原文对应的想法。再做一次空库恢复。
- 另测浏览器两个标签页、书库切换、授权失效、恢复代次隔离、存储空间不足、时钟慢两小时、延迟回执和跨午夜。笔记列表在断网状态下直接点编辑、保存和删除，验证关页前已写入本机。

| 范围 | 本轮结果 |
| --- | --- |
| [Flutter 云库专项](../test/service/cloud_sync_test.dart) | 21 项通过，含 [Chromium 跨端串联](../scripts/cloud_browser_handoff.mjs)。手机和电脑运行 Linux 下的 Flutter 同步代码，各有独立 SQLite、资源目录和登录凭据。 |
| [服务端](../server/test/server_test.dart)及共享库 | 分别 30 项、6 项通过，两个目录 Dart 静态分析均通过。 |
| [网页](../web_client/src/__tests__/reading-outbox.test.tsx) | 21 项通过，TypeScript 类型检查通过。[独立双标签页验证](../scripts/cloud_browser_isolation.mjs)通过。 |
| Flutter 源码 | `dart analyze lib test integration_test` 无错误和警告，569 条信息，与上轮数量相同。未重复运行有历史插件告警的全项目检查。 |

串联测试中，曾遇到 Chromium 已完成操作、Node 代理仍等待上游事件连接的情况。中止这次检查后，脚本改为在页面关闭时主动断开上游请求，并在退出时清理剩余请求。保留了中止日志和重跑结果。

在已安装依赖的 Linux 环境从项目根目录执行以下专项检查。设置 `CHROME` 后才运行带浏览器的串联用例。证据目录须预先存在。

```bash
export CHROME=/path/to/chromium
export EVIDENCE=/path/to/screenshots
flutter test --no-pub -r expanded test/service/cloud_sync_test.dart
dart analyze lib test integration_test
(cd server && dart analyze && dart test -r expanded)
(cd packages/anx_sync_core && dart analyze && dart test -r expanded)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run)
node scripts/cloud_browser_isolation.mjs
```

## 接着核查

后续结果见[第三阶段复核与跨端讨论](reading-2.1-phase3-recheck.md)。以下为首轮结束时的未验项。

下一步先从网页对书中一段追问，回手机核对历史、引文与原进度，再测多层目录、两级回复、撤销、身份和冲突。翻译桥接、模型协议、规则、技能、记忆仍需按冻结版复查。未调用付费模型。大文件清理、频繁同步开销、正式容器部署、Android 和 Windows 安装升级、真实终端、其他浏览器及生产旧库尚未在本轮验证。未进入构建或发布。
