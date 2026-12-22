# 2.0.15 会话、查找和两端接续

## 问题界定

本版承接合并排期，保留原编号。前 78 项来自会话和检索 72 项、关于与帮助 6 项。另核 O33、O37、P39、A28、R01、R46。O35 与未编号的工程检查另列。2.0.13 和 2.0.14 已处理的项目以原验收单为基线，重跑直接受影响的路径。

- 用户已确定旧模板只在有资料且尚未复制时提供。复制后收起，本地原文留存。振动测试仅在调试版展示，日常振动偏好继续有效。
- 本轮不增加搜索权限，不设额外费用门槛，不用用户凭据或真实书库。主会话、检索子代理、联网子代理继续分工。平台测试通过后再逐项复核发布条件。真实手机的阅读感受由用户安装后反馈。
- 2.0.16～2.0.18 保留给真机反馈，按需要使用 1～3 个版号。2.1.x 专注 Web，暂不启动。

![对话中断、保存笔记和标题生成的界面示意](reading-2.0.15-sketches.png)

![Markdown 切换时保留发送键](reading-2.0.15-markdown.png)

## 编译前逐项核对

下列测试路径均相对仓库根目录，未带目录的测试名可在 test 中按文件名查找。离线回答来自本机脚本或回环 HTTP 服务。实际 ONNX 模型数据单列。没有用脚本输出代替付费模型的自主决策。


### 索引、搜索和子代理

|编号|实际行为|核对依据|
|---|---|---|
|L02|书内查找持续显示具体原因。缺原件、未装模型、仅关键词、索引未完成、书籍版本变更、模型或版本不一致分开处理。仅检查文件和已有索引，模型与书籍匹配且全部块完成才可用语义。|test/service/book_index/reader_search_test.dart 核对无索引、半成品、换模型、完成、替换原件和缺原件。test/widgets/book_lookup_test.dart 覆盖输入后原因仍可见、建索引进度、缺模型从阅读菜单直达设置并返回、换书或换模型提示、原文预览和返回。|
|L09|等待首字节显示连接状态，小于 1% 标明实际字节。HTTP 状态码、证书、超时、断流和磁盘分别反馈。可暂停续传，安装前核对模型与分词文件。|test/embedding_settings_test.dart 覆盖首字节、HTTP 503、原始与封装的 TLS 和磁盘错误、暂停、仅 Wi-Fi 与重试。test/service/book_index/model_download_http_test.dart 验证回环服务仅发头时会超时并有限重试，model_install_test.dart 验证续传、损坏文件拒绝和真实模型导入。|
|L12|「每批读写块数」可选 2、4、8、16，默认 4。提示分批读写、逐块编码，以及增大批量会延迟暂停和进度刷新。|test/embedding_settings_test.dart 检查名称、说明、默认值、16 重开和关键词模式隐藏。test/service/book_index/local_encoder_test.dart 用真实 BGE 首批 4 块后暂停，再按 8 块续建至 12，最终建完并搜索。|
|L20|查书卡按轮列出关键词原文匹配、文字相关性或混合排序。设置页说明人名、原句使用关键词有时更准。混合保留字面命中，模型不可用或超时回到纯文字。|test/service/book_index/reader_search_test.dart 核对跨块原句去重、失败回退、真实双模型同组首问与追问、片段回查和进度。test/service/search_feedback_test.dart 核对三种路径在卡内的顺序。|
|M10|输入区地球按钮旁显示本会话授权状态，按需提示并直达 Tavily 地址或密钥、联网子代理模型、会话工具设置。配置不代替会话授权，允许联网不发搜索请求。|test/service/search_feedback_test.dart 逐项切换缺失条件、从提示打开模型选择并核对其他会话，test/widgets/ai_chat_routing_test.dart 在 360 宽手机布局开关、全关、复位、新建会话。|
|P11|普通会话只向已选书内检索子代理委托。会话工具里能直接选子代理，未绑定书时须指定有效书号。关闭权限、模型失效、缺书籍范围、原文无法核实和确实没查到分别反馈。|test/service/search_feedback_test.dart 走配置、授权、作用范围和模型恢复提示，test/service/search_delegate_test.dart 验证错书、撤权和失效来源，test/service/reading_evidence_flow_test.dart 核对同音人名、邻段否定、原文预览和阅读进度。|
|P12|在书内搜索的工具说明和想法帮助分别说明发送范围与服务。@AI 由想法场景模型接收选文、讨论和获准查询的本书片段，不能联网搜索，无需另配子代理。|test/service/search_delegate_test.dart 用自制 EPUB 从想法工具取得本书片段，test/service/search_feedback_test.dart 核对跨书拒绝、撤权和联网工具隔离，test/widgets/private_thoughts_test.dart 验证帮助、讨论范围及失败重试。|
|P30|网页与书内原文分别显示。网页卡列出标题和站点并可打开校验过的链接，原文卡按书名、章节及来源编号展开，类型错配不展示材料。|test/service/tavily_search_test.dart 本机回环服务与历史卡核对仅发关键词、去除无效链接、保留来源域名及网页说明，test/service/search_feedback_test.dart 验证原文卡和错配处理。|
|P32|结果卡显示查找次数、返回条数及书内每一轮实际路径。空结果区分没命中和候选未入选，搜索超时单独标明，错误只传递安全分类。|test/service/search_delegate_test.dart 核对最多 3 轮和 3 条、超时后不再请求、关键词与混合等路径，test/service/search_feedback_test.dart 验证安全类别到主模型和结果卡，test/service/reading_evidence_flow_test.dart 核对真实本机查找路径传递。|
|P33|同会话、同子代理、同书版本只暂存命中所选证据的查找词，空闲 15 分钟失效。追问会重新取证编号并在卡片标明复用查找词，设置中说明期限。|test/service/search_delegate_test.dart 用自制 EPUB 及脚本追问，核对换会话、换文件、换模型、到期和未选词，test/service/tavily_search_test.dart 回环请求核对子代理未收到历史、记忆、压缩或工具。|

### 会话输入、显示与附加操作

|编号|实际行为|核对依据|
|---|---|---|
|M05|区分主动停止、认证问题、限流、请求被拒、网络断开、服务提前结束和长时间无回应。中断类别随未完成回复保存，不落服务原始报错。|test/service/ai_chat_history_routing_test.dart 让回环服务送半句后断流，重开文件仍见正文与中断状态。test/service/responses_chat_model_test.dart 检查 HTTP 401、403、429、空返回、停滞与持续输出。test/service/chat_completions_usage_model_test.dart 覆盖无结束标志的半句。|
|M11|正文、引用、代码沿用会话字号，操作图标可以换行。|test/widgets/conversation_drawer_test.dart 在宽 335、字号 24 下展开收起思考、显示长代码和引用、复制答案。检查布局异常和剪贴板。|
|M12|源码与带格式编辑共用一份 Markdown。切回格式时在切换键上方提示只预览常用语法，表格和公式以发送后为准。提示 3 秒后收起，不接收触摸，立即发送无需等待。|test/widgets/markdown_input_test.dart、test/widgets/ai_chat_routing_test.dart 检查标题、源码互切、回车和实际发送。宽 360 下连续切换，检查提示存在期间发送位置不变、可点击，实际发出原始 Markdown。两处编辑器的模拟器输入另查。|
|M15|编辑改名为「改写后再问」，原消息仍在。重新生成只使用原问题和对应图片，不清空正在写的下一问。|test/widgets/conversation_drawer_test.dart 验证铅笔位置和原文恢复。test/widgets/ai_chat_routing_test.dart 验证新草稿不被重生成覆盖，仍在原会话。|
|M18|存入笔记显示目标书、可用章节、已有笔记和追加或新建。凭书籍版本和本轮选文确定目标，失联时不改存当前打开的另一本书。|test/widgets/save_ai_note_test.dart 用同名两书和临时 SQLite 验证错误书号、新建、已有笔记以及并发改写后拒绝覆盖。test/widgets/conversation_drawer_test.dart 验证版本匹配。重开后没有本轮划线关联时只能新建。|
|M20|服务返回的思考过程默认收起，复制和存入笔记取答案正文。|test/widgets/conversation_drawer_test.dart 展开、收起并检查复制的 Markdown 保留标题和引用，不含思考。另见 test/service/ai_chat_history_routing_test.dart 的工具记录隔离。|
|M35|重新生成标题和标签前展示服务、模型、主机、取材范围与额外请求。只用首问前 200 字及首答前 240 字。保留手改。|test/widgets/conversation_drawer_test.dart 核对取消零调用、确认一次。test/service/ai_request_queue_test.dart 验证排队时服务变更不改投。|
|M40|本机超限按图片、固定引用、本轮文字、提示词及工具中的最大项说明估算用量与处理办法。明显超限时恢复可编辑输入，原会话不增加空答复。排队后加入系统提示等才超限时保留失败草稿，后续文字压缩与找回跳过无答复的旧问题。|test/service/context_window_test.dart 对照四类占用、长工具结果、图片及固定引用。test/service/chat_compaction_request_test.dart 核对 17000 字被本机拦截、前后请求数和历史，test/widgets/ai_chat_routing_test.dart 覆盖改短重发。|

### 模型选择、服务与自动调用

|编号|实际行为|核对依据|
|---|---|---|
|N05|场景页展开继承的服务和实际模型。随会话生成标题和追问时注明新会话默认模型，已保存会话的标题仍以原模型为准。|test/ai_scenario_settings_test.dart 同时检查 3 项全局继承和 2 项随新会话的显示。test/service/conversation_title_test.dart 验证旧会话使用原模型或指定标题模型。|
|N06|停用、删除前均列出依赖的默认服务、场景、自动任务及搜索子代理。确认后保留原选择，停用隐式默认也不会将请求转给下一家。|test/ai_scenario_settings_test.dart 在 360 宽窗口区分两家服务，核对取消、确认、停用、删除及无关任务。test/service/ai_request_queue_test.dart 删除默认后清空、重加服务，只有手动指定才恢复。|
|N11|服务的模型列表同时显示实际协议和单独指定标记。删除模型时仅清除相应覆盖。|test/widgets/ai_model_catalog_test.dart 在窄屏修改 Chat Completions 与 Responses、保存并删除。test/service/ai_routing_test.dart 验证不同模型的实际协议。|
|N12|按服务和模型保留本机设置的上下文上限，优先于后续导入的服务目录值。说明其用于估算和压缩，服务方仍可拒绝超长输入。|test/widgets/ai_model_catalog_test.dart 验证非法值拦截、保存前不生效、导入后本机 128000 仍生效、另一模型跟随目录和本机覆盖不进入普通备份。test/service/context_window_test.dart 验证估算和超限。|
|N13|密钥默认遮蔽，删除前显示剩余启用且非空的密钥数，不显示密钥内容。不同会话轮换，同一会话遇到已移除密钥会停止使用。|test/widgets/ai_model_catalog_test.dart 检查默认遮蔽、剩余 1 和 0、取消及保存。test/service/ai_routing_test.dart 覆盖轮换、会话复用、移除及请求完成不写回旧密钥。|
|N15|连接测试只请求短文本，结果界面明确视觉和工具调用未经验证，不保存草稿或打断其他会话。|test/widgets/ai_model_catalog_test.dart 用模拟流核对短文本成功和能力说明，另测 401 不展示响应原文、逐模型测试协议和目标。|
|N16|关闭场景会阻断对应请求，想法、划词解释、AI 翻译、识别和手动标题等入口给出原因，可定位到相应设置。保留草稿和模型选择。|test/service/follow_up_suggestions_test.dart 逐个关闭六种场景并检查请求被阻断。test/ai_scenario_settings_test.dart 从禁用的划词解释进入翻译设置。test/widgets/private_thoughts_test.dart 核对关闭时点 @AI 可返回原草稿。test/service/pdf_ocr/ocr_sheet_test.dart 与 test/widgets/conversation_drawer_test.dart 验证关停后识别和手动标题均不发起。|
|N21|标题与标签生成说明额外发送首问前 200 字、首答前 240 字和可能费用。手动生成前展示目的站点、模型，已手改的标题和标签保留。|test/service/conversation_title_test.dart 检查截断、排除引用、图片和推理、手改标题优先、失效不替换。test/widgets/conversation_drawer_test.dart 核对实际目的地、发送范围和确认。test/service/sync_ai_history_deletion_test.dart 验证迟到的结果不能覆盖手改标题及标签。|
|N22|智能追问区分随回复生成和单独计费请求，单独请求最多附本轮问题 360 字和回答 960 字。关闭后不再请求和显示，保留指定模型。|test/ai_scenario_settings_test.dart 检查切换模型时的说明与保留选择。test/service/follow_up_suggestions_test.dart 用本机回环服务确认指定模型、请求次数、去除引用和推理、关闭后零新增。|
|N24|启动时识别场景关闭、服务停用、缺密钥、模型失效和地址异常。失效提示包含场景、服务名或保留的标识、模型。排队后重新检查目的地和有效密钥。|test/ai_scenario_settings_test.dart 检查停用、失效翻译模型及场景定位。test/service/ai_request_queue_test.dart 核对排队撤销、变更服务后禁止发送、旧密钥临时标识兼容。test/service/ai_routing_test.dart 覆盖确认后的识别模型被换掉或停用。|
|N25|说明共用每分钟额度的生成任务及例外。按滚动一分钟依次放行，显示下一次可请求的剩余秒数，撤销等待不占额度。|test/service/ai_request_queue_test.dart 以模拟时钟核对 60 秒降至 50 秒、队首放行、跳过取消项、关闭限制及倒计时消失，另核对排队 46 秒不触发连接测试和追问的响应超时。|
|N26|允许生成标题与标签、首次回复后自动生成两个开关放在一起。关闭自动仍可从历史手动生成，关闭总开关则禁用自动选项。|test/ai_scenario_settings_test.dart 验证两个开关联动和手动模式。test/widgets/conversation_drawer_test.dart 核对手动发起与确认。|
|N28|仅有可取回且未复制过的旧模板时才显示入口。成功复制原始资料后收起，不自动删除。|test/user_prompt_settings_test.dart 用模拟剪贴板逐字核对原数据和收起，覆盖无记录、空模板、损坏数据和已复制。|
|N29|场景、会话和搜索子代理可筛选可用模型。同名服务用主机名区分，失效的当前项在过滤时仍保留原因和修复入口，取消不改选。|test/ai_scenario_settings_test.dart 覆盖搜索筛选、无结果时跳转设置、取消后保持失效和两个子代理独立。test/service/ai_request_queue_test.dart 验证删除服务后排队的标题和追问不请求其他站点。|

### 角色、技能和记忆

|编号|实际行为|核对依据|
|---|---|---|
|O02|学者精读说明切换角色不会自动核实历史背景，角色指令要求区分文本依据和未核实背景。|test/widgets/reading_skill_test.dart 的角色选择页提示与同段三角色本机请求对照。|
|O04|旧 critical 选择沿用，显示「多问我一步」，合适时追问一个问题。具体反例与论证分析按需加载。|test/widgets/reading_skill_test.dart 核对旧码、选择后保存、角色请求与批判阅读工具返回的不同内容。|
|O05|外语私教提示只影响讨论，划词翻译继续执行翻译模板。|test/widgets/reading_skill_test.dart 对照同一会话下语言私教聊天与翻译请求，翻译请求不含角色指令。|
|O08|技能新建和编辑页用追问口吻与检查反例两例说明分工。试用遇聊天关闭会提示原因和设置入口。|test/widgets/reading_skill_test.dart 覆盖新建、修改、恢复、停用、取消、删除、试用关闭与仅发送试用材料。|
|O12|检视阅读要求先说实际看过哪些材料，再给出一处可马上开始读的内容、理由和一个阅读问题，仅有书目信息时说明建议暂定。|test/widgets/reading_skill_test.dart 读取按需工具返回全文核对范围、起点和理由，test/service/skill_evaluation_test.dart 对照技能目录和用例结构。|
|O17|批判阅读仅用于当次分析，重述原主张后用证据、反例及反驳检验。角色不再内置整套检验。|test/widgets/reading_skill_test.dart 本机模拟服务通过工具调用索取批判阅读，首请求无步骤，后续请求仅包含选中方法，关闭工具后不加载。|
|O19|主题阅读要求先列真正有原文的书，另列缺材料的书，少于两本时索取缺文，不宣称查过缺书。|test/widgets/reading_skill_test.dart 核对实际工具返回的步骤，test/service/skill_evaluation_test.dart 对照用途与证据要求。|
|O21|添加和修改记忆时举「优先举反例」为例，指明摘录可存书中笔记，并说明标签匹配及跨书使用。|test/service/personal_memory_test.dart 验编辑器、保存、暂停、改后恢复、合并撤销。|
|O24|忘记确认框明确会从跨书记忆库删除所选项和合并前的原记录，历史对话和笔记中的原文保留。|test/service/personal_memory_test.dart 从回复页确认删除、工具删除取消和确认、合并前后对照，其他条目仍在。|
|O26|从回复打开使用过的记忆，可直接编辑、暂停和恢复。列表仅显示该回复关联条目。|test/service/personal_memory_test.dart 模拟点击编辑、停用、恢复、忘记并核对后续匹配结果，test/service/book_chat_flow_test.dart 对照发送材料与关联 ID。|
|O27|开启前说明额外请求、可能费用、最新消息中的候选句和规则，明确排除旧消息、附加选文、回答及工具结果。修正旧式回车、跨行书名和快查引用混入候选句。|test/service/personal_memory_test.dart 选模型后仍须单独开启，本机模拟服务收到的输入只含本轮偏好句，检查自定规则、历史、选文、快查、回复和请求次数。|
|O28|自动提取显示最近时间、保存、无新增、跳过、取消和失败原因。本机状态只存时间与类别，不记录正文或服务错误原文。|test/service/personal_memory_test.dart 覆盖关闭、明确拒绝、并发去重、缺模型、空结果、格式错误、认证失败、撤权、重开与备份排除。|
|O29|仅当前书有旧资料时提供回看。旧想法只读，暂停或原文已修改时无法选用，勾选仅带入下一问。未转成全局记忆，无删除计划。|test/widgets/private_thoughts_test.dart 验空库、错书、暂停、原文修改、勾选和旧数据不变。test/service/book_chat_flow_test.dart 验仅本轮含所选文字，标签、原文摘录、会话存档、下一问均不夹带。|
|O30|仅有可读旧主题记录时显示。回看时可复制或保存 Markdown，保留双书已核对的原文、想法、匹配回答，缺失处提示。|test/widgets/thematic_reading_test.dart 自制两本 EPUB 验空库隐藏、损坏记录隔离、异书替换拒绝、复制及模拟选择路径后实际写文件，test/service/thematic_reading_test.dart 验回答与原始双书引用对应。|

### 压缩与历史找回

|编号|实际行为|核对依据|
|---|---|---|
|O32|摘要把后来的纠正加粗置前，列出原轮次。被明确纠正的旧结论会移出摘要，旧问答仍留在历史。|test/widgets/compaction_settings_test.dart 核对纠正排在旧说法之前。test/service/conversation_compaction_test.dart 对照增量替换、来源轮次与原话。|
|O34|显示自动压缩开启、关闭、暂停和运行状态。上次失败保留本机原因码，区分超时、限流、认证、断网、格式、预算和摘要未缩短等，成功清除错误。|test/service/conversation_compaction_test.dart 验证失败原因不含服务原文，重新打开可查，暂停后迟到结果不写回。test/widgets/compaction_settings_test.dart 对照运行和失败后的界面。|
|O36|按当前会话模型实时换算触发点和回落目标，触发点超过实际可输入量时提示调低比例。|test/widgets/compaction_settings_test.dart 用 8192 窗口对照 90% 触发 7373、目标 3072、输入上限 6144，改成 70% 后触发 5735，警告消失。|
|O38|设置页按压缩模型窗口扣除回复、指令及格式开销，显示实际材料和输出上限。旧摘要与新材料共用材料预算，单轮超预算在本机停止。|test/service/conversation_compaction_test.dart 交叉测试自定义材料限制与模型上限。test/service/chat_compaction_request_test.dart 核对 1024 窗口下每次估算输入不超过 768，实际请求输出上限 256。|
|O39|整理进度同时显示请求总数和其中的缩批重试次数，失败不会保存半份摘要。|test/service/chat_compaction_request_test.dart 对照本机服务 3 次实际请求含 1 次重试。test/service/conversation_compaction_test.dart 对照批次 32、16、8、4、30 及重试上限。test/widgets/compaction_settings_test.dart 读取运行中进度。|
|O40|普通设置显示每次等待上限（含服务限速排队）和不同会话的后台并发数，默认 600 秒和 1 路，展开高级设置可改。|test/widgets/compaction_settings_test.dart 在 340 宽页面检查默认值、展开并改为 30 秒和 2 路。test/service/conversation_compaction_test.dart 验证默认独占、两路并发、超时后释放位置与迟到回包无效。|
|O41|从会话压缩弹窗查看本轮临时找回的旧问答、来源轮次和纠正提醒。仅在内存留索引和指纹，下一问、清除或删除时清理，不写回摘要。|test/service/chat_compaction_request_test.dart 对照实际发出的第 2 轮原话、固定引用和暂停状态。test/service/conversation_compaction_test.dart 检查硬上限挤出、换问题与改前文。test/widgets/compaction_settings_test.dart 展开对应轮次查看原话，不混入思考。|

### 工具、权限和交互结果

|编号|实际行为|核对依据|
|---|---|---|
|O42|会话工具页单列阅读技能。未绑书、未找到本机书、全局关闭和本会话暂停各有原因。暂停后保留定义。|test/service/tool_scopes_215_test.dart 在 360×720 菜单核对未绑书及绑定书名，test/service/reading_tools_test.dart 核对按需入口，test/service/tool_availability_test.dart 捕获关闭工具后的本机请求，未带 tools。|
|P01|会话工具页使用本轮注册表，逐项显示全局禁用、本会话关闭、缺书、缺当前章或目录、需 EPUB、检索模型和联网条件。旧会话不能借调用方传入的列表越过全局或本会话限制。|test/service/tool_scope_test.dart、tool_scopes_215_test.dart 交叉撤销，test/widgets/ai_chat_routing_test.dart 在手机宽度核对会话隔离、暂停和恢复。|
|P02|打开旧对话的工具菜单时，应用在本机重新计算列表。单问能力时也按最新授权附上可用、关闭、缺上下文和合并后范围，该轮不提供可执行工具。|test/service/tool_availability_test.dart 用本机 HTTP 捕获带旧错误回答的请求，变更全局和本会话授权，比较旧、新会话和实际请求体。tool_scopes_215_test.dart 验证应用内菜单。|
|P03|有输入草稿时按实际选取流程显示首轮会提供的工具，并将未匹配、未授权、只查状态和已附日期分开。无草稿时显示当前可用性。只读工具仍可按需发现。|test/service/tool_scopes_215_test.dart 对照计算器命中、已授权的阅读信息未命中及标签按需发现。tool_search_test.dart 核对文字与本机向量排序。选取结果不承诺模型一定执行。|
|P07|工具菜单与阅读信息结果卡显示已绑定书名及本机书号。绑定失效或读者切书时停止读取。|test/service/tool_scopes_215_test.dart 核对菜单及真实工具回执 Harbor (#1)，已创建的工具在撤销授权后执行失败。test/service/reader_book_isolation_test.dart 验证换书后丢弃旧目录。|
|P09|当前章与指定章共用 read_chapter。省略 href 只读本会话正在读的章节或 PDF 当前阅读位置附近的内容，缺书、缺章节、缺阅读桥时不提供该范围。|test/service/tool_scopes_215_test.dart 验证无当前章时不注册，双授权下仅一份接口，省略目标读取当前章，离开阅读器后已获取的接口也拒绝读取。|
|P10|指定目标必须精确命中绑定书当前目录，包含嵌套项。返回书号、标题和原始 href，默认和上限为 12000 字符。目标失效、格式错误、无权限和空正文分别报错，不切换阅读位置或退回当前章。|test/service/tool_scopes_215_test.dart 对照子目录 b#2、过期地址、空值、空正文及拒绝授权的不同错误、指定 700 字符和默认截断，以及单独授权与中途撤销。检查阅读桥实际收到的调用，错误目标无读取。|
|P13|笔记结果卡显示本轮同范围已覆盖量、尚余条数和分页信息，重复页和跳页不重复计数。|test/service/note_history_scope_test.dart 用 127 条本地记录核对三页剩余 77、27、0，复核重叠页、跳页、响应预算、同名书和讨论授权。test/widgets/notes_coverage_test.dart 检查保存后的脱敏卡显示尚余 50 条。|
|P16|阅读记录描述、模型收到的工具说明和结果卡都提示记录时长不能衡量是否理解。|test/service/tool_availability_test.dart 检查实际请求中 reading_history 的说明。tool_scopes_215_test.dart 核对结果卡文案，note_history_scope_test.dart 核对时长、日期、书号和已删除书。|
|P17|字典与书籍标签共用 query_tags。省略参数仅查字典，字典单独授权时接口不提供 bookIds。|test/service/tool_scopes_215_test.dart 在临时书库建立标签及归属，断言字典无书号。tool_availability_test.dart 捕获双授权和仅字典授权时各一份 query_tags 参数定义。|
|P18|只按明确提供的正整数书号查询归属。空列表、错误类型、混入非法书号均拒绝。仅授权书籍标签时 bookIds 必填，不能反查字典。|test/service/tool_scopes_215_test.dart 验证有标签和无标签的两本书、空列表和旧会话限制，撤销后旧接口不能继续查。tool_availability_test.dart 验证仅有书籍授权时发出的必填字段。|
|P20|分章助手在同一本 EPUB 对照命中、未匹配的原目录标题及同级重复标题，每类列总数及前 20 个样例。零命中时禁用保存或应用。确认时再核对书、阅读器、目录及规则版本。保存和应用分开。|test/service/epub_outline_test.dart 用离线阅读桥样例核对跨卷同名与同级重复、漏项、零命中、取消、保存、另行应用和删除恢复。漏项按原目录标题出现次数比较，不能推断原目录本身没收录的章节。|
|P21|净化助手复用本书替换编辑器，预览逐段显示前后文，前三项后可继续展开。改动后需重验，删除仍在规则页。保存前核对书与规则版本。|test/service/cleanup_rule_tool_test.dart 验证第四条潜在误伤可展开查看、本书与全局隔离、并发改动、取消和拒绝工具删除。|
|P24|个人记忆确认框说明影响其他书，递归展开此前合并过的原文及本次拟保存文本。确认后复核权限和原条目版本。|test/service/tool_scopes_215_test.dart 对 A+B 再与 C 合并，核对警示、三个原文与合并稿。确认前修改 C 后拒绝整次合并。|
|P26|按相对日期查记录或笔记时，同时有时钟和对应查询权限才附本机日期，省去独立时钟接口。引用内的时间问题不触发。|test/service/tool_availability_test.dart 本机截获“这周读了多久”请求，仅有 reading_history 并附日期。撤销时钟授权后日期消失。tool_scopes_215_test.dart 复核日期值、昨天的笔记、引用排除及需要钟点时保留时钟入口。|
|P35|对照卡把未注明来源、失效编号分开标注。缺证据的一行不影响邻行，只有本轮有效编号可打开原文或想法。|test/widgets/interactive_reply_test.dart 验证混合编号、无引用、链接和代码。test/service/reading_evidence_flow_test.dart 从对照卡、来源列表分别打开同一高亮原文和想法，关闭后 CFI 与 31% 进度不变。|
|P38|演示卡与全屏页均可查看文字。新工具请求要求给出独立说明，超限被拒时仅保留限长文字及超限标记。旧会话优先用同轮答复，再取静态标签。两者都没有时明确提示。|test/widgets/visualization_tool_test.dart 验证手动切换、关闭授权、无 WebView、旧记录、超限后无后续答复。test/service/reading_evidence_flow_test.dart 通过本机 Responses 样例从卡片打开文字，后续请求未回传网页或独立说明。|
|P40|全局重置与会话恢复跟随全局均先列出重新开放以及将关闭的项目，包含旧版整书笔记范围，确认前权限变化会中止。会话恢复保留独立联网选择。|test/service/tool_scopes_215_test.dart 核对恢复清单有已关的指定书籍标签、无原本开启的计算器，取消不变。test/widgets/ai_chat_routing_test.dart 走手机确认流程，reading_tools_test.dart 核对联网状态。|
|P41|笔记、书架和标签卡区分提案、已应用及本机待核对。确认时复核本机授权、会话、提案和关键库记录，整批事务写入。旧卡和跨设备卡可先核对本机目标再手动应用，无法核对原书名、原标签等关键内容时须重新生成。本机确认状态不随偏好同步。|test/service/tool_scopes_215_test.dart 用临时 SQLite 验证旧卡再核对、跨会话阻断、改书与撤权失效、360×720 重开卡片显示提案与已应用、标签合并期间书目变动需重验、重复写入拒绝、移书后清理非空组失败整批回滚、备份排除。ai_tool_safety_test.dart 验证同位置并发提案仅一份能写。manage_chats_tool_test.dart 验证批量修改、撤销、旧预览和跨会话隔离。|

### 版本、帮助、隐私和旧入口

|编号|实际行为|核对依据|
|---|---|---|
|R37|检查结果显示本分支 GitHub 来源、当前版本和实际匹配的 APK 或 EXE、ZIP 文件名。区分无更新、缺适配附件、网络失败和 HTTP 状态码。只打开发布页，下载和安装仍由用户完成。|test/service/app_version_test.dart、test/widgets/fork_about_test.dart 覆盖正式标签、预发布与草稿过滤、无效附件、Android 架构、Windows、同版、断网、HTTP 403 和后台失败静默，使用离线响应。|
|R38|关于页捐赠入口和确认框都写明由上游原作者 Anxcye 收款，保留原捐赠渠道限制。|test/widgets/fork_about_test.dart 进入说明后取消，未打开付款页面、未支付。|
|R40|关于页内可离线核对本版数据去向，分列书摘、记忆、附图与 OCR、自动 AI 请求、WebDAV 书库及密钥授权、云端向量和本地正文索引，保留并标注上游隐私政策及条款。|test/widgets/storage_settings_test.dart、test/widgets/fork_about_test.dart 核对六段说明、明文密钥风险与上游出处，四语逐键比对。|
|R41|本版帮助和问题反馈排在上游帮助、官网和社区之前，显示随安装包读取的版本号。本分支未启用 GitHub Issues，提供含版本号的反馈模板和仓库主页，提示回原获取渠道反馈，不自动发送。|test/widgets/fork_about_test.dart 在 320×480、1.5 倍字下打开说明、复制模板、核对版本及入口顺序。|
|R42|版本行有独立的一键复制按钮和复制结果，保留连续点版本行 7 次开启开发者选项，关闭后返回。|test/widgets/fork_about_test.dart 读剪贴板写入内容，验证按钮不解锁、连续七次开启、关闭后返回。|
|R43|振动测试页唯一入口由编译期 kDebugMode 限制。保留外观里的日常减少振动开关。|lib/page/settings_page/developer/developer_options_page.dart 入口检查，test/widgets/fork_about_test.dart 验证调试版展示，test/widgets/storage_settings_test.dart 操作日常开关。正式包另查。|

### 六项专项检查

|编号|实际行为|核对依据|
|---|---|---|
|O33|清除前提示下一问可能超出窗口或省略早期原话。重建仅接受单段 JSON 或单个 JSON 代码块，通过结构、轮次、替换编号和长度校验后才保存。清除不改暂停选择。|test/service/conversation_compaction_test.dart 拒收多段、带解释、错类型、越界轮次和无效替换，失败保留旧摘要和原消息。test/service/chat_compaction_request_test.dart 核对清除后重新发送原话。|
|O37|默认保护最近 6 轮，可修改。解释预留回复后的可用输入量，提醒小窗口仍可能省略最近问答。无答复的空草稿不占保留轮数。|test/widgets/compaction_settings_test.dart 改为 4 轮后读回。test/service/conversation_compaction_test.dart 对照小窗口、低回落目标和夹有空草稿的历史，最近完整原话和编号仍正确。|
|P39|维持 256 KiB UTF-8 限额、离线隔离和原生确认。启动超时、脚本失败及渲染进程退出后卸载网页并显示文字。|test/service/visualization_document_test.dart、test/visualization_document_test.cjs 在离线 Chromium 138 验证外部请求为零，脚本读不到父页、本机存储及原生接口，覆盖超限、异常、死循环、超额画布、Worker 退出和草稿清理。test/widgets/visualization_tool_test.dart 验证刚好 256 KiB、超 1 字节、文件与网络拦截及模拟 Android/Windows 进程退出回调。未在手机或 Windows 真机触发崩溃。|
|A28|隐藏窗口后，在关闭数据库前限时等待已有 PDF 队列和当前 EPUB 进度，保留逐步超时和异常记录。窗口位置末次写入失败不会再记成成功。|test/service/window_geometry_test.dart 验证连续拖窗、末次保存、写入失败、超时和重新读取。test/service/storage_move_test.dart 用临时 SQLite 模拟 PDF 已排队及当前会话，重开检查第 8 页、80% 和 40 秒。Windows 原生窗口退出另测，关窗时 EPUB 的真实 WebView 位置须结合设备反馈。|
|R01|保留设置首页直达，二级设置和桌面详情各自显示操作结果，墨水模式进出无过渡。窄屏朗读服务下拉框按可用宽度布局。|test/widgets/storage_settings_test.dart 在 320×480、1.5 倍字逐页滚动到末段并核对开关和 OCR 保存反馈，手机、桌面、墨水模式验证存储路径复制成功、失败及返回不串页。test/widgets/comic_defaults_test.dart 三种尺寸核对漫画末项保存重开。test/widgets/reader_route_test.dart 回归独立阅读路由。索引页另见 test/embedding_settings_test.dart。|
|R46|日志显示及导出时分别遮蔽常见网址和凭据。先预览拟导出的同一份内容，提醒自定义文本可能仍含隐私，确认后不纳入后续新日志。读取失败可见且可重试。|test/service/storage_move_test.dart、test/widgets/storage_settings_test.dart 检查旧日志和新写入、损坏日志重试、取消、导出文件内容、预览期间新增日志未混入。|

## 其他工程核对

- 压缩附加检查 O35。支持跟随会话或指定独立压缩模型、推理强度和提炼指令。压缩不附带闲聊角色、工具、旧图片或内部思考。 test/service/conversation_compaction_test.dart 验证独立模型、推理强度、自定义模板、模型失效后不改投和排队时停用服务后不再发出请求。test/service/chat_compaction_request_test.dart 检查本机回环服务收到的两条消息及排除项。
- Responses API 的工具参数只有在已声明的对象没有必填项、没有额外结构约束时，才把空白参数按空对象处理。必填参数留空、损坏 JSON 或未知工具不因此获得执行权限。回环测试见 test/service/responses_chat_model_test.dart。
- 200 轮会话基准同时运行 10 轮对照，各自覆盖纯文字、图片及出处，首开一次，其余操作三次。test/benchmarks/chat_baseline.dart 分别采集抽屉和内容切换。Linux 调试环境六组全部通过。每轮流式响应仍执行草稿、第一段、两次定时、主动保存和最终落盘六次，重开核对全部原消息、出处和新回复。历史文件仍为整份原子替换。200 轮带出处共写 804,741 字节，写入量没有下降。只在活动回复内复用与磁盘原文完全相同的历史解析结果，六次保存只解析一次。200 轮含图旧图不再反复压缩，十二次命中已校验的文件，清理扫描一次。调试模式不推算帧率，Windows Profile 另测。
- Windows 退出拆成保存窗口位置、阅读进度、释放服务和关库。窗口拖动和原生退出用 scripts/windows_tts_smoke.ps1。进度另用 test/service/storage_move_test.dart 重开同一个数据库核对。进程被强杀和 EPUB 原生窗口未完成的写入仍有丢失最后一段位置的可能。
- 存储设置、嵌入设置的独立页和嵌入页分别核对成功与失败，检查小屏、墨水模式、桌面返回和错误归属。test/widgets/reader_route_test.dart 覆盖阅读路由。存储排序 100 个文件各读取一次长度。百本书列表和网格见 test/widgets/bookshelf_layout_test.dart，封面缓存和跨日统计沿用[上版记录](reading-2.0.14-plan.md)，未调整算法。
- 原生 PDF 方向、漫画拆页切边、阅读时长、同步跟随和撤销等见前两版的回归样例。更新入口用离线响应核对，未向外部服务提交日志、反馈或付款。未新增第三方依赖。四语检查同时核对改动键和占位变量。

### 本机模型和嵌入设置实测

- 在 Linux x86_64 虚拟机、AMD EPYC 9634 的 8 个虚拟核、约 16 GiB 内存上，以 Flutter Test 调试进程和 ONNX Runtime 1.22.0 使用 Xenova 的量化 BGE-small-zh-v1.5（75c43b06）和 multilingual-E5-small（761b726d）。模型及 tokenizer 按项目固定版本、长度和 SHA-256 校验。以下为离线样本，未请求外部服务。RSS 采样间隔 10 毫秒，包含 Flutter、Dart 和原生库。每轮在同一进程先测 BGE 后测 E5，各自基线不同，不据此推算手机或 Windows 性能。
- test/service/book_index/local_model_resources_test.dart 先测冷查和五次连续编码，再向 36 段样书建索引并同时提交三次查询编码，之后对长查询强制设置 100 毫秒限时。生产中自动查书沿用 6 秒限时。改前两种模型各最多有 4 个编码 isolate，改后同一模型共用 1 个。超时会立即让调用者回退，允许已开始的一次分词、加载或原生计算执行完再退出，不强杀仍在使用的原生资源。退出依据为真实 onExit 回调。
- BGE 改前冷查 529 毫秒，连续 90–146、并发 146–163，RSS 基线/峰值/退出后 1 秒为 387.3/705.4/623.0 MiB。改后为 579 毫秒，连续 87–131、并发 141–154，RSS 为 379.1/542.0/516.0 MiB。两次回退时均还有 1 个编码 isolate，自请求开始 335→171 毫秒时已归零。
- E5 改前冷查 2648 毫秒，连续 1097–1246、并发 1969–2044，RSS 为 623.0/1868.4/946.1 MiB。改后为 2624 毫秒，连续 1120–1235、并发 1090–1101，RSS 为 516.0/862.0/745.3 MiB。两次回退时均还有 1 个编码 isolate，自请求开始 1564→222 毫秒时已归零。两款模型退出后进程 RSS 仍高于基线，单轮不能据此判断持续泄漏或宣称内存全部返还系统。
- 同一测试另外向乙书建索引，并发对已建索引的甲书做三次完整混合查找，同时令另一条查询过期。BGE 三次一起用 506 毫秒，E5 用 1469 毫秒。三次都走混合排序，首条命中甲书的确切人名，乙书仍独立完成。两款模型同时最多 1 个编码 isolate，完成后均归零。
- test/widgets/book_lookup_test.dart 从真实 BookIndexesPage 启动建索引后返回，已请求的任务继续，完成后向量全部可用且编码 isolate 从 1 归零。控件进程打开前/退出页/释放后 RSS，BGE 为 491.5/576.6/728.8 MiB，E5 为 731.4/685.7/833.0 MiB。
- test/service/book_index/reader_search_test.dart 让 12 组人名首问、同人事件追问分别走纯文字和两种模型混合排序。纯文字首问命中字面，追问全部转文字相关性。按前五条同时找到身份和事件计，纯文字首问/追问 0/1，BGE 3/9，E5 3/10。加入相邻段后分别为 12/8、12/9、12/10。追问第一条误排近名分别有 7、1、1 次。此处比较本地候选排序，未让外部 AI 作答。每条候选回查书籍对应的定位和原文，阅读位置与进度未改变。
- test/embedding_settings_test.dart 以 360 宽手机、1080 宽桌面、360 宽墨水屏主题，分别测试独立页与嵌入设置页。文件校验失败、导入成功、磁盘删除失败、删除成功均在当前页显示，先返回关闭弹窗，再返回退出本页，未把提示留给上页。此为控件验证，未替代真机或桌面原生运行。

### 临时书库往返与兼容样例

本机先运行三阶段离线对照。每次启动真实 SQLite 和生产同步流程，使用内存中的 WebDAV 测试端传递文件与 ETag。平台任务另在 Android 模拟器发送、Windows 接收并改动、Android 恢复离线原库并接收。桌面端收不到首端的离线修改。只有自制样例会作为测试附件交接。

1. 原创两章 EPUB《夜航》从第一章 25% 续读到第二章 75%。一条想法在两端离线并发修改，另有电脑回复。回传后保留两份正文，检查回复父子关系，再同步两遍核对无重复、无遗留冲突、清单与同步内容一致。
2. 原生 PDF 第二页从 90° 转到 270°，保留 ALPHA 文本标注并增加 DELTA 框选区域。PDFium 重新读取实际字形坐标，标注管理器按位置跳转并命中对应词。漫画自然序 1、2、10，从 2.png 页内 25% 到 10.png 页内 62.5%，按实际图像像素确认原页。三种原书比对远端字节与本机校验值。
3. 同步常规设置和搜索地址，拒绝密钥同步。接收搜索配置时确认未自动启用、初始密钥为空，分别配置本地模拟搜索密钥。每轮验证模拟 AI 密钥和 WebDAV 密码仍属本机，扫描每个远端对象不含测试密钥。断网发生在 Android 本地编辑后，下一台设备不能读到离线改动。Windows 上传清单时另注入一次网络中断，首次保留旧清单，重试后状态更新。
4. `test/fixtures/sync_handoff/README.md`、`books.dart`、`web.html` 可供 Web 继续使用。离线命令增加 `--dart-define=HANDOFF_EXPORT=true` 后导出 `build/sync-handoff/{phone.json,desktop.json,positions.json,file/夜航.epub}`。不导出本地数据库。浏览器按两份实际 Sync v2 快照中的书、续读点和选区分别打开核对。


同一个 Chromium 环境分别触发 Foliate 源码与打包版，核对样书两处进度和想法选区。另跑聚焦、原文跳转、选区、翻页、逐句双语、目录、翻译与朗读的离线样例。浏览器测试与 Android WebView 分开记录。

### 编译前检查记录

已逐项对照 [2.0.13](reading-2.0.13-plan.md)、[2.0.14](reading-2.0.14-plan.md) 和合并收尾范围。78 项及 6 项追加检查无漏号、重复项，O35 与工程项另列。193 个变动文案键的四种语言及参数一致，旧版升级 APK 校验值吻合。复制旧模板后收起及调试包专属振动页按本轮确认执行。

重新生成翻译与 Dart 代码后，完整 Flutter 测试通过 1,564 项，另有两项仅在 Windows 运行（旧缓存迁移、文件占用时移动失败）。本轮修正旧文案断言，并让保存笔记的回归测试使用独立临时书库，排除上一页面遗留状态后重跑全套通过。静态分析无错误，已有两条警告（旧分析插件、第三方 WebDAV 库使用内部接口）和 706 条提示，分析命令因警告返回非零。已核对本机三阶段接续、浏览器样例、模型及长会话离线结果。

平台检查随 GitHub Actions 执行。升级覆盖 2.0.12 直接升级和 2.0.14 原签名安装包。发布前逐项检查本表对应的提交、四个 APK、Windows 安装包和便携包、平台结果与已接受的限制。

### 首次构建后修正与复核

[第 104 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50978251141) 不发布。Android 14 的 AI 对话和写想法在编辑后发送时未命中按钮。触摸日志显示底部提示截获点击。用 360 × 640 的控件测试在旧实现复现，改为编辑器上方的提示后通过，保留原模拟器的实际点击和 Markdown 内容断言。

Windows 的「最近删除」按钮与混合导入重试结果在轮询结束前未显示。相关功能和测试与 2.0.14 相同，同批 92 项在本机连续三次通过。两项都在轮询真实文件或 SQLite 操作，无法仅凭日志认定唯一原因。将这两个测试文件独立串行执行，保留时限、断言和全部 9 个测试文件。本机按调整后的命令依次通过 18 项和 74 项。

再次编译前，逐项对照 78 项和 6 项补查、O35、两项旧入口取舍及工程检查。变更限于 M12 共用输入控件与回归、Windows 测试调度和此处记录。生成本地化及 Dart 代码后，188 套测试通过 1,565 项，仅余同两项 Windows 专用检查。分析结果仍为零错误、上述两条警告及 706 条提示。新提交重新构建两个平台，重做实际输入、跨端接续和升级检查。

## 发布前核对

[第 105 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50986668149) 对应 [5c02fb2c](https://github.com/fcki1984/anx-reader/tree/5c02fb2c76c73d69f5221f6fa07bf7e7a7646b5c)。以该提交复核上表 78 项、6 项补查、O35 及工程检查，每项行为、证据与跑过的测试文件对应。188 套本机测试的 1,565 个通过结果和两项平台限定记录与编译前一致。Windows 上已执行两项平台限定检查。Android 13 首次下载 Kotlin 插件遇到 Maven HTTP 429，原提交补跑通过。10 个任务成功，自动发布任务按计划跳过。

| 范围 | 本轮复核结果 |
|---|---|
| 索引与检索子代理 | 本机真实 BGE 和 E5 测量、12 组追问、自动回退、来源定位及授权检查见上表。Android 14 验证向量导入、PDF 后台查找、全库搜索与立即重开。书内检索仍可能混淆近名，用户可查看实际查找方式、回原文核对或补问。 |
| 输入与服务 | Android 14 的 32 项集成测试通过。AI 对话与写想法均用模拟器输入标题，切源码改写再回到格式视图，立即点发送成功。检查截图和内容断言，两个输入区已清空。Android 与 Windows 均覆盖默认模型与本机凭据边界。错误分类、工具参数、角色、权限、记忆、技能和压缩用前表所列离线服务和本机书库，未发起付费模型请求。 |
| 长会话、工具与交互 | Android Debug、Windows Profile 各 7 项通过。两端各 18 次问答，历史、引用和收起后的回答保留。Android 14 交互卡片取消、追加、不自动发送通过。Windows 带出处会话切换仍有部分帧超过预算，200 轮写入量未减少，详见[两端测量](reading-2.0.15-chat.md)。 |
| 旧入口和设置 | N28 的旧模板在有数据且未复制时提供，复制原文后收起，本地数据仍保留。R43 的测试页入口由 kDebugMode 限定。4 个 APK 的 6 份应用库和 Windows 便携包的应用库均未找到测试页类名和源文件名。调试页和日常振动设置分别由控件测试验证。 |
| Windows 与退出 | Windows 11 组回归合计 527 项，另测原生 SAPI 合成、取消、切换、关窗。原先超时的导入重试和缺文件漫画恢复均通过。A28 核对原生窗口关闭、延迟写入与数据库重开，未自动操作真实 Windows EPUB 页面执行强制退出。 |
| Android 与旧版升级 | Android 13 至 16 模拟器锁屏跨过 128 句、跨章、暂停与继续。Android 14 离线音频两协议分别播放完 26、27 段。17 条签名升级路径含 2.0.12 和 2.0.14 直接升级，保留书架并成功重开。复测 EPUB 脚注与跨书接读、四向 PDF 旋转标注、漫画单页与双页连续切边。 |
| 两端往返 | Android 14 发出快照，Windows 接收并上传变更，Android 恢复离线副本后接收。前述 EPUB 两份想法、父子关系、PDF 旋转与文字位置、漫画原页、凭据隔离、断线和重试均通过。书库为自制样本，跨机交接使用模拟 WebDAV 快照。 |
| 安装文件 | 4 个 APK 的版本、架构、包名、非调试标志及签名证书一致。Windows x64 的 EXE 和 ZIP 未签名。arm64 包和 ZIP 内各 108 个阅读器文件与发布提交一致，两份文件各通过 12 个浏览器样例。发布草稿和公开下载均逐文件核对，见[下载校验](reading-2.0-release.md#2015-下载校验)。 |

[2.0.15 正式版](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.15-5c02fb2) 由用户在实际设备继续体验。下一轮优先收集长会话切换、检索追问和跨端续读反馈。
