# Web 阅读复核 · W9–W11

## 问题界定

独立复核发现，浏览器返回会越过阅读抽屉直接离书，PDF 搜索可能把读取异常的页计为已查，网页译名表有冲突时也没有处理入口。以下结果来自 2.1 工作区的合成临时库。复核脚本、日志及截图在 `/root/anx-reader-2.1-review/evidence/phase34/reader-nav/`。未接触现役库、调用模型、构建或发布。

### W9 逐层返回

- EPUB、PDF、漫画共用 `useReaderBack`。打开可关闭的阅读层时，浏览器历史保留一个同地址条目。提交返回时只关闭最上层，若下层仍打开，继续保留返回入口。点击关闭、选中条目或按 Esc 关闭后移除多余条目。原生 HTML 对话框沿用各自的取消处理。提示条不拦返回，进书默认可见的工具栏也不额外占一次返回。用户收起后重新唤出的工具栏可用返回收起。
- Linux Chromium 138、158 和 WebKit 27.2 在 390 × 844 下验证 EPUB 目录、脚注，漫画设置、缩略图与手动唤起的工具栏，PDF 识别与搜索面板。在 1250 × 840 下验证 EPUB 目录上再开并排选择框或译名表，Esc 和返回只关闭顶层，随后还能单独关闭目录。参考目录、参考书脚注、参考窗和朗读面板也逐个返回。手动点关闭再返回可回到书架。单测保留书籍地址、查询参数与路由状态。
- 浏览器脚本使用 Playwright 返回和键盘事件。没有验证物理手机侧滑中途撤回、系统软键盘或 iOS Safari，未穷举所有面板组合。

### W10 PDF 搜索覆盖范围

- 搜索记录已尝试和失败的物理页。读取失败时显示已查数、失败页范围及“重试失败页”。命中上限或中断后区分尚未查的尾页，只有全部读完且无命中才显示未找到。补查沿用已成功页的命中，按页合并，仍只显示前 200 处。PDF.js 会缓存失败的 getPage 请求，补查仍失败时临时重开同一原件，结束后销毁临时读取任务。
- 浏览器测试用三页中文 PDF，在当前 PDF.js 文档上模拟第 2 页持续拒绝读取。搜索只存在该页的“中文检索”，确认显示已查 2/3 页与失败页 2，没有误报未找到。重试时原文档只收到页 2 的调用，临时打开原件后找到该页。单测另验多页失败、部分恢复、取消与 200 条截断。尚未验证真实网络中断导致的长时间无响应、加密原件重开或所有损坏文件。

### W11 译名冲突

- 按当前书和翻译目标语言列出所有冲突版本，包括整表删除。选择保留一份或接受删除前再次确认，未提供逐词自动拼接。服务器只接受当前冲突内已有的版本标识，并在同一写事务里核对整份修订号，用共享的 `ThoughtVersions.write` 记录已核对的版本。普通覆盖和删除仍拒绝未处理的冲突。核对期间若版本变化，返回 409 并重新取表。
- 浏览器用同步接口写入两份不同译名和一份删除，选择较早的一份，再从接口确认只保留所选内容且冲突解除。Dart 临时库另验无效选择、第三份版本到达时拒绝过期选择、处理后旧版本重传、选择删除，以及同书异语和异书同语均不受影响。未用安装版客户端互通。

### 复跑与证据

在 2.1 项目根目录运行以下命令。浏览器脚本复用 `scripts/cloud_browser_epub.mjs` 的回环服务和合成 EPUB 准备、清理流程，用证据目录下的 `checks.mjs` 代入专项检查。首次脚本返回书架后未等到当前库就绪就继续导入，服务端返回 409。已在导入前读取当前库身份。并排选择按钮含书名，已改为按按钮名称前缀匹配。

```bash
export PATH=/tmp/flutter/bin:$PATH TMPDIR=/root/anx-reader-2.1-review/work/tmp
ev=/root/anx-reader-2.1-review/evidence/phase34/reader-nav
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{reader-back-search.test.tsx,pdf-reader.test.ts,reader-handoff.test.tsx,epub-phase4.test.ts,media.test.tsx})
(cd server && dart analyze lib/routes/ai_routes.dart test/glossary_conflict_test.dart && dart test test/glossary_conflict_test.dart -r expanded)
CHROME=/tmp/chromium bash "$ev/run.sh"
bash "$ev/run.sh"
ENGINE=webkit bash "$ev/run.sh"
```

`types.log` 和 `web.log` 记录类型检查与 5 组 33 项测试通过。`server.log` 记录服务端专项分析及 1 项临时库测试通过。两版 Chromium 和 Linux WebKit 分别见 `138/`、`158/`、`webkit/` 下的 `browser.log` 及 `conflict.png`、`failed.png`、`recovered.png`。
