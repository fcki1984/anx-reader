# 2.1 对照验收 · AI 伴读与检索

> 本文是 2.1.0 的验收快照。2.1.1 的客户端跟随云库服务、网页补全、交互和旧库转换清理见[本轮核对](reading-2.1.1-verification.md)。

## 问题界定

读者应能从书中或全局发问，核对出处，换端接着同一条回复继续聊。查书、读私密内容、联网、交给别的模型、保存记忆和应用修改分别获得授权。能看见完整对话，才能判断换设备、压缩或切分支有没有丢内容。

以冻结库发布提交 `0fd9f98e` 为准。本地没有 2.0.17 的标签引用，发布记录指向该提交，与冻结库 HEAD `1dae4f7f` 的 `lib/` 无差异。按[接手计划](reading-2.1-takeover.md)排除本书读法、本书记忆、独立主题阅读、独立问书、固定快捷问题和防剧透模式。历史资料只读回看、导出。主动总结、临时解释、跨书对照、按需追问仍在范围内。没有把旧计划中的服务、主从设置、旧书问答入口或已停用的独立工具当作待恢复项。

表中“保留”说明冻结入口与现实现均可追到，测试列只列实际覆盖。**差异**表示两端操作或权限不同，**待验**表示没有对应的运行证据。下列日志路径相对工作区外 `../anx-reader-2.1-review/evidence/phase34/`。同一用例的前后轮不相加。原生证据主要是 Flutter 数据层与控件，浏览器为合成站点或临时库，模型按模拟接口核对。均不能证明两个正式安装包、真实服务商、Safari 真机和用户长书的效果。

## 会话与消息

| 冻结版操作 | 原生 2.1 | Web 2.1 | 已有证据与例外 |
| --- | --- | --- | --- |
| 全局新话题，在书内开面板，从本书历史继续 | [聊天面板](../lib/widgets/ai/ai_chat_stream.dart)和[会话抽屉](../lib/widgets/ai/conversation_drawer.dart)保留按指纹恢复、空话题与阅读工具栏入口 | [全局](../web_client/src/pages/AiPage.tsx)新建可选绑定书，已有会话不换书。[书内](../web_client/src/reader/InBookAiPanel.tsx)选择同书会话 | `native/regression.log`、`web/assist-browser7.log`。[对话显示](reading-2.1-phase4-chat-display.md)实测全局列表并排和收起、共用字号、书内自适应、弹窗和右侧或底部分栏，见 `chat-display/display-{138,158,webkit}.log`。 |
| 最近、置顶、按书、归档、搜索、按标签和未打标签找会话 | 抽屉保留筛选、取消置顶、恢复归档和章节搜索 | 全局四个列表可组合[标签筛选](../web_client/src/components/SessionManagement.tsx)，支持未打标签、按书及书名搜索 | [会话管理复核](reading-2.1-phase4-chat-management.md)及 `chat-maintenance/{138,158,webkit}/browser.log`。网页使用带数量的下拉筛选，原生使用分组列表。 |
| 查看详情、改名、重置标题、编辑标签、导出 Markdown、删除或清空普通会话 | 保留详情、标题来源、手动生成、删除确认，清空跳过置顶及归档 | [详情](../web_client/src/components/ConversationDetails.tsx)可恢复默认标题、确认生成首轮标题和标签，复制或导出当前路径，按已确认版本清理普通会话 | [会话管理复核](reading-2.1-phase4-chat-management.md)及 `chat-maintenance/{server,stop,web}.log`。三浏览器下载并核对 Markdown，附图保留文字标记，剪贴板写入为模拟。 |
| 一边读一边编辑，切换源码、回车发送、撤销、切换会话保留草稿和阅读位置 | 保留 Markdown 输入与聊天滚动状态 | [输入框](../web_client/src/components/MessageInput.tsx)切源码、中文组词、回车和 Shift 互换。[草稿](../web_client/src/api/useChatDraft.tsx)按库和会话分开，提示其他窗口的修改 | `composer/combined.log`、`composer/browser138.log`、`composer/browser158.log`、`composer/browserwebkit.log`。[逐会话滚动](reading-2.1-phase4-chat-display.md)实测切换、刷新、重排及收到新答复时保留上文。未实测软键盘候选栏或不同设备草稿接续。 |
| 选文提问、跨书多选材料、引用已有答复片段、预览、移除、固定和取消固定 | [ChatPins](../lib/service/ai/chat_citation.dart)保留原问及当前路径中的固定内容 | [添加引用](../web_client/src/components/ChatReferences.tsx)从暂存出处、标注、想法、会话选取。固定指纹留当前浏览器，服务器仅在当前分支匹配 | [专项](reading-2.1-phase4-chat-references.md)及 `chat-references/{browser,browser158,webkit,server}.log`。[未发引用](reading-2.1-phase4-chat-display.md)刷新后需重选。冻结版在同一聊天组件内切回话题可带回未发选择，网页切换时清除。固定状态不跨设备。 |
| 从本机附图、截当前页、确认发送目标、跨端回看、缺图重试 | 原生保留选图和 PDF 整页截取，恢复时校验缓存文件，缺图不悄悄重发 | [附图](../web_client/src/components/ChatImage.tsx)支持选图及[书内截页](reading-2.1-phase4-chat-capture.md)，可放弃、确认后另行发送。PDF 取当前整页，EPUB 重绘可见文字和本书插图。历史图按版本加载。缺图或多图须核对文字重发 | `native/cloud.log`、`web/assist-browser7{,-158,-wpe}.log`、`chat-capture/{138,158,webkit}/browser.log`。EPUB 复杂版面可能有差异，三端安装版互传图片仍待验。 |
| 流式生成、停止、中断保留、复制、编辑后重发、重新生成、选择分支 | [原生状态](../lib/providers/ai_chat.dart)保留旧回答，现已能选分支，换序后保留草稿和固定引用 | [重发](../web_client/src/components/TurnActions.tsx)产生新消息。两入口选择分支，过期版本要求重新确认，部分回答标示中断 | `native/{branch,widget,cloud}.log`、`web/assist-browser7.log`、`web/full-3.log`。异常父链或未完成旧记录可能只读。 |
| 查看输入、输出、缓存命中与工具过程，保存回答为读书笔记 | 原生保留用量、工具步骤、来源与[另存或追加笔记](../lib/widgets/ai/save_ai_note_dialog.dart) | [全局和书内](reading-2.1-phase4-message-details.md)显示主回复用量、实际步骤和受限摘要。关联书籍后可另存，完整选文匹配唯一有效原标注时也可确认追加。书内仍可存为想法 | `web-message-details/{server-complete,web-final}.log` 和 `web-message-details/{chromium138-final,chromium158,webkit-retry}/browser.log`。网页不展示工具原始输入输出，无法补录无步骤的旧回答。主回复用量不包含压缩、追问、记忆及子代理。 |
| 开关会话同步、含图和旧会话多端往返、删除后不复活 | [同步模块](../lib/service/sync/v2/sync_optional_modules.dart)对本地、云库和撤回授权分开处理 | 服务端按版本与父链保存，网页从本库取回，旧附件链接失效 | `native/{legacy,cloud}.log`、`sync/permissions.log`、`chat-references/server.log`。安装版三端同时离线修改、彻底断电仍待验。 |

## 模型、设置、角色与个人记忆

| 冻结版操作 | 原生 2.1 | Web 2.1 | 已有证据与例外 |
| --- | --- | --- | --- |
| 添加、测试、改名、设默认、停用或移除提供方，新增、切换或删除模型 | [服务列表](../lib/page/settings_page/ai_provider_list_page.dart)和[详情](../lib/page/settings_page/ai_provider_detail_page.dart)保留模型目录、受影响场景预览及失效选择修复 | [设置](../web_client/src/pages/SettingsPage.tsx)配置代理端点、默认及其他模型，测试、移除、密钥掩码，换地址或协议须重新填写 | `flutter/full-2.log`、`server/routing.log`、`server/turn-1.log`。用户的旧密钥不随普通偏好迁入。已验证停用提示、移除前提示受影响的用途、保留失效选择和主动重置。未保存的地址不能用旧配置做连通测试。 |
| Chat Completions、Responses、Anthropic、Gemini。换协议、设置上下文、轮换多个密钥、限制每分钟请求数 | 保留每模型覆盖、[密钥轮换](../lib/service/ai/ai_key_rotator.dart)与[排队](../lib/service/ai/ai_request_queue.dart) | [代理配置](../server/lib/services/cloud_services_config.dart)与[请求传输](../server/lib/services/model_transport.dart)支持四类协议。[模型设置](../web_client/src/components/ProviderDetails.tsx)含逐模型协议、上下文、主备密钥及停用，另有云端每分钟生成次数上限 | `web/service-forms-138-3.log`、`services/native/complete.log`、`cloud-ai/README.md`、`server/full3.log`。核对了密钥不回显、切服务时清空密钥、编辑草稿遇到远端更新须自行处理及不同设备明确授权使用。 |
| 分别给对话、想法、翻译、OCR、标题、追问指定模型与推理强度，临时换本次模型 | [场景](../lib/service/ai/ai_routing.dart)与会话覆盖保留，失效配置不得改用其他服务 | [场景](../web_client/src/components/ModelRoutes.tsx)前五项独立，追问在伴读偏好里选，当前对话在工具区改。强度只发给支持的模型 | `server/{routing,turn-1}.log`、`web/assist-browser7.log`。智能追问可单设，自动为默认值。`web/assist-private-138-5.log` 实测中等强度，`server/assistance-target.log` 核对地址或协议改变后标题与追问独立暂停，不跟随更换。 |
| 首轮生成标题与标签、主动生成、智能追问填回输入框，关掉后不多发请求 | [设置](../lib/page/settings_page/ai.dart)保留标题、同次或额外追问和独立模型 | [伴读偏好](../web_client/src/components/CompanionSettings.tsx)按当前库和浏览器另开首轮标题与追问。模型变更有失效提示，拒绝旧结果覆盖用户改名 | `server/turn-1.log`、`web/assist-browser7{,-158,-wpe}.log`。网页额外请求只用摘要性摘录，不等于原生同次追问模式。 |
| 默认角色、会话改选、全局指令、管理自定义角色 | 默认伴读、学者精读、费曼讲解、多问我一步、外语私教与自定义角色保留 | 默认角色与系统指令共享。全局和书内可改选，角色区新建、修改、删除。不可用时需重新选择 | `server/turn-1.log`、`web/assist-browser7.log`。翻译、标题、OCR 不继承聊天角色。冲突须回原生核对。 |
| 按需启用阅读技能，查阅适用条件，新增、编辑、删除自定义技能 | [目录](../lib/widgets/ai/companion_catalog_page.dart)保留检视、结构、术语、论证、理解、批判、文学、跨书比较八类 | [共享定义](../packages/anx_sync_core/lib/reading_skill.dart)，[工具区](../web_client/src/components/ReadingTools.tsx)允许按需调用，角色与记忆页维护自定义技能 | `server/routing.log`、`flutter/full-2.log`。[八种内置技能](../web_client/src/components/SkillChoices.tsx)显示适用情形。自定义技能按浏览器、库和当前内容版本单独信任，修改即失效，`web/assist-private-138-5.log`。技能不额外授予查书或联网权限。 |
| 新增、打标签、编辑、暂停、忘记、合并、撤销合并，选择随本轮附带的记忆 | [记忆管理](../lib/widgets/ai/personal_memory_page.dart)保留原记录、来源、纠正、停用和撤销合并 | [网页管理](../web_client/src/components/PersonalMemory.tsx)支持搜索来源、筛选、批量管理、手动与提议合并撤回、最近一轮用过的记忆。逐轮明选至多 10 条，不自动附带标签匹配结果 | [专项](reading-2.1-phase4-memory.md)及 `memory/{138,158,webkit}/browser.log`。同步正文与标签，暂停、来源、撤回原件保留在本浏览器当前库。清除站点数据后失去撤回依据。 |
| 开启自动个人记忆并独立选模型。拒绝记录、引用或已有记忆不误收 | [原生后台](../lib/service/ai/memory_background.dart)与聊天结果分开 | 本机默认关闭，设置模型、强度、规则与重置，查用量，单独停用。[筛选](../packages/anx_sync_core/lib/memory_candidates.dart)最多选三条当次候选原句。提取失败保留回答 | `memory/{server,server-agent,web}.log`。已验支持的拒绝与引用格式、附带记忆跳过、停用及跨设备隔离。没有验证真实模型对任意敏感内容或引文的判断。 |

## 工具与交互视图

以[冻结沿用的工具注册表](../lib/service/ai/tools/ai_tool_registry.dart)、[会话权限](../lib/service/ai/session_tools.dart)为起点。合并声明按各自授权核对，不把旧工具收据当作仍在调用的工具。原生按设备上限和会话限制取交集。网页用[本窗口工具](../web_client/src/components/ReadingTools.tsx)，读、提议修改、联网、技能、记忆、视图分别选择。授权不是共享偏好。

| 原生保留的操作及标识 | Web 路径和边界 | 证据与差异 |
| --- | --- | --- |
| 只读发现 `discover_tools`，计算 `calculator`，本地时间 `current_time` | [只读工具](../server/lib/services/library_tools.dart)按已授权范围发现。算术拒绝无穷，时间使用浏览器分钟偏移 | [只读专项](reading-2.1-phase4-library-tools.md)，`toc/test.log`。网页无地区时区名。 |
| `bookshelf_lookup` 查书架分组，`tags_list` 查字典，`books_tags_list` 查指定书标签，`reading_history` 查本书或全库时长 | 书名、作者、组和格式筛选，可单列文件夹（含空目录），标签用 `query_tags` 分权，按日扣除已清理时长。全库时长须读者主动要求 | `toc/test.log`。分页及同名书歧义有反例，未逐项实测真实供应商。 |
| `current_reading_metadata`、`current_book_toc`、`current_chapter_content`、`chapter_content_by_href` | 当前位置与已存位置分开，目录不含正文。`read_chapter` 按当前或指定位置分权，EPUB 目录树、PDF 空页不串读 | `toc/{test,large,flutter}.log`。用户覆盖目录、各类损坏文档和加密 PDF 未验。 |
| `bookshelf_organize`、`apply_book_tags`、`create_book_note` 提议分组、打标签、写笔记 | [修改建议](../server/lib/services/reading_proposals.dart)逐项预览、确认、拒绝，绑定库、会话版本和目标。全局可[整批整理文件夹或标签](reading-2.1-phase4-shelf.md#追加核对--会话批量整理书架)，先预览再一起应用或取消。合并标签须明示 | `shelf-proposals/server.log`、`shelf-proposals/{138,158,webkit}/browser.log`。两种整理工具分开授权及确认，网页用书键与目录名，单批至多 20 项输入。笔记另见 `checks/ai-dart4.log`、`server/full1.log`。 |
| `manage_chats` 改名、标签、归档，`companion_catalog` 编辑角色技能，`personal_memory` 提议增删改合并 | 查对话标题标签另授权，不读取消息正文。不能改写对话内容或改内置角色。记忆只用本轮给出的 ID | `checks/ai-dart4.log`、`web/assist-browser7.log`。覆盖重复确认、版本竞争与取消。 |
| `chapter_rule`、`cleanup_rule` 提议分章和单书替换 | 只列规则与提出修改分开，绑定 EPUB 版本，保存分章规则不意味着应用 | `checks/ai-dart4.log`。覆盖表达式、错书和过期保护。 |
| `render_visualization` 显示交互图表，真实点击后可确认加入草稿 | [交互视图](../web_client/src/components/ReadingVisualization.tsx)明确打开，再由服务端核对有效收据与版本，隔离脚本、存储和网络 | `visualization/{flutter,server,browser}.log`、`web/assist-browser7.log`。失败、撤权和旧收据有对照。 |
| [内嵌答复](../lib/widgets/ai/interactive_reply.dart)的 `pick` 多选、`compare` 逐条查出处、`mindmap` 折叠和复制、`cards` 翻卡和掌握进度 | 两个入口已接入[内嵌答复](../web_client/src/components/InteractiveReply.tsx)，选择后只填入草稿，按本条答复的出处核对。与交互图表分开验证 | 原生 `flutter/full-2.log` 中 `interactive_reply_test.dart`。网页补查见下文。 |

## 问答检索、索引、子代理与压缩

| 冻结版操作 | 原生 2.1 | Web 2.1 | 已有证据与例外 |
| --- | --- | --- | --- |
| 按选文、当前章节、全书或跨书找出处，按编号预览、回原文 | [书内证据](../lib/service/ai/book_evidence.dart)及 `book_content_search` 保留同名异版处理、局部与跨书范围 | [聊天路由](../server/lib/routes/ai_routes.dart)书内本章、全书、笔记。全局可选全库。主动指定范围可直接查，允许模型自行查书后可改检索词 | `server/routing.log`、`search/precise-{138,158}/browser.log`、`chat-references/browser.log`。普通检索回跳与模型是否选对出处分别验。 |
| `notes_search` 关键词、章节、日期、类型、逐页取笔记，另行授权想法、讨论回复、全书整理 | [原生工具](../lib/service/ai/tools/notes_search_tool.dart)默认普通标注。取讨论回复须明确要求 | [网页工具](../server/lib/services/note_lookup.dart)区分标注、含我的想法、含 AI 回复。仅限当前书与本轮，按章节、日期和类型筛选，返回已覆盖条数与继续位置。删除与未决版本不进入结果 | `server/note-lookup1.log`、`web/assist-private-138-5.log`。直接查找与模型调用都验证下一问不继承授权。 |
| 不调用 AI 做关键词搜索、预热与重建。换版、删书、OCR 纠正后失效 | [本地索引](../lib/service/book_index/local_index.dart)与读书搜索保留，正文索引不上传 | [服务器索引](../server/lib/search/fts_service.dart)从本库原件独立建立 FTS5，设置中可看进度或重建，Ctrl+K 查书、正文、笔记、会话 | [检索专项](reading-2.1-phase4-search.md)，`search/{verified-server,large-epub,final-web}.log`。千书样本复用同一文本，不能推断千份不同原件耗时。 |
| 本地 BGE/E5，下载、手动选文件、校验、暂停续传、切换或移除，关键词与混合检索 | [索引设置](../lib/page/settings_page/embedding_settings.dart)保留批量、网络限制和本机模型管理 | 云库机器另配本地编码器，聊天时单独勾选混合检索，不自动拉取客户端模型或索引 | `flutter/models-1.log`、`server/routing.log`、[检索对照](reading-2.1-phase3-ai.md)。本地样本有同义词召回，也有干扰段落排在答案前。 |
| 本机按当前账号另开云端向量，分别控制上传、下载、Wi-Fi、清理 | [向量传输](../lib/service/sync/v2/vector_cloud.dart)绑定本库，开启后自动上传默认关，下载和 Wi-Fi 默认开 | 服务端资产与网页检索编码器走不同路径，不把用户上传的向量当服务器正文索引 | `sync/permissions.log` 有传输途中撤权。[旧上传与单书恢复](../test/service/cloud_vector_race_test.dart)验证清理前发起的重试不会把向量重新写回。未在物理设备上做长期断网。 |
| 书内、联网分别选检索子代理，关闭后不继承。Tavily 地址和搜索词单独授权 | [原生子代理](../lib/service/ai/search/search_settings.dart)独立路由，切换清理旧线索，网络另开 | [阅读代理](../server/lib/services/reading_agents.dart)书内检索可直接查或指定模型。联网需选择子代理并单独授权，缺模型时保留输入并提示配置，主模型不接手。子代理只收查询和候选，至多三查、选三条，短期线索分库、会话、设备、来源和模型，多分支不复用 | `server/routing.log`、`motion/network/{web-test,browser,server-test,server-replay-1,server-replay-2}.log`、[阶段三对照](reading-2.1-phase3-ai.md)。联网词本身可能含私密输入，未接真实搜索商。 |
| 手动、自动压缩，模型、推理强度、触发与释放比例、最近轮数、批量、重试、材料与输出、超时、模板、跨会话并发及关键词回忆 | [原生压缩设置](../lib/widgets/ai/compaction_settings.dart)保留回答后调度、并发限制和已压缩问答回忆 | [网页设置](../web_client/src/components/CompressionSettings.tsx)按浏览器和库保存。全局和书内都在回答后调度，下一问不等待。回忆最多三轮，限本分支。硬裁剪时补回仍有效的固定引文 | [专项](reading-2.1-phase4-compaction.md)及 `compaction/{server,web}.log` 和三浏览器两入口回归。临时摘要随下一问保存，此前刷新会丢弃临时结果，仍保留原文与此前已存摘要。超长分支跨端实机仍待验。 |

复核时优先看窄范围通过日志。较早的 `checks/aiweb4.log` 与 `web/assist-1.log` 有失败，后续 `web/full-3.log` 记录 97 项通过。原生 `flutter/full-2.log` 记录 1223 项通过、23 项跳过，不能据此把每个子项都判为通过。早期工具回归跳过了 Poppler，目录专项已有独立运行记录。未在本次清点中重跑全套或触发外部构建。

## 网页四类内嵌答复复核

原生入口为 `ai_chat_stream.dart` 的 `InteractiveReply`。网页之前只有普通 Markdown 与单独申请的交互图表，收到旧会话中的围栏列表时只会展示代码。现由[解析器](../web_client/src/components/replyBlocks.ts)识别完整的助手答复。消息原文、同步格式和发给模型的提示未改变。读者自己的示例、生成中或已中断的内容不提供选择操作。格式错误、超过 32,768 个 UTF-16 单元、超过 64 项、跳层、超过六级缩进或单行多于八个出处时，整块保留为文字。长围栏中的示例仍按普通代码展示。

| 合成操作 | 结果 |
| --- | --- |
| 先写草稿，再选第三、第一项 | 勾选时不写入。点「加入输入框」后按原列表顺序追加，不触发发送。只读与过时草稿禁用选择。 |
| 点击单条比较和合并编号 | 只有当前回答给出的编号能开出处预览。未提供的编号标明不可用，行内代码、图片与链接不作为出处。 |
| 折叠大纲后全屏打开 | 完整树仍含所有后代，可水平和垂直滚动。复制的 Markdown 保留标题和两空格缩进。 |
| 学习卡翻面、点答案出处、标记掌握、上一张、复制 | 答案与其出处在翻面前隐藏。掌握后进入下一张，再回看保留翻面状态。按原生格式逐字对照 Markdown 和 Anki CSV。掌握进度、勾选和折叠只在当前组件中保留。 |

[浏览器脚本](../scripts/cloud_browser_interactive_reply.mjs)从回环 Vite 载入全局 AI 和书内 AI 产品组件。合成会话直接放在内存，拦截全部 API 和站外流量，模拟剪贴板写入并核对完整字符串。390 × 800 的 Chromium 138、158、Linux WebKit 27.2 均逐入口通过。证据为 `interactive-reply/{138,158,webkit}/browser.log` 及各目录的两入口截图。网页[交互答复测试](../web_client/src/__tests__/interactive-reply.test.tsx)连同会话和输入框回归共 12 项，见 `interactive-reply/web.log`。全项目类型复核见 `interactive-reply/types.log`。最初并行编辑时遇到书架组件接口尚未补齐，见 `types-shelf-edit.log`，复跑通过。未验证实体系统剪贴板、Anki 实际导入、用户设备上的触屏手势，也未向模型要求它生成指定格式。

从 2.1 根目录设置 `PLAYWRIGHT` 为本地 playwright-core 的 `index.mjs` 路径，设置 `CHROME` 或 `WEBKIT` 为待验浏览器可执行文件。可把 `EVIDENCE` 指向预先创建的截图目录。复跑命令如下。

```sh
node scripts/cloud_browser_interactive_reply.mjs
(cd web_client && node_modules/.bin/vitest run src/__tests__/{interactive-reply,library-conversation,message-input}.test.tsx && node_modules/.bin/tsc --noEmit)
```
