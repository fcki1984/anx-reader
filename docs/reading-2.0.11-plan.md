# Anx Reader 2.0.11 开发与验收

## 问题界定

**Gemini 第二轮复审通过，已完成[编译前](#编译前逐项复核)与[发布前复核](#发布前逐项复核)。** 仍为四项朗读、一项摘录、一项长会话测量、一项同步与恢复。用户已确定，勾选同步的服务和模型在各端沿用，摘录也应能跨端认出同一楼。技术方案及验收见第 05、07 项。逐条复审回函另存于本地审查材料。2.0.10 没有新增真机反馈。本轮从 2.0.8 复审、[后续专项](reading-2.0.10-plan.md#范围边界)和[WebDAV 重构排期](roadmap.md#webdav-同步重构排期)中选取，基准为 [2.0.10 正式版 384eaaa6](https://github.com/fcki1984/anx-reader/tree/384eaaa6c66f74c2b666aef5cf24dbd933128294)，版本号 6845。

先处理听书时会跳过正文、旧定时打断新书的问题。试听与换引擎共用同一套播放控制，放在这轮一起核对。沿用现有按钮、菜单、设置和配色。H12 沿用原菜单，同一位置按实际状态显示「存入笔记」「追加到已有笔记」或「查看笔记」。下列行为是本版的验收目标。

## 这轮交付什么

| 项目 | 读者做什么 | 应该发生什么 |
|---|---|---|
| 01 · G10 切章与切句 | 在 EPUB 第二章中间点双箭头或单箭头 | 双箭头从上一章或下一章第一句可朗读正文起播。单箭头只走一句。第二章首句点上一句，回到第一章末句。没有目标章节时不跳回书头，不多走一句。 |
| 02 · G12 定时停止 | 设 20 分钟，收起面板，过 5 分钟再打开 | 显示约 15 分钟。暂停、锁屏、同书切章和试音期间继续倒计时。改成 30 分钟即替换原定时，归零取消。到点只停止这次听书。手动停止、播完、退出书籍或换书后清除。 |
| 03 · G06 设置里试听 | 不开书就试听，或听书时比较另一种音色 | 只读测试框里的文字。试听音色不改已选音色。正在听书时先暂停，试听结束后由读者点播放，从被暂停的句子继续。已暂停的书保持暂停。空白文本不发请求，试听失败也不动正文位置。 |
| 04 · G08 切换朗读服务 | 同一本书里从系统切到在线，再切回来 | 切换后等待手动播放，仍从当前句开始。悬浮按钮、朗读面板和系统媒体控件跟随新服务。旧请求迟到时不能抢播或改变按钮状态。同一本书的定时沿用原截止时间。 |
| 05 · H12 想法摘录 | 把本人或 AI 的一条回复存入笔记，切换界面语言，再打开原回复菜单 | 已存的仍显示「查看笔记」，不会因作者标签变了再追加一次。两条同文回复能分别摘录。换机仍能分清来源，删讨论后独立摘录仍在。 |
| 06 · 200 轮会话 | 在短会话与长会话中做相同操作 | 给出读写和画面响应的对照结果，说明耗时在哪一步，列出值得改和暂时不用改的地方。先测量，不预设要重写存储或聊天界面。 |
| 07 · 同步与恢复 | 手机与电脑都勾选通用设置，在手机换翻译服务。电脑已有对应配置，未开启选文自动翻译 | 电脑手动翻译沿用新服务，选文仍不自动发请求。未参与同步的设备保持原选择。恢复 ZIP 不接管目标机的服务与权限。 |

## 已有证据和验收样例

### 01 至 04 共用的播放规则

[切章](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/reading_page/tts_widget.dart#L194)、[试听](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/settings_page/narrate.dart#L64)和[切换服务](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_handler.dart#L48)目前都可能调用停止。若每次停止都清计时，再正确的倒计时也会被切章取消。四项需连起来验。

| 读者动作 | 正文与定时的期望结果 |
|---|---|
| 面板收起、锁屏、暂停 | 保留本次听书和原截止时间。以实际在读句为准，预取下一句不改进度。 |
| 点双箭头、单箭头，或系统媒体上一句、下一句 | 有目标才起播。双箭头到相邻可读章节，跳过空章，不绕回。其余只走一句。到边界不丢当前句。内部停旧音频不取消定时。 |
| 试听或切服务 | 正文停在原句，计时继续。试听只播样句。成功、失败或迟到的结果都不自动恢复正文。主动点播放才按当前服务续听。 |
| 到点、手动停止、播完、退出书籍或换书 | 结束这次听书，只清一次定时。到点时仍在合成或换章，迟到的句子不能起播。定时只管正文，独立试听结束也不能唤醒已结束的正文。重新打开同一本书视为新的一次。 |

串联样例用逐句编号的三章 EPUB。第二章中间设定时，切第三章、试听、换服务、锁屏到点，再重开同一本书。先让旧请求晚于新请求完成，再单测退出后重开同一本书，触发旧定时回调，核对实际交给播放器的片段、当前高亮、媒体状态和剩余时间。模拟器可检查片段与状态，实体设备听感单列。

<a id="tts-cases"></a>
#### 需要打断和重开的四个对照

1. **只展开面板。** [面板初始化](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/reading_page/tts_widget.dart#L32)在未播放时会在初始化后调用播放。首次主动点「朗读」可以直接起播。暂停、试听、换服务、定时到点后，单纯展开面板、重建组件或初始化迟到都不启动正文、不重置句位或重设计时。点一次播放才续听。核对未开始时没有第二次合成请求。
2. **上一页退出，新书已经开始。** [PDF 退出](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/book_player/pdf/pdf_reading_page.dart#L445)异步收尾。[停止处理](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_handler.dart#L208)在等待引擎后还会清理阅读状态。分别让停止请求和清理回调跨过新一次播放，检查 PDF → EPUB、EPUB → PDF、同书立即重开及旧书根本没在读。旧回调只能清自己的播放器、计时、句位、焦点和高亮。新书的声音、按钮和新定时不变。复核 [EPUB 退出](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/reading_page.dart#L327)。[PDF 面板](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/book_player/pdf/pdf_bottom_panels.dart#L519)跟随统一播放控制器，换引擎后无需重开。本版不给 PDF 新增定时面板，PDF 翻页队列另在 2.0.16 验收。
3. **两次「好的」都要听见。** [在线缓冲](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/online_tts.dart#L202)优先用 CFI 标识位置，缺失时退到正文哈希。离线对照中，两个不同 CFI 对应两个键，无 CFI 仅一个。先记录系统、在线、EPUB 和 PDF 实际交付的位置，再用合成输入覆盖缺位置分支。连续、隔段、跨批各放两个同文短句，应按出现顺序各播一次。同一位置被重叠预取只播一次，主动回退后应能重读。长章记录已出队标识的数量，避免越读越多。仅键相同不能证明实际书籍已经漏读。
4. **归还音频焦点。** [处理器](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_handler.dart#L124)与[在线播放器](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/online_tts.dart#L177)分开查。正常结束、手动停止、定时、退出、最后一次合成失败及独立试听结束，都检查没有后继播放时是否归还焦点。切句、换服务、旧请求迟到时不得撤销新播放的焦点。模拟记录申请与释放次序，Android 核对媒体状态和系统焦点持有者。只看到按钮暂停不能判通过。

### 01　切一次章节，只移动一次

[阅读面板](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/reading_page/tts_widget.dart#L194)先换章，再调用上一句或下一句。[阅读引擎](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/assets/foliate-js/src/book.js#L2071)换章时已经取出首句。用 2.0.10 的 arm64 APK 中的源码和打包脚本在 Chromium 分别运行，三章各含三段，每段一句。按面板顺序调用，两个版本结果相同。

| 操作 | 切章已返回 | 紧接着再移动一句的结果 | 期望第一句 |
|---|---|---|---|
| 第一章点下一章 | 第二章第 1 句 | 第二章第 2 句 | 第二章第 1 句 |
| 第三章点上一章 | 第二章第 1 句 | 第一章第 3 句 | 第二章第 1 句 |

此对照测到了正文游标。开发时还要核对系统和在线引擎实际拿到的文本、高亮和后续句序。覆盖空章、首尾边界、连续切换、停播后迟到的结果。在同一本书里切章不应取消定时，保留跨页读完一句再翻页的行为。

### 02　定时跟随本次听书

[现有计时器](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/reading_page/tts_widget.dart#L246)属于面板，每 5 秒递减。旧面板关闭后仍可能发出停止指令，新面板却从零显示。建议按一个截止时间计算剩余时长。

用可控时钟验证收起、重开、改时、暂停、取消、到点和切书。甲设 10 分钟，2 分钟后退出并听乙，经过甲的截止时间乙仍播放。另在 Android 模拟器检查后台到点和回前台的显示。沿用现有 0 至 60 分钟，不新增系统闹钟或重启后恢复。

### 03　试听不推进正文

[试听入口](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/settings_page/narrate.dart#L48)先停止当前引擎。在线无音色参数的分支调用[从正文起播](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/online_tts.dart#L589)，但 [OpenAI 兼容服务会返回默认音色](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/openai_tts_backend.dart#L271)。不能据此认定当前所有服务都读错。重点检查试听是否打断听书、覆盖音色或让旧请求迟到出声。

测试主按钮和音色行，覆盖默认音色、指定音色、无可用音色、连续试听和失败。试听请求只发送测试句，核对试听前后正在读的句子、已选音色和续播文本。沿用划词发音的独立用途。

### 04　播放控件跟随新服务

[播放状态](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_handler.dart#L254)来自当前引擎，[切换时会更换引擎](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_factory.dart#L29)。需先复现控件仍监听旧对象的条件，不能把这种风险写成每次必现。

在播放、暂停和等待合成三种状态切换。关闭设置后不靠退出书籍恢复操作，点一次播放、暂停和停止分别生效。系统与在线往返、在线服务之间切换均核对。检查 EPUB 悬浮按钮和面板，回归共用播放服务的 PDF。沿用 Android 后台及锁屏测试。兼容接口使用本机模拟响应，不调用私人服务。

<a id="excerpt-source"></a>
### 05　摘录跟随原发言，换语言、换设备仍能认出来

**用户选择跨端一致。** 同一处先后发两条「我同意」，只存第二条。电脑同步后，第一条仍可存入，第二条显示「查看笔记」。再存第一条，手机同步后能分别查看两条。切换简中、英文、繁中或重启不追加副本。楼层排序改变也不能串楼。

**现状。** [回复有独立标识](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/models/book_note.dart#L75)，[菜单和追加逻辑](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/book_notes/thought_sheet.dart#L486)都按本地化后的作者及整段文字查重。[同一处批注](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/dao/book_note.dart#L208)能容纳手写内容和多条摘录。[现有出处](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/models/book_note.dart#L5)只表示一处原文，不能占用它记录多楼来源。

**采用可选的来源列表。** 在普通笔记本机记录上加可空的来源字段，随 [Sync v2 笔记](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/sync_v2_models.dart#L255)可选字段 `excerptSources`、[快照读写](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/sqlite_snapshot_codec.dart#L779)及新版书库备份一起保存。正文仍为可直接阅读的 `reader_note`。每条来源记录书籍版本与位置、发言 UUID、保存时的原发言内容指纹，以及对应摘录片段在该版笔记中的范围和校验值。作者翻译、显示楼号、本机行号均不参与判重。旧字段 `reference_json` 和笔记导出格式保留。来源只存识别所需信息，不复制被删除的整段讨论。

- 追加文字和来源同一事务提交。读取、编辑、删除、冲突合并、快照复制、增量比较及摘要校验都要携带对应版本的来源。只变来源也能同步。不能将甲的来源贴到乙改过的文字上。手改后能核对的片段保留关联，不确定的保留文字，不自动覆盖或强行认领。
- 同一发言同一内容两端离线分别摘录，合并后只留一份。不同 UUID 即使文字相同也各保留。两端分别向同一批注追加时保留双方和手写内容。若正文同时被改写且无法安全合并，沿用冲突核对，选定后各端一致。删原讨论保留独立摘录，删摘录不能被旧来源单独复活。原发言编辑后旧摘录不动，主动存新版才追加。
- **同文并发要单测。** 在 2.0.10 的 [`ThoughtVersions`](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/thought_versions.dart#L19) 中，两个端各写一次相同正文会留下两个版本，`pending` 仍为假。新来源随各自正文版本保存，不能只比较显示文字，也不能跟随[样式赢家](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/sync_v2_merger.dart#L337)。甲离线只摘第一楼，乙只摘第二楼，正文碰巧完全相同，合并后两楼都在且各一条。交换设备读取顺序、重启及第三端重放都得到相同结果。对照两端摘同一楼但作者标签语言不同，结果只保留一条。对并发纯追加按共同底稿和来源去重，以稳定次序追加，无法验证底稿就保留两个版本待核对。
- 两个新版端使用不同数据库行号，加第三套临时书库晚加入，覆盖双向同步、断网重试、重启、已有缓存、新版 ZIP 恢复、划线变更和同名异版书。新字段要能从旧库无损升级。混用旧端指分别安装、通过 Sync v2 交换数据，不承诺旧程序可以直接打开升级后的数据库。核对各楼菜单、实际文本、来源数、再次同步零追加。旧端能读正文。旧端回写遗漏来源时，原有新版副本仅在笔记版本与片段可核实时保留关联。
- 旧批注、旧 ZIP 或仅剩旧端转存的副本若缺来源，兼容旧作者标签、实际空行和字面 `\n\n`。只有唯一匹配才认领。无法区分的同文发言只展示已有文字，不批量合并、删改或给两楼都标作已存。新格式不能找回从未记录的身份。混用旧端的实测缺口在编译前、发布前分列。

<a id="chat-measurement"></a>
### 06　长会话给出可复查的测量结果

[已有用例](../test/widgets/conversation_drawer_test.dart#L724)覆盖 200 轮简短问答、草稿、滚动位置和旧消息重建。它没有测出[保存历史](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/ai/ai_history.dart#L640)或[流式写入](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/providers/ai_chat.dart#L353)的实际耗时。

以一问一答为一轮。固定窗口、消息长度和输出节奏，比较 10 轮与 200 轮，分别用纯文字、带同样大小和数量的自制图片、含 Markdown 和工具结果及引用的三组会话。分别记录打开、切换、流式追加、退出后重开时的读写次数、写入量、耗时、旧消息重建次数。分开看时间线编码、历史写入、孤立图片扫描、图片解码和帧耗时。记录运行环境、样本数和可采集的帧耗时分布，区分模拟器调试数据和实体手机体验。

保存自编对话样本、图片尺寸、固定输出脚本和测量方法，短长两组用相同的末轮操作。首次冷开单列，重复操作记录耗时中位数、最慢样本及帧耗时分布，附样本量和运行模式。先在本机用模拟流测读写和组件重建，构建后在 Android 模拟器补界面数据。若环境只能测到逻辑耗时，明确缺失项。2.0.17 用相同样本复测，按实测最慢环节决定改法。

**测量口径。** [输出保存](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/providers/ai_chat.dart#L354)区分首次写入、后续有新内容且达到约两秒间隔的检查点、主动保存和最终写入。固定一段跨多个间隔的输出，另做等时静置对照，按时间对齐增量、写入和[会话顶层构建](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/ai/ai_chat_stream.dart#L1321)。分别记顶层 `build`、可见消息与旧消息重建、[取图片字节](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/ai/ai_chat_stream.dart#L1600)、[实际 base64 解码](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/utils/ai_reasoning_parser.dart#L273)、解码字节量和图片缓存命中。函数调用、解码和帧阻塞分别计数，不预判每次保存都重建整页。

调试版和模拟器可验证操作、读写和计数。帧耗时用支持 Profile 的环境实测，给出平台、刷新率、构建与栅格耗时分布及超预算帧。Windows 结果单列，不能推断 Android 真机是否流畅。缺平台数据时按缺项提交，不拿调试帧率作性能结论。

中途收起仍继续生成，重开可见末次输出，切换不串草稿、位置和引用。若复现丢消息、串会话或无法继续使用，先提出修复范围再决定发布。仅发现性能差异时，给出后续建议和对照数据。这项不承诺具体提速幅度。

<a id="webdav-local-settings"></a>

### 07　勾选的设置各端一致，备份恢复不代替同步授权

**用户决定。** 选择同步就应得到一致的服务和模型，允许不想同步的设备关闭相应选项。正常变更自动沿用，不每次询问，不为每个模型另设开关。先验证 Android 和 Windows，再用第三套独立书库检查新设备晚加入的情况。实际 Web 客户端按 2.1.x 排期验收。

#### 07a　保留本机权限和设备参数

[现行通用设置](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/sync_optional_modules.dart#L38)包含 `aiEnabledTools`、`enabledAiTools`、`ttsVolume`。收发都排除这三个字段，不猜测和批量重置旧值。保留本机的会话联网、工具限制、系统音色、场景启用、自动调用与上传许可。两端分别开、关，交换方向，再让旧版回写，覆盖已有缓存和断网重试。以普通语言偏好作可同步对照。区别权限清单发生变化和真的调用过工具。

#### 07b　哪些选择跟随同步

| 选项 | 2.0.11 的范围和期望 |
|---|---|
| 已开启的通用设置 | 沿用 `translateService`、`fullTextTranslateService`、`selectedAiService`、`ttsService` 和已支持的 `aiRoute_chat`、`aiRoute_inline`、`aiRoute_translate`、`aiRoute_ocr`、`aiRoute_title`。翻译目标语言、已支持的 `aiEffort_*` 仍可同步。当前服务、服务默认模型和场景模型的选择跟随已授权的更改。每家服务的默认模型编号单独同步，保留本机服务地址、协议、模型清单和凭据。关闭时不收不发，保留最后一次选择。 |
| 旧值与本机行为 | 原通用组中的 `aiTranslateProviderId`、`aiVisionProviderId` 用于兼容旧选择，明确的新路由和重置优先。`aiTranslateServiceId`、`aiVisionServiceId` 只在旧清单中转交，不增加新的读取路径。[场景读取](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/ai/ai_routing.dart#L28)中 `localChatScene.followUpRoute` 目前仅本机，后续随 AI 工作偏好核对。退休或未知的 `aiRoute_*` 不自动加入。旧 `isSystemTts`、`onlineTtsService` 只兼容本机读取。`autoTranslateSelection`、`bookTranslationModes` 及旧 `translationMode` 不随通用设置开启另一端的自动请求。 |
| 服务资料和密钥 | 现有 AI 与翻译连接资料按既有通用及密钥授权收发，服务选择不等于拷贝凭据。另设的朗读与搜索服务组、配套密钥选项在 2.0.13 接管相应字段，翻译与 AI 偏好在 2.0.14 分组。新组关闭后旧通道不能绕过。本版沿用既有资料保护与字段合并，不承诺已经解决配置冲突。2.0.13、2.0.14 扩组时，真正冲突的服务资料才保留双方供选，正常修改不逐次弹窗。 |

**拿请求去向验收。** 以两个本地模拟地址和假密钥代替真实服务。甲把 A 改为 B。乙已同步且 B 配置齐备，下一次手动翻译、AI 提问和已经获准的选文自动翻译应走 B。分别检查 [EPUB 选文](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/widgets/context_menu/context_menu.dart#L74)、[PDF 选文](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/book_player/pdf/pdf_context_menu.dart#L207)、[非 AI 全文翻译及 AI 续译](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/translate/epub_translation.dart#L127)。本机原来关闭的保持关闭，AI 全文续译仍要匹配本机原先授权的书和翻译配置。换模型后不能自动沿用旧许可。非 AI 全文翻译覆盖已开启和未开启两种状态，检查下一次取译文时的实际目标。同步本身不试调模型，进行中的朗读或流式回答不被换到另一服务。未参与该组的丙仍用 A。重启、重试、旧端回写后重复核对。

**实际引擎也要一致。** [朗读工厂](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/tts/tts_factory.dart#L19)会复用当前对象，且设置值相同会直接返回。先在乙用系统朗读，播放中从甲同步切到在线。当前听书不被打断，下次新开听书要核对实际服务、声音请求、控件与保存值。反向和在线换在线也要测，不允许靠重启应用生效。读者主动切换则仍按 04 暂停。明确指定模型与「跟随默认」分别测试，前者核实实际请求的模型 ID，后者核实是否恢复继承。若两端同 ID 服务的默认模型不同，须记录实际差异及其配置归属，不能把服务 ID 一致当成模型已一致。缺项按当版验收约定处理。

另测 B 凭据缺失、服务已删除、同名不同地址、同 ID 不同协议、显式恢复默认与第一次收到服务清单。同步的选择可显示待配置，不能误用 A 的密钥、任意第一家或已移除服务。[首次服务合并](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/provider_settings_sync.dart#L106)和 [DeepL 配置](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/translate/deepl.dart#L46)都要检查实际地址。现版已有翻译配置时会[跳过同键](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/sync/v2/sync_optional_modules.dart#L750)，空配置首次补入时即使服务名没变也可能改变实际目的地。对照[现有路由同步测试](../test/service/sync_settings_prefs_test.dart#L103)，补齐实际收发、显式重置、本地缺服务及关闭后的回写。

<a id="zip-cases"></a>
#### 07c　ZIP 的导出和恢复都检查

本地书库备份使用 [`anx_shared_prefs.json`](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/page/settings_page/sync.dart#L42)。[导出和导入](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/config/shared_preference_provider.dart#L210)要用同一份 ZIP 专属过滤规则，不改 WebDAV 正常同步的选择。用新版导出和合成旧包分别核对下列各组。

| 不随 ZIP 迁移的内容 | 验收字段与反例 |
|---|---|
| 连接、代理、设备 | 已有账号、证书、目录、连接与凭据过滤保持有效，补旧 `aiProvidersV1*`。`httpProxyEnabled`、`httpProxyHost`、`httpProxyPort`、`httpProxyTestUrl`、`windowInfo`、`lastServerPort`、`lastUploadBookDate`、`lastUploadBookEtag`、`developerOptionsEnabled`。电脑本地代理不能变成手机代理。 |
| 服务及自动调用 | 07a 的本机项、07b 的服务及模型指针和自动开关、`isSystemTts`、`onlineTtsService`、`ttsVoiceModel_*`（含在线音色）、`selectedSearchEngineId`、`bookTranslationModes`、`translationMode`。只保留能确认仍属同一版本书的本机自动翻译状态，旧行号被新书复用不能触发请求。 |
| 同步和执行授权 | `webdavStatus`、`syncProtocol`、`autoSync`、`onlySyncWhenWifi`、`syncV2Enabled`、`syncCalibreBridgeEnabled`、`syncGeneralSettings`、`syncAppearanceSettings`、`syncAiHistory`、`syncAiApiKeys`、`enableJsForEpub` 及现有本机范围。两种方向均测，恢复不新增也不撤销目标机原有决定。 |

检查导出文件、恢复后本地值、首次开书、首次同步的实际去向和发送字段。掺入含非字符串的 `stringList`，整条坏值跳过且原值不变，后面的合法偏好仍恢复，提示跳过项而不写入原值到日志。书籍、普通笔记、摘录来源与可迁移偏好正常恢复。[MinerU 配置](https://github.com/fcki1984/anx-reader/blob/384eaaa6c66f74c2b666aef5cf24dbd933128294/lib/service/pdf_ocr/ocr_store.dart#L94)在应用支持目录，核对压缩包不含该文件，未发现其已经外传。完整重试与回滚仍在 2.0.12 核对。

## 本轮边界与发布

- 本轮同步和备份覆盖第 05 项的可选来源和第 07 项的设置边界。同步中心、服务与密钥、六组偏好和单书设置见[后续分版](roadmap.md#webdav-同步重构排期)。收尾计划将 A27 释放副本与跨端删除排到 2.0.12，H11 整串撤销和 F29 缓存直达排到 2.0.13，M37 置顶和归档保护排到 2.0.14。本轮保留独立摘录和现有删除方式。
- Windows 原生朗读句柄与关窗回调、EPUB 分页布局耗时、ONNX 冷启动和峰值内存分别建议在 2.0.13、2.0.15、2.0.17 实测。切换引擎的功能测试不能据此证明原生资源已全部释放。2.1.x 的 Web 阅读端方向不变。
- 收尾计划第二稿已经 Gemini 复审通过，各版依序核对实施结果。涉及布局或配色先出图。编译前按 01 至 07 分项记录对照和缺口。发布前按同一提交复核结果、从 2.0.10 覆盖升级、Android 模拟器、Windows 检查、签名与 6 个安装文件。未达标项按[项目验收约定](roadmap.md#编译前与发布前的计划验收)交由用户决定。实体手机听音与使用反馈另列。

## 编译前逐项复核

基于 2.0.10 正式版 `384eaaa6` 和本轮工作区。下表区分已执行的离线检查与还需构建后核对的项目。测试材料为临时书库、自编文字、模拟语音和本地接口，未调用付费模型。

| 项目 | 实际结果及依据 | 尚需核对 |
|---|---|---|
| 01 切章切句 | [播放测试](../test/service/narration_session_test.dart)和[EPUB 样例](../test/epub_narration_test.html)覆盖单双箭头、章节首尾和连续 110 句同文。无目标时停在原句，保留定时。Chromium 分别加载源码与打包脚本通过。 | Android WebView 和系统控件。 |
| 02 定时 | 计时测试中 20 分钟经过 5 分钟再打开显示 15 分钟。换时长、归零、暂停、试听、换书及迟到回调均按当前听书任务处理。 | [模拟器锁屏、计时及音频焦点](../scripts/android_smoke_test.sh)。 |
| 03 试听 | 设置页和音色行只读测试内容。试听时暂停正文，结束后手动继续。空文本、请求失败及试听中定时到期均不推进正文或自行续播。 | 系统媒体状态与真机听感分开核对。 |
| 04 换服务 | 系统、在线服务之间往返，EPUB、PDF 和媒体按键走同一播放控制。旧回调不抢播，手动切换保留本书定时，同步到来的新选择下次听书生效。01 至 04 共 42 项专项检查，另有 18 项旧回归通过。 | [Android 播放回归](../integration_test/tts_playback.dart)。Windows 原生资源释放按原分版在 2.0.13 实测。 |
| 05 摘录 | [跨库回归](../test/service/sync_excerpt_cases.dart)9 项通过。[菜单](../test/support/excerpt_menu.dart)切换英文、简中、繁中仍指向原回复。同文不同楼分别保存，同楼异语保留一条。旧记录缺来源且同文时保留正文，不猜楼层。已核对原有出处、纯追加合并、手改、改样式与第三端晚加入。 | 下列新旧版本互通范围。 |
| 06 长会话 | [18 次测量记录与复现办法](reading-2.0.11-chat.md)。10 轮与 200 轮各三组，各重复三次。收起再打开能看到末次输出，未串草稿和引用。带引用的同一段输出，累计写入约 45 KB 和 805 KB。优先查完整历史重复写入。 | 本机 Debug 数据只支持判断写入量和行为。待测 Windows Profile 与 Android 模拟器，不能推断实体手机流畅度。 |
| 07a 本机权限 | [同步偏好回归](../test/service/sync_settings_prefs_test.dart)检查工具许可、音量和本机开关，覆盖关停、重试、旧端回写与已有缓存。语言偏好作同步对照。 | [设备偏好回归](../integration_test/provider_settings.dart)。 |
| 07b 服务和模型 | [本地请求记录](../test/service/sync_service_destinations_test.dart)核对 A 切 B、旧流继续在 A、未同步端不变，缺密钥、协议不符、未知服务不借用其他配置。指定场景模型时两端均请求 `pinned`。切回「跟随默认」后均请求 `default-B`。 | Android 第三端缺模型后补配。 |
| 07c ZIP | [偏好过滤](../test/service/library_backup_preferences_test.dart)和[整库恢复](../test/service/library_backup_restore_test.dart)共 10 项通过。服务列表、凭据、权限、设备参数不会从备份带入。目标机单书翻译仅按唯一书籍指纹重连，行号相同的另一本书不会继承。格式错误的字符串列表跳过，后续设置仍恢复。 | Windows 文件占用用例及覆盖升级。 |

### 已确认的补充要求与构建后复核

- **07b 默认模型。** 原先甲请求 `default-B`，乙请求 `desktop`。用户决定本版修正。开启通用设置同步后，按服务 ID 同步默认模型编号。两端保留自己的地址与密钥。新用例修正前失败，修正后甲乙均请求 `default-B`。乙缺少该模型时不发请求，服务页显示缺失的模型编号和配置提示。补入模型后即可用，另选默认模型也可同步回甲。切换模型后 AI 续译需在本机重新授权。10 个测试文件 79 项通过，第三端样例在本机 Flutter 环境回归通过。
- **已确认的编译范围。** 用户接受下面第 05、06 项的验证范围，修正通过后进入 Android 和 Windows 构建。模拟器操作、升级与 Windows Profile 在构建后复核，实体机使用感受在发布后由用户验证。
- **05 新旧版范围。** 使用 2.0.10 原版 Sync v2 引擎及独立 SQLite 库往返。新版两个来源，旧端读正文、只改颜色后回传仍为两个来源。旧端手动改写正文后失效关联清零，文字保留。尚未用两套实际安装包连真实 WebDAV 复测。覆盖升级单独检验，不替代互通。
- **06 平台范围。** Android 模拟器可做调试模式操作与计数，无法代表实体机 Profile 帧耗时。建议 Windows 在构建时测 Profile，Android 真机继续由用户反馈。
- 已运行本地化和代码生成。全套 Flutter 离线回归 962 项通过，1 项 Windows 专用检查跳过。菜单与偏好共用样例集 19 项通过，补入默认模型后再次单跑接收端用例通过。`flutter analyze --no-fatal-infos` 报 0 个错误、2 个基线警告、648 条提示，返回码 1。警告来自旧分析插件和随附 WebDAV 客户端对内部接口的使用。
- 构建和发布分别核对。Android 升级样本使用 2.0.10 正式附件，已核验 SHA-256。编译前无超出已接受范围的缺口。构建后的结果在发布前单列。

### 更正测试窗口后再构建

[第 95 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50614839235)没有发布。01 至 04 的模拟播放与锁屏、05 的三种语言菜单、07 的服务及权限、13 条覆盖升级均有通过记录。第一次 Android 会话编辑后发送，已显示正确标题，但输入框残留一个 C。同提交重跑原检查，包含会话与想法 Markdown 的 32 项集成测试通过。本机模拟发送后输入法再次回写可以得到相同现象，无法从首次日志判断设备是否确有回写。不改清空草稿的逻辑，不延时清空，不删除原断言。重新构建再跑原路径。

06 的 Windows Profile 已测到六组共 18 次。模拟器第二次运行在首组退出后报告无障碍根节点不可见，不能把数据齐全当作通过。固定窗口在该设备上下各留约 13.2 像素，恰与异常边界吻合，但还不能断定唯一原因。只改测量程序，Android 采用设备实际窗口，桌面测量后恢复窗口，卸载时等待画面稳定。保留无障碍检查和所有会话断言。本机用相同的 1080 × 2337 窗口、像素比 2.625 做六组对照，各一次通过，未模拟 Android 输入法与系统服务。

再次编译前逐项复核。应用、阅读引擎、同步格式和打包流程与 `bd0e37df` 一致。01 切章、02 定时、03 试听、04 切服务继续采用上表的播放和阅读引擎回归。05 沿用跨库及新旧版往返结果。06 改动后的桌面六组各三次完整问答和报告校验通过，测量文件分析没有错误和警告。07a 权限、07b 默认模型与场景、07c ZIP 恢复沿用同一应用代码的检查。无新增产品取舍。重新从同一提交构建两端、跑原集成测试、升级和两端测量，再核对安装文件及之前两次失败的项目。用户已接受的验证范围不变。

## 发布前逐项复核

候选 [2cf497bb](https://github.com/fcki1984/anx-reader/tree/2cf497bbaa086339623ff765a718aff7971aceb3) 与[第 96 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50623176609)相同，版本 2.0.11（6847）。与上次构建相比仅改动测试窗口和文档。应用代码继续采用编译前 962 项通过结果。对本次提交再跑朗读、Markdown、聊天、摘录、备份、同步和模型选择共 135 项，全部通过。Windows 六批回归 197 项通过，计数包含与本机重叠的用例。Android API 34 模拟器 32 项集成测试全部通过。长会话另列。

| 项目 | 本次核对结果 |
| --- | --- |
| 01 切章和切句 | 从此次 x86_64 APK 和 Windows ZIP 分别提取阅读脚本，在 Chromium 中验证每套源码和打包脚本。跨章从相邻章节首句开始，不再多走一句。Android WebView 也通过朗读样例。相同文本跨批次、无目标时停在原句由本机播放测试覆盖。 |
| 02 定时 | 本机可控时钟核对暂停、重开、归零和新书不被旧定时打断。模拟器回到桌面、锁屏、到期停止和释放音频焦点通过。 |
| 03 试听 | 设置页与单个音色行沿用编译前的播放回归，正常、失败和超时都没有推进正文。试听后须手动继续。模拟器核对媒体状态，未判断真实音色。 |
| 04 换服务 | 本机复测切换引擎、迟到回调和原句恢复。模拟器分别以离线音频测试 `audio/speech` 和 `chat/completions`，后台各完成 28、27 段。暂停没有前进，恢复只播一次，启动失败不请求语音。 |
| 05 想法摘录 | 9 项跨库复测通过。Android 实测英文、简中、繁中切换，原回复不重复加入，两条同文回复可分别定位。Windows 同步与恢复回归通过。与 2.0.10 的兼容性依照已确认的独立数据库和旧版代码往返范围。 |
| 06 长会话 | [Android Debug 和 Windows Profile 对照](reading-2.0.11-chat.md#两端复测)各完成 18 次问答，切换、收起后完成、重开和引用核对全部通过。切换动画超出一帧预算与长历史写入量分别记录，后续优化在 2.0.17 复测。 |
| 07a 权限与音量 | 重新核对关停、重试、旧端回写和本机授权，工具、自动调用及设备音量不会由通用同步开启或覆盖。 |
| 07b 服务与默认模型 | 模拟服务请求验证旧回复继续在 A，后续请求与后加入设备选 B。默认模型与五个已支持的场景按设置同步。模拟器确认第三端缺模型时无法选出错误的替代服务，补配后共用默认选择，沿用自己的地址和凭据。缺模型时的提示由服务页回归核对。长期指定主设备另排 2.0.12。 |
| 07c ZIP 恢复 | 本机与 Windows 复测导出、恢复、同书识别和错误偏好跳过。Windows 文件占用导致改名失败时保留原书库。 |

**两次失败的复查。** 第 95 次首次运行的 Markdown 残留在同提交复跑和第 96 次均未重现。提交后输入框为空的检查始终保留，另查看本次会话和想法发送后截图，两个输入区均已清空。首次原因仍不确定，真机如有残留需按输入法和操作时序再查。长会话复测改用实际模拟器窗口，六组处理和退出均通过，无障碍断言保持开启。

**发布文件。** 正式签名 APK 全新安装及 13 条升级路径通过，含 2.0.10（6845）覆盖至 6847、2.0.0 至 2.0.9、1.19.5 和 reading.16。核对书架保存及重启。4 个 APK 的包名、证书、版本、原生库架构一致。Windows 安装包沿用 AppID，便携版主程序、Flutter、PDFium 与 ONNX 为 x64，Windows 文件未签名。六份文件的 SHA-256 见[下载校验](reading-2.0-release.md#2011-下载校验)。

**已接受的验证范围。** 新旧版未用两套安装包连接真实 WebDAV。Android 模拟器仅测操作、计数、播放状态和本机模拟音频，实体手机性能与听感由读者升级后验证。原计划、后续默认模型决定和本次两项复查均已核对，无新增未通过项。

**公开后复核。** [2.0.11 正式版](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.11-2cf497b)指向本次核对的提交，已设为最新正式版。四个 APK 及 Windows EXE、ZIP 均可从公开链接下载，文件长度与 SHA-256 全部匹配。
