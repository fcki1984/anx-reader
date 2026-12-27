# 第四阶段 · 在网页会话中引用多处文字

## 问题界定

冻结版 2.0.17 的 [ChatCitation 与 ChatPins](../lib/service/ai/chat_citation.dart)把读者选中的材料逐行引用，保存在当时的问题里。会话摘要可能略去原句，模型的上下文上限也可能挤掉旧问题。只给输入框增加粘贴入口，不能保证读者指定的原话在这两种情况下依然可用。

## 怎样使用

- 阅读 EPUB 或 PDF 时，选中文字并点「暂存为出处」。可以换书继续选。暂存按当前书库区分，相同书和位置再次暂存会更新，其他书使用相同位置也能分别保留。刷新网页会清空暂存和未发送的引用选择。
- 在全局 AI 或书内 AI 点「添加引用」。可跨「暂存出处」「原文标注」「我的想法」「会话」多选、搜索、预览。会话中展示一问一答，按分支找到答复对应的问题，略过图片问答和内部消息。也可在答复中选中一小段，点「引用选中文字」。发送前可以点出处查看全文或逐条移除。
- 只有点发送才会把选中文字连同问题交给当前模型，内容随会话保存。只选材料也可直接发，默认问题是「请结合引用的内容谈谈你的看法。」已发的引用以和原生端一致的 Markdown 文字留在原问题中。暂存时的页码和定位符用于识别出处，会话引文使用书名、章节等标签和原文。
- 想让当前浏览器在后续追问中保留原话，可在确认选择前勾选「固定在本会话」。固定需要 HTTPS 或本机地址。取消固定不删除已发的问题，旧问题仍在模型上下文内时，模型仍能读到原文。

## 保存和权限

[网页组件](../web_client/src/components/ChatReferences.tsx)仅把已固定引文的 SHA-256 指纹记入本机固定列表，按书库、恢复代次和会话分开。固定状态不上传到同步历史，也不跟随会话到另一台设备。每轮发送时单独传递指纹。[服务端](../server/lib/routes/ai_routes.dart)核对会话版本和书籍后，只在已提交的当前分支、读者问题开头的标准引用块中匹配。找不到的指纹不会触发跨会话、书库或笔记检索。检索词和记忆候选提取使用去掉这些引用后的问题。模型能看到主动引用的内容，原有工具权限仍由本轮设置决定。

[会话转换](../server/lib/services/conversation_codec.dart)保存原问题与摘要的边界。[模型请求](../server/lib/services/model_transport.dart)仅在摘要或长度裁剪略去某条固定引文时补入这段文字，保留当轮图片。补入只发生在发往模型的请求中。整段放不下时会报告超长。跨端同步的历史仍是当时的原问题和回答，不会把原文重复写进每一轮追问。

## 合成回归

在仓库根目录运行以下命令。浏览器回归需要 Dart、已安装的网页和服务端依赖、pdftoppm 和中文字体。设置 EVIDENCE 为证据目录、PLAYWRIGHT 为 playwright-core 的 index.mjs、CHROME 为 Chromium 路径。也可以改设 WEBKIT 为 Linux WebKit 启动脚本。

```bash
node scripts/cloud_browser_chat_references.mjs
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{chat-references,epub-reference,context}.test.ts src/__tests__/library-conversation.test.tsx)
(cd server && dart test test/chat_references_test.dart test/conversation_codec_test.dart test/model_transport_test.dart -r expanded)
(cd server && dart analyze lib/routes/ai_routes.dart lib/services/{chat_references,conversation_codec,model_transport}.dart test/chat_references_test.dart)
```

[浏览器脚本](../scripts/cloud_browser_chat_references.mjs)使用临时空库、合成 PDF、Vite 和本机回环假模型。选中第 2 页重复中文的第二处，断言偏移为 4 到 8。另加异书同位置的选文，验证搜索、预览、多选、取消勾选和发送的实际文字。书内发出第一轮后从全局 AI 打开同一会话，选取答复片段，追问并压缩，刷新再问。对照模拟模型收到的正文、本机固定列表和原生同步接口 `/api/sync/ai-history`，核对取消固定后不再补入、原问题仍然完整。浏览器脚本会检查页面异常、会话流中断、对外请求和窄屏横向溢出。

证据存放在 `../anx-reader-2.1-review/evidence/phase34/chat-references/`。Chromium 138、158 和 Linux WebKit 27.2 在 390 × 800 窄屏下均通过，见 `browser.log`、`browser158.log`、`webkit.log` 和对应主版本号开头的三组截图。网页 15 项与类型检查见 `web.log`、`types.log`。服务端 21 项与分析见 `server.log`、`analyze.log`，含错误指纹、其他分支、内部消息、超长引文，以及四种模型协议在带图和硬裁剪时的请求。跨端核对截至原生同步格式和接口，未在 Android、Windows 或 iOS 真机验证。没有连接真实书库或计费模型。
