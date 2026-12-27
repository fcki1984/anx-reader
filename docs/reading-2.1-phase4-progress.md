# 第四阶段 · 网页离线进度和多标签接读

## 问题界定

同一本书在断网的浏览器中读到第 1 页，另一端已读到第 3 页。旧服务端会以 HTTP 200 返回仍在生效的第 3 页。旧网页只看请求是否成功，随即删掉唯一的本地候选。另一个可复现的问题是同一浏览器的两个标签页共用登录设备号，进度通知被当作自己发出的更新丢弃。PDF 和漫画在远端跳转提示出现后也可能在定时保存或离页时回写旧页。

## 改动和复核

| 核对项 | 读者可见结果 | 合成验证 |
| --- | --- | --- |
| W1 离线补交 | 在「有修改需核对」中可选本地或云端位置。核对前按原库和恢复代次保留两处，暂停本书位置写入，时长独立补交。 | 阻断 PDF 进度写入，再把云端改到第 3 页。恢复后连续重载两次，仍可使用第 1 页。冲突期间提交 8 秒并立即重试，总时长仅增加 8 秒。另一轮选择云端，核对无多余进度写入。 |
| W1 选择时的并发 | 本地选择携带当前看见的云端进度版本。如果另一端已经更新，保留这次新位置和原本地候选，提示重新选择。选择云端会重新读取最新位置。 | 服务端核对旧版本配合较新时间也不能覆盖，重复同一选择不新增版本。网页队列核对丢回执重试、过期选择和快速翻页时前一条回执迟到。 |
| W2、W3 同登录两标签 | 当前标签页不显示自己发出的跳转提示。另一个标签页可以跳转、撤销或留在原处。提示期间翻页及离开仍保护云端进度。 | 同一个 Chromium 浏览器上下文中，让 A 翻到 PDF 第 2 页。B 看到提示后翻至第 3 页，触发 pagehide 并等过自动保存时限，云端仍在第 2 页。跳转、撤销和留在这里后分别检查位置。漫画另测跳转至第 4 页页内 22% 后撤销回第 3 页。 |
| W6 PDF 回退保护 | 普通打开、无法解析或超页时的显示页不会自动替换续读位置。有效的主动接读链接仍按锚点打开。 | 在三页 PDF 上写入不可解析的值和第 200 页，等待自动保存并触发离页后原值不变。主动翻到第 2 页后，传入越界的第 100 页链接仍保留第 2 页。统计页预览入口由笔记专项核对。 |

[浏览器脚本](../scripts/cloud_browser_progress.mjs)使用随机端口、临时云库、合成 PDF 和 CBZ。需要本机 Dart、Python 3、pdftoppm、Chromium 和 Playwright Core。在仓库根目录运行以下命令，CHROME 与 PLAYWRIGHT_CORE 指向本机浏览器和模块入口，EVIDENCE 可选，指定已有截图目录。

```sh
node scripts/cloud_browser_progress.mjs
(cd web_client && node_modules/.bin/vitest run src/__tests__/progress-conflict.test.tsx src/__tests__/reading-outbox.test.tsx src/__tests__/reader-handoff.test.tsx && node_modules/.bin/tsc --noEmit)
(cd server && dart test test/server_test.dart --name 'lost acknowledgements' -r expanded && dart analyze lib/routes/library_routes.dart test/server_test.dart)
```

[进度队列与同登录通知测试](../web_client/src/__tests__/progress-conflict.test.tsx) · [服务端事务测试](../server/test/server_test.dart) · [接手计划](reading-2.1-takeover.md)

当前证据在工作区外的 `../anx-reader-2.1-review/evidence/phase34/web/progress/`。浏览器中模拟阻断写入，恢复读请求后才重开。未覆盖整站离线冷启动、杀死进程时尚未进入队列的翻页、生产服务、原生安装包或 Safari。清除站点数据仍会丢失未同步内容。旧网页发出的无版本进度沿用原时间比较逻辑。

## 复测结果

Chromium 138 和 158 在 390 × 844 下均通过表内检查。第二次重开时刻意暂停 PDF 文件响应，先点「使用本地位置」，再放行原件，最终画布显示第 1 页。两次运行均等待临时服务收到 SIGTERM、正常退出并清理目录。见 `browser.log`、`158/browser.log` 及各自的 `conflict.png`。网页三个文件 24 项通过，TypeScript 类型检查、服务端延迟进度测试及对应 Dart 文件分析通过。见 `web-current.log`、`types-current.log`、`server.log`、`server-analyze.log`。

首次脚本使用单页快捷入口，Playwright 拒绝在相同上下文打开第二页，现显式创建共享上下文。另一次临时服务启动超过原脚本的 13 秒等待时间，已延长启动等待并保留退出检查。初次功能验证后还发现服务端停机时超时回调的实际类型错误，修复后两个浏览器均核对退出码为 0。原始记录为 `initial-setup.log`、`start-timeout.log` 和 `before-shutdown-fix.log`。
