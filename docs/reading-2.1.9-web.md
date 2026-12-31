# Web 与 Anx Cloud 2.1.9 开发核对

## 问题界定

本轮基于 [2.1.8](reading-2.1.8-web.md) 的使用反馈。读者可以发出问题后继续阅读，回来时看到回答、已取得的材料和失败原因。模型选择、记忆、检索与写入权限各自按云库已保存的选择生效。当前范围是 Web 与云服务。Android、Windows 和独立同步库沿用[路线](roadmap.md)的阶段安排。

## 逐项核对

| 范围 | 读者实际能做什么 | 关键验证入口 |
| --- | --- | --- |
| 1　失败与重试 | 普通工具出错时继续处理可独立执行的项，把每项结果交还模型。缺少实时来源时说明无法核实。整批超过剩余调用次数时不执行该批，保留已经查到的内容并请求总结。区分「重新回答」和「重新搜索／重查失败项」，后者只重放原来可重试的只读参数，重新核对目标与权限。 | [协议与超限](../server/test/tool_recovery_test.dart) · [真实路由与模拟服务](../server/test/search_turn_test.dart) · [回执](../server/test/tool_receipts_test.dart) |
| 2　工具与联网 | 工具过程分清已授权、实际执行、零命中、失败、未执行和待确认。搜索设置可主动用固定词 EPUB 测试当前配置。错误区分搜索服务、检索子代理和主模型，可展开查看处理过的原因及排查编号。8 类修改在确认时复核授权和数据版本，取消不执行，确认不可重复写入。 | [联网设置](../web_client/src/__tests__/search-probe.test.tsx) · [只读查询](../server/test/library_tools_test.dart) · [修改提议](../server/test/proposal_permissions_test.dart) · [检索权限](../server/test/reading_agents_test.dart) |
| 3　后台回答 | 书内、书外对话与想法中的 @AI 提交后由服务器接手。收起可继续阅读，完成或失败有标记，回到原问题、分支或楼层。已接手的任务断连后继续，明确停止保留已有回答。没有收到确认时按提交编号查询，避免重复请求。重启后展示中断和已保存进度。旧版只有问题的记录允许手动重新回答。 | [服务端生命周期](../server/test/ai_turns_test.dart) · [想法](../server/test/thought_stream_test.dart) · [重进和已读](../web_client/src/__tests__/ai-turns.test.tsx) · [浏览器](../scripts/cloud_browser_background_reply.mjs) |
| 4　聚合供应商 | 多家独立配置、启停和测试。选单按供应商分组，默认显示原模型名。填入前缀 task，显示 task-gpt-6-luna，向服务仍发送 gpt-6-luna。停用、地址或协议改变后要求重新选择。 | [路由与同名模型](../server/test/provider_catalog_test.dart) · [各场景选单](../web_client/src/__tests__/optional-models.test.tsx) · [供应商设置](../scripts/cloud_browser_service_forms.mjs) |
| 5　想法与批注 | 在 AI 设置中保存 @AI 常用的书内搜索、搜索笔记和阅读技能。邀请时可以只改本次，受已有授权约束。普通想法不调用模型。 | [设置](../web_client/src/__tests__/cloud-ai-settings.test.tsx) · [邀请与回复](../web_client/src/__tests__/thought-stream.test.tsx) |
| 6　聚焦与并排 | 单行按文字宽度居中，多行整块居中并对齐行首，超长段落从头阅读。参考书的选文菜单留在对应书页，主书可读、可滚动、可选字。选文后第一次点空白只收起，批注不串书。 | [聚焦样例](../test/epub_focus_test.html) · [并排选文](../scripts/cloud_browser_epub_reference.mjs) |
| 7　会话与记忆 | 新会话读取一次默认模型，之后手选立即保存到当前会话。没有「跟随默认」或「恢复默认」模型项。开启记忆后按稳定顺序完整附带当前云库的生效条目，可预览并查看实际发送条数。会话列表改为双气泡，突出本书和临时范围，小字号追问逐条排列，点击追加到草稿。 | [换设备与默认值](../scripts/cloud_browser_model_history.mjs) · [会话草稿](../web_client/src/__tests__/chat-drafts.test.tsx) · [记忆与压缩](../server/test/personal_memory_test.dart) · [预览](../web_client/src/__tests__/memory-preview.test.tsx) |
| 8　PDF | 原生和 OCR 文字层悬停不整行着色，单击正文不弹工具。拖选、长按、搜索命中、链接和批注保留。双页滚轮及超出窗口的单页滚轮只做页内滚动，双页可点侧边、底栏或按方向键。完整可见的单页仍可用滚轮翻页。配置或加载异常时在原处显示相应操作。 | [布局、选区和导航](../scripts/cloud_browser_pdf_layout.mjs) · [已有结果重试](../web_client/src/__tests__/pdf-review.test.ts) |
| 9　漫画和书架 | 漫画按原图页旋转、复原，可指定双页的一侧或确认全书应用。旋转和翻译时暂停定时翻页。单页或手动框选翻译在确认范围、模型和费用后发送，可对照原图。书和漫画卡片显示已有评分和标签，简介在列表显示两行，网格可选。省略号直达详情，移至回收站放底部，保留批量操作与恢复。 | [裁图与授权](../server/test/comic_translation_test.dart) · [版本与定时翻页](../server/test/shared_display_test.dart) · [书架与翻译](../scripts/cloud_browser_comic_shelf.mjs) |

## 使用和数据边界

- 旧版只授权自动提取的用户沿用原授权。首次同意完整附带后，书内、书外和开启记忆的 @AI 会将全部生效记忆发给所选对话供应商。暂停、删除或有冲突的条目不发送。关闭后，后续请求不附带也不自动新增，已保存内容保留。管理记忆另需授权。搜索、检索子代理、追问、翻译、朗读、OCR 不自动继承这份资料。
- 每条生效记忆只注入一次。云库记录首次生效的问题位置，新增条目放在下一问前。改动正文时原位替换，压缩或切换分支时按保留的问题重新定位。超过模型限制会提示整理记忆、缩短材料或改模型。Responses 使用按库和会话隔离的稳定 prompt_cache_key。每轮及各次请求以供应商返回的计数为准，未提供的计数单独标明。
- 聊天任务与提问一起保存。运行中的公开进度定期写入云库，正常结束后正文存入会话或想法。只读失败项重查所需的原参数单独加密。关掉网页前服务器尚未收到的内容无法保证送达。服务意外终止时只能恢复最近一次已写入的进度。旧版从未保存的回答无法还原。
- 工具自检不会为证明可用而直接修改数据、自动联网或调用额外付费服务。漫画译文仅供本次预览，不改原文件，气泡位置不确定时提供编号对照。AI 上色按审阅决定暂缓。
- 开发检查采用合成书库、本机模型与搜索替身、离线检索及浏览器。尚待真实环境观察供应商可用性、模型质量、缓存率、费用与实体设备手感。开发验证不代替编译前和发布前分别核对。
