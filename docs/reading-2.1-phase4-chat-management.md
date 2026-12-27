# 第四阶段 · 网页会话管理

## 问题界定

冻结版 2.0.17 的 `conversation_drawer.dart` 把最近、按标签、按书、置顶和归档作为会话入口。标签以手动列表优先，手动清空后进入未打标签。冻结版清理普通会话会避开置顶、归档和正在回复的会话。它按确认时看到的内容版本清理，单独删除一条会话才向其他设备传递永久删除标记。

网页此前能按关键词搜索和手工编辑，不能直接找出未打标签的对话。只编辑标签也会把原来的生成标题保存成手写标题。现在在[全局 AI 页面](../web_client/src/pages/AiPage.tsx)管理这些内容，书内仍可回到同书会话。

## 操作与保护

| 读者要做的事 | 入口和范围 |
| --- | --- |
| 按标签找对话 | [筛选器](../web_client/src/components/SessionManagement.tsx)列出当前条件下的标签及数量，可与置顶、按书、归档和搜索组合。一个会话可出现在多个标签下，按大小写合并同名标签。手动空列表覆盖历史生成标签。搜索包含可见消息、关联书名及引文章节。 |
| 查看详情、改名、改标签 | 进入对话，点[标题与标签](../web_client/src/components/ConversationDetails.tsx)。显示创建和更新时间、消息与分支数量，有记录时显示模型、附图、本机当前分支的固定引用。只改标签不会把默认标题变成手写标题，反向也一样。打开编辑器之后他端修改同一条对话，会保留本地输入并提示重新核对。 |
| 重置或重新生成 | “恢复默认标题”删除手写覆盖，显示上次生成标题或原有默认标题，不请求模型。“重新生成”会先显示服务、模型、目的地址和摘录范围。确认后只从服务器已存的所选分支首轮提取最多 200 字问题和 240 字公开回答，不附图片、工具、后续问题或单独的引用块。已有手动设置的字段不被替换。两项均手动设置时，需先恢复默认标题。 |
| 复制、导出和重试 | 重新生成回答保留原分支，可切回旧回答再复制或下载当前分支 Markdown。文件含可见正文、标签、可用模型与引文信息、中断和附图标记。和冻结版一样，附图只作标记，不嵌入图片文件和临时下载地址。 |
| 清理或删除 | 清空搜索并选“最近 → 全部标签”，点“清理普通对话”核对数量和跨端影响。置顶、归档、只读和最后一条为用户提问的等待回复记录会保留。其他端正在重新生成或目标已更新时，服务器拒绝整批请求。单条删除另行确认，会连同这条对话的其他分支一起删除。 |

[服务端维护路由](../server/lib/routes/chat_maintenance.dart)复用已登录书库的 ID 和代次保护，标题模型使用确认过的配置版本、服务地址、协议及模型。排队期间、发出请求前和写入前复核会话。批量操作在一笔事务中复核每个 ID、版本和保护状态，再按原生同步格式写入 `ordinaryClears`。确认之后新增的会话不在请求中，已清理版本也不会代替后来修改的版本。网页仍通过原单条删除接口写入删除标记。

## 验证清单

证据相对工作区外 `../anx-reader-2.1-review/evidence/phase34/chat-maintenance/`。本轮以临时库、回环服务与合成数据核对。服务端测试单独覆盖模型等待期间改动、旧模型配置、错误代次、未确认、无效分支、模型返回空标题后重试、批量事务回滚、清理版本和其他设备正在回复。网页对照包含未打标签与同名真实标签、隐藏步骤、引用、中断、附图标记、当前分支和草稿。

- [服务端专项](../server/test/chat_maintenance_test.dart)与 `turn_assistance_test.dart` 共 17 项通过，见 `server.log`。另跑包含异设备停止被拒、发起设备停止、回答中断保留的服务端综合用例 1 项，见 `stop.log`。定向分析见 `analyze.log`。
- [网页专项](../web_client/src/__tests__/session-management.test.ts)与会话、引用、草稿及交互答复共 23 项通过，见 `web.log`，全项目类型检查见 `types.log`。
- `browser.mjs` 与 `run.sh` 在 390 × 800 的 Chromium 138、158、Linux WebKit 27.2 运行。使用临时 Dart 云库、浏览器登录和第二个模拟设备。核对另一端改名时本地输入保留、最近会话恢复、手动与生成标签、取消生成零请求、确认后只发送首轮摘录、重置、重试形成兄弟分支、原分支导出与复制内容一致、置顶和归档往返、清理取消、保护项、单条删除。见 `{138,158,webkit}/browser.log`、`branch.md` 和截图。首次脚本按同名“归档”按钮定位时同时匹配了页签和单行菜单，修为明确定位后复跑。
- 浏览器仅模拟剪贴板写入，实际下载并读取 Markdown。未对真实系统剪贴板、外部供应商、用户书库、真机 Safari 或安装版三端离线往返作结论。

从项目根目录复跑服务器和网页用例。回环浏览器脚本依赖审查目录现有的浏览器和 Playwright 路径。

```bash
(cd server && dart test test/chat_maintenance_test.dart test/turn_assistance_test.dart -r expanded -j 1)
(cd server && dart test test/server_test.dart -n 'model requests separate translation' -r expanded)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{library-conversation,chat-drafts,chat-references,interactive-reply,session-management}.test.*)
for engine in 138 158 webkit; do
  bash ../anx-reader-2.1-review/evidence/phase34/chat-maintenance/run.sh "$engine"
done
```
