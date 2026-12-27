# 2.1 第四阶段 · 想法和 AI 的共用输入框

## 问题界定

冻结版 2.0.17 的 `lib/widgets/markdown/{message_input,markdown_input,markdown_document}.dart` 和 `test/widgets/markdown_input_test.dart` 把输入框里的文字和保存的 Markdown 分开。读者输入 `# A` 后，应当能直接编辑变大的 A，选中替换后标题标记还在。切换源码、写草稿、恢复和发送应当作用于同一份内容。全局 AI、书内 AI、选文想法和回复共用一个按键习惯。

## 现在怎样使用

- 输入时直接编辑带样式的文字。输入框内出现的源码按钮可切换到 Markdown 原文，再切回样式。切回时在输入框上方短暂提示支持范围。复制遵循当前显示的内容，保存与发送沿用源码，保留前后空格和换行。
- 可输入六级标题、加粗、斜体、删除线、引用、列表、行内代码、代码围栏和转义。未成对的标记可继续编辑。选中标题或加粗文字替换，沿用相应格式。需要直接删改标记时可以切到源码。切换会话与回复对象时撤销记录分开，仍使用原有草稿存储和表单。
- 默认回车换行，Shift + 回车或发送按钮提交。在「设置 → AI → 回车发送」打开后，两种按键互换。按冻结版的本地偏好处理，按浏览器和当前库分别记忆。编辑已发布想法时用保存按钮确认，回车留给换行。中文选词、粘贴多行、按住发送键重复触发、组合 Ctrl / Command / Alt 都不会主动发送。
- 共用的 `MessageInput` 保留原生 textarea、测试标识和表单。原生输入框负责选区、光标和输入法，`markdownDraft.ts` 以 UTF-16 偏移映射原文与可见文字，格式层不接收点击，也不把输入当 HTML 执行。软键盘使用对应的 `enterkeyhint`。当键盘仅压缩视觉视口时，应用随可视范围调整，发送按钮按下后至点击完成前保持输入焦点。

## 复现、反例与核对

证据和可复跑脚本放在 `/root/anx-reader-2.1-review/evidence/phase34/composer/`。浏览器测试每次创建独立临时 Dart 云库和 Vite 服务，全部监听回环地址，使用合成文本开书，模型请求在浏览器内拦截并返回合成事件。断言核对 AI 会话写入请求与想法保存后的服务端值。结束时删除临时数据并关闭进程。在 `/root/anx-reader-2.1` 运行以下命令。

```bash
export PATH=/tmp/flutter/bin:$PATH
export TMPDIR=/root/anx-reader-2.1-review/work/tmp
out=/root/anx-reader-2.1-review/evidence/phase34/composer
node "$out/disable-repro.mjs"
CHROME=/tmp/chromium node "$out/check.mjs"
CHROME=/root/anx-reader-2.1-review/work/pdf/chromium node "$out/check.mjs"
WEBKIT=1 node "$out/check.mjs"
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/markdown-draft.test.ts src/__tests__/{message-input,reading-outbox,reader-handoff,library-conversation}.test.tsx)
```

- `before.log` 和 `disable-repro.log` 记录 Chromium 138 的复现。裸 textarea 先禁用，布局后启用，聚焦按 a，结果为空。禁用态设置 `field-sizing: content` 使启用时重新排版，结果为 a。Chromium 158 两种情况都得到 a。书内 AI 加载后也核对了真实按键、插入和整段替换。
- `keyboard-before.log` 记录键盘打开后点发送导致失焦，按钮移位，书内会话未写入。修复后在 390 × 800 页面把视觉视口高度单独改为 365，切源码再切回，断言按钮纵坐标未变、提示在按钮上方，并立即点击发送，核对保存内容。
- `browser138.log`、`browser158.log`、`browserwebkit.log` 对应 Chromium 138、158 和 Linux WebKit 27.2。覆盖标题实时编辑、混排、源码与选区、撤销重做、刷新恢复、两种回车习惯、组合键和输入法候选确认、窄屏、书内按钮发送、选文写想法再编辑。两版 Chromium 另用 CDP 模拟拼音预编辑和上屏。截图可看各主版本号开头的 `heading`、`format`、`source`、`keyboard`、`book`、`book-keyboard`、`thought`。
- `combined.log` 记录 5 个文件的 28 项测试，含编辑器、会话与书库隔离、异步发送、阅读交接和离线队列回归。`tsc.log` 记录网页静态检查。

## 仍需核对的边界

单独一行标题按级别调整字号，混排时标题用加重、强调色与下划线，代码使用背景色，粗体通过描边保持字宽。这样可让原生光标跟随可见文字。复杂嵌套、表格和公式可切源码核对。强制高对比度下优先显示系统文字和选区。合成视口、CDP 和 Linux WebKit 没有覆盖 Android、iOS Safari、Windows 真机上的输入法、软键盘候选栏及触摸选区。未使用真实书、真实模型或生产库，未正式编译或发布。
