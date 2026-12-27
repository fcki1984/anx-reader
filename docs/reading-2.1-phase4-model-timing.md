# 第四阶段 · 慢模型、流式回答与撤权

## 问题界定

对照[接手计划](reading-2.1-takeover.md)第四阶段 E2、[早期 M4](reading-2.1-plan.md)的模拟模型与 SSE 验收、两轮审查中的慢响应和设备撤权问题。网页对话、原生 SDK 请求和同步通知使用不同 HTTP 入口。网页离开对话后，已获授权的模型回答仍可继续写入当前会话。主动停止应保留已显示内容。退出、撤销设备或更换原令牌后，该请求不得继续取得新文字或向云库写入晚到的回答。

## 等待与中断规则

- [原生伴读](../lib/service/ai/langchain_runner.dart)和[原生模型代理](../server/lib/routes/native_services.dart)已有 3 分钟静默等待。原先网页的[聊天入口](../server/lib/routes/ai_routes.dart)只等 60 秒，现在也给响应头和相邻上游数据各 3 分钟。仍在传输的长回答可继续。正文超时按上游数据到达判断，上游持续发送 SSE 注释也会重置静默计时。没有改动标题、辅助提问、翻译等场景的时限或用户设置的压缩超时。
- [模型传输](../server/lib/services/model_transport.dart)等待响应头超时时主动取消该请求，保留其他会话共用的 HTTP 客户端。网页与模型之间经 Dart 服务的独立 SSE 传输每 25 秒发送注释保活。原生代理关闭 Shelf 输出缓冲，原样转发 SDK 字节。普通[同步 SSE](../server/lib/routes/events_routes.dart)沿用自己的 25 秒保活、凭据复核和断线续接游标。
- 在已提交的网页会话中，点「停止」保留已显示的文字并标记「已停止」。上游突然结束或途中超时则标记「生成中断」。首段到达前停止只有已提交的问题，未生成空白回复。权限失效时中止后续生成和写入，保留撤权前已提交的记录。只换页面仍能稍后回来查看完整回答。
- [认证服务](../server/lib/auth/auth_service.dart)在撤权、密码变更或原设备换令牌成功后通知进行中的请求。网页聊天在转发、派发下一轮工具和保存回答前重新核对凭据，写库事务内再复核。静默时每个活动模型请求每秒按令牌或会话索引复核一次，涵盖过期和独立 CLI 改密，不写入最后在线时间。登录仍串行检查限流，耗时的密码验证由独立 isolate 执行，完成后复核密码版本，不向工作 isolate 传数据库。
- [Nginx 示例](../deploy/cloud/nginx.conf.example)中普通 API 的读写等待为 600 秒，同步通知读取等待为 3600 秒，均按相邻操作间隔计。下游收到保活不意味着上游模型有新内容。网页的 3 分钟静默超时可先于反代生效。没有修改代理配置。

## 本机实测

[浏览器脚本](../scripts/cloud_browser_model_timing.mjs)启动临时数据目录、Dart CLI、Vite、Chromium 158、模拟服务和独立 Nginx 1.30.1。全部仅监听 127.0.0.1 的临时端口。Nginx 使用专用 prefix、日志和临时目录。套用示例，替换上游端口，把普通代理路径缩到 /api/ 以便 Vite 另行提供网页。只使用合成设备、书库和会话，没有第三方服务或真实模型调用。

| 操作 | 实测 |
| --- | --- |
| OpenAI Chat Completions、OpenAI Responses、Anthropic Messages、Gemini streamGenerateContent | 四种格式经真实 HTTP 请求。首个汉字跨包，首段分别约 40、38、39、37 毫秒送达，约 750 毫秒后才发第二段并结束。流式回复与本地预期完全一致 |
| 迟至 65 秒才返回响应头，或已经发响应头但正文等 65 秒 | 修复前约第 60 秒两个请求都中断，尚未回响应头的上游一直运行到约 65.6 秒。复测两种情况均约第 65 秒收到首段并正常结束 |
| 设备 SDK 代理 | 原先首段等了约 3.65 秒，直到上游结束。修复后约 39 毫秒收到首段，撤权后约 5 毫秒上游关闭 |
| 另一台设备同时登录，设备发起的聊天被撤权 | 原先撤权后约 3.56 秒仍收到并保存新回答。仅定时复核时另一次并发登录使中止延迟至 2.28 秒。加入撤权通知和后台密码验证后，撤权约 2 毫秒停止，旧凭据重发返回 401，未派发新请求。登录期间延迟 120 毫秒发健康检查，约第 134 毫秒收到回复 |
| 浏览器点停止、上游提前 EOF、切到书架后返回 | 停止后刷新保留首段与标记，上游提前 EOF 保留首段并标记中断，切页后返回能看到完整答复。另一设备不能代停，未收到响应头前也能主动停止 |
| 模型持续静默 180 秒 | 等待响应头和等待第一段正文分别在约 180 秒超时，均确认模拟上游连接已关闭。先输出一段再停顿的浏览器会话在约 180.04 秒中止，已显示文字和中断标记仍在 |
| 215 秒的回答与同步通知同时传输 | 23 个正文片段含首尾，回答完整，未被 180 秒的静默阈值截断。同一同步连接收到 8 次心跳，撤权设备收不到新变更。另一次连接按 Last-Event-ID 补发遗漏变更 |
| 浏览器会话被另一设备撤权 | 原请求的模拟上游关闭。云库只保留已提交的问题，未出现晚到的回答，旧浏览器请求返回 401 |

## 复验

```sh
# 在 2.1 仓库根目录执行。使用本地安装的 Dart、Nginx 和网页依赖。
PLAYWRIGHT=/path/to/playwright-core/index.mjs CHROME=/path/to/chromium \
  EVIDENCE=/path/to/disposable-evidence SLOW=1 LONG_MS=215000 \
  node scripts/cloud_browser_model_timing.mjs
cd server
dart test test/model_timing_test.dart test/model_transport_test.dart test/native_services_test.dart test/cloud_access_test.dart test/library_backup_test.dart test/chat_compaction_test.dart test/server_test.dart -r expanded -j 1
```

[定时和授权回归](../server/test/model_timing_test.dart)覆盖超时报文、头部等待与转发途中撤权、同设备更换令牌、登录不阻塞事件循环和 SQLite 查询计划。令牌、会话和设备关联均为按索引 SEARCH。认证原有 8 项在改动前通过，改后相关测试合计 45 项通过，跳过 1 项未配置的可选 ONNX 模型测试。脚本的 QUICK=1 只用于快速复核，不替代真实超时检查。

本机证据位于 `/root/anx-reader-2.1-review/evidence/phase34/slow-model/`。修复前见 `before.log` 和 `ui-before.log`。首次长测发现输入脚本在新会话切换期间立即填值，发送键未启用。改为等待新会话界面、逐字输入并检查输入框内容后复跑。第二轮 `full2.log` 最后的退出断言在 Node 上游关闭回调前 21 毫秒执行，导致整轮退出状态为失败。改为分别等待下游结束与上游关闭，再复验退出和重连，快速回归全部通过，记录见 `recheck.log`。随后按原有 65、180、215 秒时序完整重跑，29 项检查在同一轮通过，见 `full-final.log` 和 `idle-timeout.png`。相关测试与索引计划见 `regression.log`。临时库、浏览器、代理和服务均随脚本结束清理。本轮未做公网 HTTPS、真实供应商、手机或桌面安装版验证，也没有人为等到代理 600 秒或 3600 秒静默断开。
