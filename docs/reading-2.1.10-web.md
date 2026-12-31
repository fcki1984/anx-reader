# Web 与 Anx Cloud 2.1.10 开发核对

## 问题界定

本轮基于 [2.1.9](reading-2.1.9-web.md) 的使用反馈。重点是让工具出错时仍能得到有依据的回答，减少重复配置，补齐长会话、漫画、书架和云库维护流程。版本范围限于 Web 和 Anx Cloud。其他客户端沿用[开发路线](roadmap.md)的安排。

## 逐项核对

| 范围 | 使用效果 | 验证入口 |
| --- | --- | --- |
| 1　联网搜索 | 设置测试与实际问答共用地址规则。根地址补上 /search，完整路径和其他自定义路径原样保留。更换目标不转交已有密钥。失败后能区分路径、授权、限流等原因。 | [联网问答](../server/test/search_turn_test.dart) · [配置测试](../web_client/src/__tests__/search-probe.test.tsx) · [浏览器重查](../scripts/cloud_browser_search_retry.mjs) |
| 2　工具失败 | 独立步骤继续，保留已经查到的材料。工具结束后缺少回答时最多额外请求一次禁用工具的总结。没有实时依据时明确说明未核实。重开不会重发，手动重查只补做允许重试的失败搜索。 | [同轮恢复](../server/test/tool_continuation_test.dart) · [服务接口](../server/test/tool_continuation_api_test.dart) · [错误处理](../server/test/tool_recovery_test.dart) |
| 3　统一记忆开关 | 只在当前云库设置里开关。书内、书外、想法与批注及重试无需再次选择。按稳定顺序附带所有生效项，排除暂停、删除和待处理冲突。旧对话明确拒绝共享时，保留拒绝直到读者主动更改并保存一次云库开关。实际使用后才显示条数。 | [记忆与权限](../server/test/personal_memory_test.dart) · [想法](../web_client/src/__tests__/thought-stream.test.tsx) · [记忆回执](../scripts/cloud_browser_personal_memory.mjs) |
| 4　自动记忆 | 回复后在后台从本轮读者原话中提取，每轮最多采纳 3 项。跳过引用、临时指令、拒记语句和常见敏感信息。明确改口时更新相应偏好，保留来源，保护读者手改的内容。离开页面后继续处理，服务重启时未完成的提取不会续跑。 | [提取、修订与并发](../server/test/automatic_memory_test.dart) · [个人记忆](../web_client/src/__tests__/personal-memory.test.ts) |
| 5　轮内压缩 | 达到预算时归纳本轮已完成的工具步骤，尽可能保留最近两个完整步骤，无需额外调用模型。当前问题和必要内容本身超出窗口时仍会提示过长。 | [轮内工具历史](../server/test/tool_continuation_test.dart) · [压缩预算](../server/test/managed_compaction_test.dart) |
| 6　轮间与冷缓存压缩 | 启用后在回答保存后检查，续聊前计算含新问题的预算。默认占用到 90% 触发，目标 37.5%，尽量保留最近 6 轮。默认闲置满 30 分钟后续聊，达到 45% 可提前压缩。时间是估计值，闲置期间不请求模型。保留已有阈值、分支和历史原文，失败不覆盖有效摘要。 | [云库调度](../server/test/managed_compaction_test.dart) · [前端预算](../web_client/src/__tests__/compaction.test.ts) · [压缩与回看](../scripts/cloud_browser_compaction.mjs) |
| 7　温度 | 新配置及缺省值为 0.8，显式保存的 0 和 0.4 等原值保留。Responses 等不发送该参数的请求保持原协议行为。 | [模型请求](../server/test/native_services_test.dart) · [配置表单](../web_client/src/__tests__/cloud-ai-settings.test.tsx) |
| 8　会话与阅读位置 | 会话中可从关联书名回到对应版本继续阅读，保留问题草稿。区分同名书、未读、版本变更和已移除情况。 | [会话定位](../web_client/src/__tests__/book-sessions.test.tsx) · [回书及返回会话](../scripts/cloud_browser_conversation_reading.mjs) |
| 9　书籍详情 | 底栏从左到右为移至回收站、下载原件、另存新版、打开阅读、保存修改。窄屏按相同顺序换行，漫画按格式能力显示操作。 | [书架](../web_client/src/__tests__/shelf-folders.test.tsx) · [详情与窄屏](../scripts/cloud_browser_comic_shelf.mjs) |
| 10　漫画译文 | 译文透明背景、文字描边，优先排在对应气泡内的空白处。缺少可靠坐标或放不下时保留完整对照，不覆盖原图。 | [翻译数据](../server/test/comic_translation_test.dart) · [缩放与框选](../scripts/cloud_browser_comic_translation.mjs) |
| 11　漫画操作对象 | 旋转与翻译放到右上角。长条初选可见面积最大的图片，显示边框、页码和缩略图。滚动保持目标，点图可改选，点缩略图可定位。 | [长条与旋转](../scripts/cloud_browser_comic_shelf.mjs) · [漫画阅读](../web_client/src/__tests__/comic-completion.test.tsx) |
| 12　索引数量 | 展示关键词和语义的适用范围。单本差异直接显示书名，多本按格式查看。语义索引适用于 EPUB、PDF，关键词还可覆盖 MOBI。PDF 文字稀少页单列。保留手动和自选定时索引。 | [书目与差异说明](../web_client/src/__tests__/index-management.test.tsx) |
| 13　数据库备份 | 存储中可查看备份名称、类型、大小、时间和确认删除。定时备份默认关闭，初值每日 03:00，保存当时的 UTC 偏移，保留 7 份，可设 1 至 365 份。成功校验新定时备份后才轮换，手动及旧版备份保留。热备份只包含数据库，整库迁移另需原件、附件和服务密钥。 | [备份与轮换](../server/test/hot_backups_test.dart) · [存储界面](../web_client/src/__tests__/cloud-maintenance.test.tsx) |
| 14　高级与日志 | 扫描导入移入高级，兼容旧入口。运行日志可查看、关闭、重新开启和清空。默认启用，保留最近 300 条。只记录类别、状态、耗时和错误分类等，排除密钥、查询词及会话正文。 | [日志与授权](../server/test/service_log_test.dart) · [设置导航](../web_client/src/__tests__/settings-navigation.test.tsx) · [浏览器维护流程](../scripts/cloud_browser_maintenance.mjs) |

## 复测方式

使用隔离云库和合成书目，分别核对旧库升级、新浏览器重连和备份恢复。模型协议、工具异常和压力情形使用可控响应复现。真实联网验证单独检查来源与回答，区分工具回执和最终引用。发布时按同一提交核对镜像、网页资源和运行版本，不将真实密钥、书库或个人问答纳入镜像与测试样例。
