# 2.1 第一阶段核对记录

> 本页记录 Gemini 第一阶段两轮审查前的结果。当前修正、回归数据与未验项见 [两轮审查复核](reading-2.1-phase1-recheck.md)。

## 问题界定

在 2.1 分支的 `ea19df34` 上开发，冻结的 2.0.17 仍为 `1dae4f7f`。本次回答两个问题。登录另一套云端会不会把书发错地方？网页接着聊或压缩后，原对话还能不能找回？以下结果来自合成数据，尚不建议把唯一一份真实书库迁到这版。

[接手计划](reading-2.1-takeover.md) · [书库切换设计稿](images/cloud-libraries.png) · [网页续聊与旧资料设计稿](images/cloud-history.png)

## 已实现与实测

| 读者操作 | 现在的行为 | 代码与证据 |
| --- | --- | --- |
| 不登录、首次连接、取消 | 升级沿用原本机路径。输入地址和密码先查书库，显示数量、体积和例书。预览不签发登录凭据，不登记设备。确认连接后，下次完整启动才进入目标库。 | [设置页](../lib/page/settings_page/sync.dart) · [登录与预览测试](../server/test/server_test.dart) |
| 本机 → 云库 A → 云库 B → A → 本机 | 云库按服务地址、库标识和恢复代次划分目录与偏好。切换时暂停旧库同步。模拟重启后，同名书、数据库、待传标记、草稿、临时文件和缓存分别读回原值。 | [书库分隔](../lib/service/sync/cloud/library_workspace.dart) · [切库测试](../test/service/cloud_sync_test.dart) |
| 离线改书后误接 B | A 的数据库里有待传原件、35% 进度和一条想法。换 B 的有效令牌和全新队列，发出请求前即拒绝。B 查不到书。回到 A 仍能上传原件。 | [客户端核对](../lib/service/sync/cloud/cloud_sync_engine.dart) · [双服务测试](../test/service/cloud_sync_test.dart) |
| 暂停、切回本机、注销、恢复备份 | 暂停可继续使用本地副本。切回本机保留云库资料。注销尝试撤权，离线未确认会提示手动移除。两次从相同 SQLite 热备份启动得到不同代次，保留书库 ID。旧登录返回 401，携带错误库标识或代次的已认证写入返回 409。 | [服务端核对](../server/lib/server.dart) · [恢复及撤权测试](../server/test/server_test.dart) |
| 新设备首登 | 两个内置主题、空偏好组和空会话不反推。第二台设备先取云端书架布局，手动改动后只写相应分组。朗读与搜索密钥、设备权限不走共享设置。 | [偏好合并](../lib/service/sync/v2/preference_sync.dart) · [空库与第二台设备测试](../test/service/cloud_sync_test.dart) |
| 网页设置服务 | 普通偏好接口限制分组并过滤嵌套凭据。云端服务配置单独加密，服务密钥文件在数据目录的 `secrets/services.key`，独立于 SQLite 热备份。更换地址不能沿用旧密钥，未选供应商不自动改用首项。 | [偏好过滤](../server/lib/services/preference_policy.dart) · [服务配置](../server/lib/services/cloud_services_config.dart) · [密钥保存](../server/lib/services/service_vault.dart) |
| 书内、AI 页和原生端续聊 | 网页记录当前库、当前书最后选择的会话。主动新建空对话或旧话题已删时不接到其他话题。网页先存问题再请求回复。压缩只改变送给模型的内容。网页写入、原生追加、网页查看时保留原消息和网页引文，旧版本写入和删除被拒绝。 | [网页组件测试](../web_client/src/__tests__/library-conversation.test.tsx) · [上下文测试](../web_client/src/__tests__/context.test.ts) · [跨端往返](../test/service/cloud_sync_test.dart) |
| 两端产生分支 | 依据父消息和内容重新对齐引文。相同追问出现在不同分支时，原引文仍跟原回复。分支重排后不使用旧摘要。网页遇到分支、工具消息或附件只读，原生端仍可继续。 | [转换实现](../server/lib/services/conversation_codec.dart) · [分支测试](../server/test/conversation_codec_test.dart) |
| 查找旧资料 | 取消旧读法、本书记忆和独立主题卡片的创建、改写、删除及自动注入。设置仅在存在旧记录时提供只读查看与原始 JSON 导出。已删除的记录不重现。去掉固定快捷问题和防剧透模式。技能不再拼入角色指令。 | [只读接口](../server/lib/routes/ai_routes.dart) · [历史资料](../web_client/src/pages/SettingsPage.tsx) · [接口测试](../server/test/server_test.dart) |

## 复现与结果

使用仓库指定 Flutter 3.50.2、Dart 3.14.2，服务端仅使用本机临时目录、回环端口和模拟上游。没有使用个人书籍或付费接口。

| 检查 | 结果 |
| --- | --- |
| 根目录执行 `flutter test --no-pub --concurrency=4 -r expanded` | 1,198 通过，23 跳过，0 失败。跳过项包含需要本地模型的测试。 |
| `flutter test --no-pub -r expanded test/service/cloud_sync_test.dart test/service/sync_handoff_test.dart` | 12 通过，已含在上面的总数。服务端会话分支修正后再次执行。250 本书的测试中，单条进度上传 1 次请求、请求与响应合计 843 字节，另一端拉取 1 次、933 字节。只统计测试中的增量接口。 |
| `server` 和 `packages/anx_sync_core` 各执行 `dart analyze`、`dart test -r expanded` | 分别 9 和 6 项测试通过，两处分析无问题。 |
| `web_client` 执行 `node_modules/.bin/tsc --noEmit`、`corepack pnpm test` | 类型检查通过，11 项测试通过。网页组件在 jsdom 中测试。 |
| `dart analyze lib test integration_test` | 无错误和警告，有信息提示。 |
| `flutter analyze --no-fatal-infos --no-pub` | 退出码 1，0 错误、1 警告、559 条信息。原项目 [analysis_options.yaml](../analysis_options.yaml#L28) 使用已弃用的 custom_lint 插件注册方式。保留现有规则，待核实替代检查后迁移。 |
| 工作流与脚本 | 修正失效的测试路径。现有工作流直接引用的 48 个 Dart 测试路径均存在。Android 交接脚本语法和合成记录合并通过。本地测试不包含 Actions、Windows 应用或 Android 设备之间的实际交接。 |

## 仍需验证和开发

| 目标 | 现在的差距与影响 | 下一步 |
| --- | --- | --- |
| 安装后可安全切库 | 已验证数据库、组件、回环服务器和模拟重启。系统杀进程、Windows 关闭到托盘、切库中断、断网注销和草稿落盘还缺安装包验证。改域名或恢复旧快照会得到新的本机云库副本，原副本不能自动并回。 | 用合成数据在真实进程中验证，补旧副本找回与用户明确选择的迁移。 |
| 本机资料经选择进入云端，云端可空机恢复 | 目前登录不会搬书。旧导入器尚未按 2.0.17 两种真实格式完成修订。SQLite 热备份只验证数据库身份和令牌失效，原件、附件、密钥文件仍须独立保存。 | 先做只读预览、按书复制、数量与哈希对账、断点重试和空机恢复。 |
| 服务设置和权限 | 验证了合成凭据与几类旧记录，尚未穷尽历史格式、旧备份和所有协议。服务端凭据加密不涵盖整库，服务端可读内容。原生端与网页尚未统一使用云端代理。 | 核对旧凭据去向、备份恢复、授权和各协议的实际调用。 |
| 网页完整续读和讨论 | 会话选择保存在当前浏览器和当前库。压缩后原消息可见，网页引用可往返保存。原生端的引文呈现、附件取回、断网关页、停止时的部分输出、技能按需调用和多端完整会话仍需补齐。 | 按手机 → 网页 → 新电脑 → 手机的顺序逐项核对。 |
| 复审与发版 | 第一阶段两轮意见已收到。修正后尚无新一轮独立复查、正式编译、模拟器或真机结果。 | 见 [复核与修正](reading-2.1-phase1-recheck.md)。构建前与发布前分别核对原计划、后续反馈及未达标项。 |
