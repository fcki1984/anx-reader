# 第四阶段 · 一次性迁入中的未完成对话

## 问题界定

2.0.17 的原生对话在提问后先保存空的 AI 消息，收到文字后会保存中间内容。正常结束、停止或失败时另存终态。如果导出的恰好是中间记录，末条 AI 消息可能有文字，也可能仍为空，且 `completed=false`、没有中断标记。原生端可以继续普通单线对话，网页为了保护正在其他设备上生成的内容，会将同样的数据判为只读。

迁入的是不带运行任务的静态副本。它只能证明**新库没有这次生成任务**，无法证明旧设备当时如何结束，也无法还原没保存的回答。因此新库保留原始消息和未完成状态，显示「生成中断」。有保存的文字时再显示「已保留部分回复」。打开或切换会话不调用模型，用户可以主动追问或重新生成。

## 处理边界

- 导入器（旧版 `git show 82eec24f:server/lib/import/legacy_conversations.dart`）只识别同步格式 2、设备标识与目录相符的原生 `conversations` 列表，要求有原生时间、服务和模型字段，普通非空文本提问与无工具调用的 AI 消息成对交替。已有分支、中断标记、网页元数据、附件、引证、旧文本格式及同一会话副本不一致时沿用原规则。不推断旧设备本地列表或其他格式。
- 先按原规则校验、合并各设备副本，处理删除与按版本清理。一次性写入新库（旧版 `git show 82eec24f:server/lib/import/anx_dir_importer.dart`）时才补上会话和最后一条消息对应的 `interrupted` 标记。旧库文件、预览指纹、原文、空占位、编号、父子关系、时间、用量、消息版本和清理版本保持不变。已经迁入的库不会在重跑时被改写。
- [在线同步和网页读写](../server/lib/services/conversation_codec.dart)原有检查不变。单独的会话标记不足以解除网页只读。一次性导入生成的网页标记只在服务端保存，原生端收到标准中断字段。按原生序列化顺序在 `completed` 后写入该字段，避免同一记录原样回传时仅因 JSON 字段顺序改变就刷新会话 HLC 和服务端版本。

## 合成回归

[共用样本](../server/test/fixtures/import_chat.json)含两条和十二条消息的两段对话，分别以有字回复和空占位结尾。测试从样本中去掉中断标记后复制为两个设备快照，使用临时 SQLite、回环服务及本地假模型。

| 核对项 | 结果 |
| --- | --- |
| [服务端](../server/test/import_chat_test.dart) | 无标记或仅有一处标记仍只读。已删除、已清理、分支、损坏、异源或不同内容的副本不会被当成普通可恢复记录。预览不写库，重复迁入不改变 HLC、版本及载荷，用户继续后重跑也不会覆盖新消息。 |
| [网页](../scripts/cloud_browser_import_chat.mjs) | Chromium 138、390 × 800。在线检查点输入和重试禁用，服务端拒绝重试。打开和切换会话零次调用。书内对空答点「重新生成」保留原第 12 条空答，新增第 13 条同父回复。全局对有字末答追问保留原文。两个主动操作共两次回环模型请求，旧版本重试被拒绝。 |
| [原生](../test/service/chat_branch_test.dart) | 两种会话经原生读取、落盘和恢复后仍为未完成且可继续，重新序列化与服务端共用样本逐字节一致。打开无模型请求，主动追问只发送一次，原消息版本仍匹配。 |

从仓库根目录复验。浏览器测试另需本机的 Playwright Core 和 Chromium，可设置 `EVIDENCE` 为已有的截图目录。

```sh
(cd server && dart test -r expanded test/import_chat_test.dart test/legacy_import_test.dart test/conversation_codec_test.dart test/turn_assistance_test.dart test/chat_maintenance_test.dart)
(cd server && IMPORT_CHAT_BROWSER=1 PLAYWRIGHT=/path/to/playwright-core/index.mjs CHROME=/path/to/chromium dart test -r expanded test/import_chat_test.dart)
flutter test --no-pub -r expanded test/service/chat_branch_test.dart test/service/ai_chat_history_routing_test.dart
```

本轮服务端 43 项、原生 7 项通过。浏览器开启后另跑同一专项 3 项通过。原生验证使用 Flutter 测试环境，未操作真实书库、生产服务、真机或外部模型。
