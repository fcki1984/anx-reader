# 第四阶段 · 查看工具过程与保存回答

## 问题界定

冻结版的 [工具步骤](../lib/widgets/ai/tool_step_tile.dart) 与 [保存笔记](../lib/widgets/ai/save_ai_note_dialog.dart) 支持查看一次答复用了哪些工具，把答复改写后单独记在书下，或追加到选文原有的标注。网页原先能查看用量、引用和需要确认的修改，也能在书内把回答发成想法。读者看不到实际用了哪几项工具，要留一条独立笔记还得自行复制回答。授权列表和文字回答都不能证明工具确实执行过。

## 现在怎样用

- 全局 AI 与书内 AI 都可展开「工具过程」。生成时显示进度，完成后随当条回答保存，可在原分支重新打开。先前未保存步骤的网页答复不会凭空补录。原生历史中的标准步骤和旧版推理段内的步骤可读，损坏的输出仍可显示可辨认的工具名与状态。
- [调用处](../server/lib/services/model_transport.dart)经过授权和次数检查后，按实际执行顺序记录尝试、结果或失败。[摘要](../server/lib/services/tool_receipts.dart)仅包含已知工具名、状态、结果条数、覆盖情况等受限字段。计算器可显示数字算式与有限数值。原始检索词、笔记、工具参数与输出、错误详情、网页源码和推理文本不会作为步骤明细发往网页。工具提出修改后，仍从原确认入口判断是否已经应用。
- 工具步骤和用量独立于消息正文，展开、重开、搜索、继续追问都不会执行旧工具。仅有报错且没有回答时，步骤随当前错误临时显示。生成中遇到原生的推理或工具标记，网页会等待完整答案再显示其余正文。@AI 讨论楼层只发布正文。
- [保存回答](../web_client/src/components/SaveReplyNote.tsx)适用于关联在架书籍的会话。默认新建独立笔记，可编辑摘录、正文和颜色。沿用原生的 ai-note 数字标识，书中没有对应的原文位置。书内原有的「存为想法」仍为另一项操作。
- 如当轮选文保留了完整位置与原文，且同书同位置只有一条有效高亮或划线，勾选「追加到本轮选文的原标注」可先看旧笔记。保存前重新取得版本并检查待同步操作，提交时仍要求原版本。发生变更时保留编辑内容，读者可取消追加或重新核对。旧会话没有可靠选文标记、摘录超过 260 个 UTF-16 单元被截短、位置有歧义或原标注有冲突时，只能另存。无书籍归属的普通对话不会猜测要写入哪本书。

## 合成验收

仅使用临时目录、合成 PDF、回环服务和本机模拟模型。证据目录为 `/root/anx-reader-2.1-review/evidence/phase34/web-message-details/`。浏览器测试需已安装的网页与服务端依赖、中文字体及 Poppler，服务端搜索回归另需 prlimit 和 libmobi-tools。设置 EVIDENCE 为证据目录，PLAYWRIGHT 为 playwright-core 的 index.mjs，CHROME 为 Chromium 路径，使用 Linux WebKit 时改设 WEBKIT。

```bash
node scripts/cloud_browser_message_details.mjs
(cd server && dart test -r expanded -j 2 test/{tool_receipts,model_transport,conversation_codec,turn_assistance,chat_references,library_tools,note_lookup,reading_proposals,reading_visualization,fts_search,chat_compaction}_test.dart)
(cd web_client && node_modules/.bin/tsc --noEmit)
(cd web_client && node_modules/.bin/vitest run src/__tests__/{message-details.test.tsx,library-conversation.test.tsx,chat-references.test.ts,context.test.ts,pending-notes.test.ts,epub-reference.test.ts,pdf-reader.test.ts} --maxWorkers=2)
```

- `server-complete.log` 共 91 项通过。含四种上游协议、未知调用被拒、失败回执、旧版步骤、分支重试、标题编辑、上下文与全文检索。首次 PDF 检查缺少 Poppler，扩大范围后 MOBI 检查还缺少 libmobi-tools，加入本机现成依赖后全数重跑通过。分析见 `analyze.log`。
- `tsc-final.log` 记录类型检查结果。`web-final.log` 共 31 项通过，覆盖同名异书、错位置、待传、重复、冲突、空结果与不完整检索、独立笔记不送入 EPUB 渲染器。首次会话测试缺少 ResizeObserver，加入页面环境守卫后重跑。
- `chromium138-final/browser.log`、`chromium158/browser.log` 和 `webkit-retry/browser.log` 分别记录 Chromium 138、158 和 WebKit 27.2 通过，均使用 390 × 800 视口，控制模型在收到同轮两项真实工具结果后等待，此时打开实时步骤。随后回送夹有推理和伪造工具标记的回答。核对独立笔记、追问和讨论只含公开回答，并阻止第二个客户端改动后的过时追加。第一次脚本点击时，页面已先收到更新并禁用追加按钮。现在同时检查禁用提示、留在编辑框的文字与服务端原记录。WebKit 初次模拟选区时焦点仍留在页码输入框，脚本改为先移走焦点，等高亮绘制后校验真实选区。三次通过均核对主请求合计输入 8、输出 6、缓存命中 4，命中率为 50%。Chromium 138 追加检查实际搜索接口，公开回答可命中，算式数字、工具名与私有推理未命中会话。

主回复用量只合并供应商在本轮主请求各次调用中都报告的项目，压缩、追问、记忆和子代理费用未计入。网页只显示安全摘要，未复现原生查看完整工具输入输出。未实测外部模型、真机、已安装客户端间往返或长时间断网。
