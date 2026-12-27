# 第四阶段 · Web 会话压缩与按需回忆

## 问题界定

冻结版 2.0.17 的[原生压缩](../lib/service/ai/conversation_compaction.dart)在完整回答保存后尝试后台处理，按当前设备限制在跑的会话数。回忆由读者单独开启。网页原先等到下一问才请求压缩，一旦失败就要再次发送，且缺少后台并发和回忆设置。改后全局、书内入口共用[调度](../web_client/src/api/compaction.ts)与[压缩设置](../web_client/src/components/CompressionSettings.tsx)。

## 操作和边界

| 操作 | 实际效果 |
| --- | --- |
| 设置 → AI → 会话压缩 | 自动压缩和关键词回忆分别默认关闭。保留模型、推理强度、触发和释放比例、保留最近轮数、批量与缩小批次重试、材料与摘要上限、单次超时、摘要要求。后台同时处理 1–10 个会话，默认 1。保存后只影响当前浏览器当前库。 |
| 选择压缩模型 | 默认跟随当前会话。明确选择的模型保存提供方、模型、目的地址和实际协议。地址或协议与保存的目标不符时拒绝调用。旧版仅保存模型对的设置沿用原选择，下次保存设置时记录目标。服务配置在主回答和压缩之间变化时放弃本次处理。 |
| 自动压缩 | 主回答保存完成后才调度。优先看供应商输入用量，未提供时估算当前分支。未达阈值不调模型。后台达到并发上限或同会话已有任务时跳过，后续完整回答再尝试。手动压缩仍可单独使用。 |
| 继续聊天 | 无需等摘要。计算失败或尚未完成时沿用此前摘要和保留的对话。完整历史仍可查看。新问题提交后旧任务失效。同一库和代次、会话、版本、分支末条全部匹配时才使用已完成的摘要。摘要和下一问按同一旧版本写入，发生竞争时保留新版本。 |
| 开启按关键词回忆 | 仅在本次对话模型请求中补回当前分支已压缩的早期原文。英文数字按词、中文按相邻字匹配，最多取 64 个词项，按命中数排序，同分优先近轮。最多三轮，超过材料上限或窗口余量时整轮跳过。不会为回忆额外调用模型。 |
| 查看回忆 | 回答后展开「本轮回忆了…」核对旧问题和回答。浏览器按本轮回执中的编号从当前分支取原文。隐藏工具、附件字节、其他分支和中断的问答不会作为回忆片段。模型窗口裁掉最早材料时不再把这些片段列为保留下来的回忆。 |
| 取消或退出 | 保存压缩设置、切换或恢复书库、退出登录、页面关闭及其他标签页发出的账号切换通知均会取消当前窗口的工作并清掉临时结果。服务端在每批前后及等待期间核对会话版本、设备撤权和配置变化。已发出的模型请求仍可能计费。 |

后台结果留在当前页面内存，下一问之前不会改云端会话版本。刷新页面、退出或在另一台设备立刻接续时，尚未随问题提交的摘要不可用。此前已存的摘要与完整原文仍在，下次完成回答可再调度。手动压缩在用户确认的当前分支上即时保存。后台计算失败不会挡住本次回答，下一问仍受对话模型自身的硬窗口上限约束。

## 验证

外侧证据目录为 `../anx-reader-2.1-review/evidence/phase34/compaction/`。旧行为的合成对照见 `../memory/compaction.log`，当时压缩失败要从保留的草稿重新发送。

- [服务端用例](../server/test/chat_compaction_test.dart)与既有回归共 56 项，另跑一项既有回环综合用例。覆盖已压缩路径、兄弟分支、停止和重复请求、设备并发、用量触发、错误模型、超支跳过、旧版本与撤权。等待模拟上游回复时直接注销，不发送客户端取消，仍能中止任务。见 `server.log`，含改动范围 Dart 分析。
- [网页用例](../web_client/src/__tests__/compaction.test.ts)及邻近回归共 32 项。覆盖关闭、重复回执、同会话重入、并发上限、未就绪不等待、晚到结果丢弃、库代次、页面退出、其他标签页切换、关闭设置和原版本写入。见 `web.log`，含全网页类型核对。
- [浏览器脚本](../scripts/cloud_browser_compaction.mjs)使用临时 Anx 服务、合成书和模拟模型，在 390 × 800 的 Chromium 138、158 和 Linux WebKit 27.2 分别打开压缩设置、全局对话及书内面板。先暂停第一个后台请求，在回答可见时输入下一问，再返回预设的 HTTP 502。草稿不变，后续回答正常触发压缩，第三次提问才带入已完成摘要。核对旧对话可展开、上游收到匹配原文、每个会话六条新消息和十条旧消息共十六条，未保存回忆提示。见 `{138,158,webkit}/browser.log` 和每目录的 `global.png`、`book.png`。首次书内检查使用了不存在的书，收到 404，见 `browser-missing-book.log`。补齐同临时库内的合成书后复跑通过。

从仓库根目录复跑浏览器检查时，指定本机 `PLAYWRIGHT` 为 playwright-core 的 `index.mjs` 路径，并设置 `CHROME` 或 `WEBKIT` 为浏览器可执行文件路径。可用 `EVIDENCE` 指向预先创建的截图目录。令牌由测试按次生成。

```sh
(cd server && dart test test/{chat_compaction,personal_memory,reading_proposals,turn_assistance,reading_agents,chat_references,conversation_codec}_test.dart -r expanded -j 1)
(cd server && dart test test/server_test.dart -r expanded -n 'model requests separate translation')
(cd web_client && node_modules/.bin/vitest run src/__tests__/{compaction,personal-memory}.test.ts src/__tests__/{reading-proposals,library-conversation,interactive-reply}.test.tsx && node_modules/.bin/tsc --noEmit)
(cd server && ANX_COMPACTION_CHECK="$(realpath ../scripts/cloud_browser_compaction.mjs)" dart test test/chat_compaction_test.dart -r expanded -n 'browser compaction')
```

未验证真实模型摘要质量、费用、物理设备断电和超长分支在原生安装版之间的接续。页面异常退出且停止通知未抵达时，已发出的调用可能执行完毕。后台接口只返回摘要，没有权限直接用后台结果覆盖会话。
