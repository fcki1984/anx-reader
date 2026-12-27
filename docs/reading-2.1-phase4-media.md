# 第四阶段 · 漫画、朗读和翻译代理复核

## 问题界定

对照 [2.1 计划](reading-2.1-plan.md) 的 M3、M4 和 [接手记录](reading-2.1-takeover.md) 第三、四阶段，核对用户能否在另一台设备回到漫画的同一位置，朗读能否跟随原文，翻译和语音会把内容送给哪个服务。测试用临时库、合成书和模拟服务。未读生产库、未调用付费服务、未生成正式安装包。

## 漫画

| 场景 | 实现和证据 |
| --- | --- |
| 手机读长条，网页续读，断网关闭，电脑接续 | 原生 `ComicProgress` 以页顶和百万分比定位。Flutter 手机测试库上传 120 页 CBZ，第 5 页 36% 处打开网页，断网滚至第 6 页约 25%，检查本库待传记录。离开页面，联网重开后手机与新电脑经 `CloudSyncEngine` 都取到 `cbz:1:6:120:249581`。新电脑禁用书文件同步并核实目录为空。 |
| 选阅读方式 | 默认翻向、单双页或裁分半页、裁纯白边和宽度走共享偏好。单本覆盖、当前半页、缩放等按浏览器、库、书和文件版本保留。封面单独显示，第 2、3 页起固定配对，仅两个竖页同屏，横页单独显示。右翻、整张与半页转换、缩放、重开保留半页和跳页有浏览器检查。 |
| 找页与坏页 | 缩略图每组 12 张，长条仅保留前 2 页和后 4 页及当前页。页码和 Flutter 使用同一自然排序。第 10 页损坏时可以重试或跳过，浏览器检查未把进度写到坏页。 |
| 带宽和内存 | 浏览器记录没有下载整本。服务端按页解档，保留原图接口。显示图上限 400 万像素，长边至多 8192 像素，缩略图长边至多 200 像素。单页压缩和解压数据各限 32 MiB，源图至多 3200 万像素。解码排队，缓存编码图片至多 128 张或 24 MiB。超限图按不可读页处理。离开漫画前，Chromium 138 和 158 的一次 JS 堆占用快照分别为 37,070,920 和 25,131,788 字节。截图和单次 JS 堆快照不能证明长期内存或 GPU 表现。 |

代码见 [漫画视图](../web_client/src/reader/ComicReaderView.tsx)、[裁边](../web_client/src/reader/comicImage.ts)、[按页服务](../server/lib/storage/comic_archive.dart)。截图为 `comic-strip.png`、`comic-settings.png`、`comic-split.png`、`comic-double.png`、`comic-thumbs.png`。

### 漫画手势复核

按冻结版 [漫画阅读器](../lib/page/book_player/comic/comic_reading_page.dart) 与 [原生手势用例](../test/widgets/comic_reader_test.dart) 核对。旧网页只在抬手时判断横划，无法中途收回，切换工具栏会改变画面高度。[网页手势](../web_client/src/reader/useComicGestures.ts) 现在随手指或鼠标拖出相邻画面，支持反向、取消、接住尚未结束的动画和减少动态效果。拖回到 40 像素以内松手保留原页。边缘单击立即显示提示，等 300 毫秒确认后翻页。双击以点击处放大到两倍，再双击还原。双指可缩放至五倍，平移和剩下的一指不触发翻页。长条漫的阅读位置与放大后的局部平移独立。保留网页打开时显示工具栏及记住本册缩放的习惯。

- Chromium 138、158 和 WPE WebKit 27.2 在 390 × 844 下用 12 张合成图检查。拖动反向、接回、边缘双击、放大平移、工具栏开关、进度条拖回和松手跳页、右翻双页顺序、右翻跨页左右半页、减少动态效果和坏页跳过均通过。WebKit 曾因滚动条占去 6 像素而重置缩放焦点，修正后三种浏览器在横坐标 355 双击，画面左缘都到 −355，复位后回到 0。
- Chromium 另用 CDP 触控事件验证系统取消、边缘单击后捏合、拖动中加入第二指、长条漫纵向捏合与单指滚动。三种浏览器放大平移后仍保持第 6 页约 25% 的进度。远端提示到来时取消本地拖动，跳转后可以撤销。断网翻至第 4 页后检查真实网页待传队列，恢复联网模拟云端已读至第 7 页，继续翻页仍保留两份候选，选云端后定位第 7 页并清除待传。
- 本轮由 Playwright 拦截 API，使用本机 Vite、实际网页组件和浏览器存储，未重跑上方 Flutter 跨端传输。WPE WebKit 验证点按和鼠标拖动，未验多指。iOS Safari、真机手感和原生系统边缘返回冲突仍需实测。
- [手势单测](../web_client/src/__tests__/comic-gestures.test.tsx) 与媒体、返回、进度冲突及待传队列合计 30 项通过，TypeScript 类型检查通过。复跑时从仓库根目录设置 `EVIDENCE=$PWD/../anx-reader-2.1-review/evidence/phase34/gesture` 并导出，依次执行 `node "$EVIDENCE/run.mjs" 138`、`158` 和 `webkit` 三种参数。对应日志为 `138.log`、`158.log`、`webkit.log`、`unit.log`、`types.log`，翻页中途截图见同目录的 `*-drag.png`、`*-pair.png`、`*-split.png`。

## 朗读

- [共用控制条](../web_client/src/reader/TtsControlBar.tsx) 支持停播、暂停与继续、前后句、前后章或页、音色、语速、音量和定时。EPUB 从顶部工具栏进入朗读，选文菜单沿用冻结版布局。语速和可用引擎的音调与设备共享。系统音色和音量留在当前浏览器。用真实 Foliate 打开合成两章，模拟系统发声完成事件，检查从第一章读到第二章时的文本及 CFI、1.5 倍速、第二音色、暂停后继续和推进时钟 301 秒后停止。截图见 `epub-voice.png`。收起面板与切换引擎保留句位和定时截止时间，切换后需要手动继续。Vitest 将 20 分钟计时推进 5 分钟再切换两次，验证剩 15 分钟、旧请求取消、没有自动合成以及到期停止。已接入支持 Media Session 的浏览器播放、暂停、停止和前后句操作。
- [PDF 适配](../web_client/src/reader/PdfTtsControl.tsx) 逐页读取，优先使用非空整页校正，空白校正回到原生文本。仅对能映射原文的句子标记 UTF-16 偏移，换页或关闭使迟到的读取失效。单次最多检查 20 页，避免空白扫描书持续翻页。校正、空白回退及当前句高亮的浏览器证据由 PDF 复核保存在相邻的 `pdf/{138,158}/browser.log`。
- [语音服务](../server/lib/services/speech.dart) 支持 OpenAI 兼容音频与对话音频、直接音频和两种 Base64 响应、自定义 HTTP、Azure SSML、阿里云令牌。对话音频和 grok-voice 用播放器调速。配置改变时拒绝往新服务发送旧请求，切地址或引擎不带走旧密钥。服务端模拟了无效回应、空音频、切换凭据、XML 转义和令牌复用。网页校验网络失败停在本句、没有暗中更换服务、重试复用已取得的语音、退出时取消合成和回收对象地址。
- [设置页](../web_client/src/components/SpeechSettings.tsx) 支持自定义试听文字和音色。书内试听先停在当前句，返回后要手动继续。Vitest 验证另一音色只收到试听文字，退出试听会取消迟到的结果，正文继续使用原音色和原句。Chromium 138、158 均验证了空白试听不发请求，自定义试听文本通过回环代理取得本地合成的 WAV，使用 HTMLAudioElement 解码播放，断网重播只命中缓存。未使用外部语音。截图见 `service-voice.png`。
- 设备端 `OnlineTts` 有磁盘缓存和预取。网页当前仅在打开的朗读条内保留最多 8 MiB 或 64 段音频，关闭即清除。没有复用设备的离线语音库。浏览器语音是否离线可用取决于系统音色。实机发声质量、后台播放、锁屏按钮和平台音量行为仍需实测。

### 音色、离开书籍和后台播放

- 设置页、书内朗读和试听共用[音色选择器](../web_client/src/reader/SpeechVoicePicker.tsx)。有多种语言时可先筛选，再明确选音色。筛选保留原选择，切换音色保留自填试听文字。系统音色按浏览器实际列表更新，标出本地或在线，仅按库保存在本机。在线音色可以手填 ID，也可以选用离线示例。阿里云 149 项和 OpenAI 兼容 9 项沿用原生目录，阿里云姗姗归入粤语。原生 Azure 目录需授权联网拉取，网页只列晓晓和 Jenny 两个示例。自定义接口仅手填。示例不保证当前服务、地区和模型支持。打开、筛选、选取均不调用合成服务，用户点试听才试读。
- 冻结版 2.0.17 的 [EPUB 退出](../lib/page/reading_page.dart)和 [PDF 返回](../lib/page/book_player/pdf/pdf_reading_page.dart)均调用 [TtsHandler](../lib/service/tts/tts_handler.dart) 关闭本书的朗读，网页卸载阅读器也取消播放。原生 Android 在转入后台时检查媒体会话，不可用则暂停并提示。EPUB 在 Dart 端保留最多 128 句及位置，降低 WebView 挂起的影响。网页只在阅读器打开时处理受支持的 Media Session 指令，没有原生后台服务和预读队列。隐藏页面不会主动停止，恢复可见时重算定时截止时间，不会自动重播。浏览器冻结页面、回收进程、限制联网或系统发声时，不能保证锁屏持续朗读。
- [专项脚本](../scripts/cloud_browser_tts_voices.mjs)使用临时页面挂载实际设置与朗读组件，模拟系统音色、句子和偏好服务。Chromium 138、158 及 Linux WPE WebKit 27.2 均验证 360 × 800 下选音色、改速、试听、手填保存、离开停止及本地静音 WAV 播完。三者的自动化切页均未报告隐藏，因此脚本另注入可见性事件。两个 Chromium 再通过独立 CDP 触发真实页面隐藏、冻结和恢复，恢复后仍隐藏时模拟发声结束，只前进一句，恢复可见未重复。WebKit 的隐藏状态仅模拟。Vitest 另测媒体指令、回前台计时到期和释放控制。没有使用真实语音服务或实机锁屏。
- 证据在 `../anx-reader-2.1-review/evidence/phase34/voice`，含 `unit.log`、`types.log`、`{138,158,webkit}/{system.png,reader.png,aliyun.png,check.log}`、`{138,158}/lifecycle.log` 和 `webkit/502.log`。从仓库根目录可用该目录的 `start.sh 138`、`start.sh 158`、`start.sh webkit` 复跑，另用 `node "$EVIDENCE/raw.mjs" "$CHROME"` 验证 Chromium 生命周期，此处 `EVIDENCE` 指向上述 voice 目录。WebKit 用独立目录解包 GStreamer base 和 good 插件，未安装到系统。

## 翻译和临时解释

- [翻译代理](../server/lib/routes/translate_tts_routes.dart) 按书和目标语找译名，简体中文用原书键，英文兼容 `en-US` 和 `en`。AI 翻译读取共享的翻译要求，以 JSON 分隔正文和译名，不附加聊天角色、记忆、技能或工具。临时解释按选文和上下文调用翻译场景，不写译文缓存或聊天记录。
- 网页可选原生 39 种语言，源语言还支持自动识别。服务端支持 AI、Microsoft、Google、DeepL 和自定义 HTTP。模拟上游核对 OpenAI、Responses、Anthropic、Gemini 的路径、批量与单句、中断后不缓存以及重试，另测三种专用 API 的语言参数、密钥和自定义地址。具体语言支持由服务商决定。浏览器中保存“保留船名”并从库的共享偏好接口读回，截图见 `service-translate.png`。
- 整书恢复前可读取本书翻译配置摘要。目标、模型、语言、要求或译名变化时，带旧摘要的请求返回 409。只读缓存请求保留已命中的句子，缺句在原位置返回空字符串，不向上游补译。可按书清除或清空全库缓存。旧缓存没有书籍归属，新键不复用旧记录，原记录可通过全库清除回收。
- Flutter 原生划词还有依赖 WebView 的网页翻译器，网页代理未模拟这些第三方网页。原生与云端分别维护服务凭据；不会为切库复制密钥。原生译文缓存和云端译文缓存彼此独立。真实服务计费、限流、网络抖动和翻译质量未经验证。

## 复跑与证据

证据目录是工作区旁的 `../anx-reader-2.1-review/evidence/phase34/media`。从 2.1 仓库根目录执行，使用已装好的 Flutter、Dart、Node、Web 依赖及本地 Chromium。浏览器脚本复用仓库隔离脚本和 Flutter 测试设备，创建临时文件与回环服务，退出后清理。无头环境截图为汉字显式加载本地 Droid 字体，语音事件由脚本注入。

```sh
export PATH=/tmp/flutter/bin:$PATH
export TMPDIR=/root/anx-reader-2.1-review/work/tmp
export EVIDENCE=/root/anx-reader-2.1-review/evidence/phase34/media
(cd server && dart test test/media_test.dart test/server_test.dart --name 'CBZ|speech|chat audio|Azure|Aliyun|temporary explanation|M4:|translation|model requests separate' -r expanded --concurrency=1)
(cd web_client && node_modules/.bin/vitest run src/__tests__/media.test.tsx && node_modules/.bin/tsc --noEmit)
CHROME=/tmp/chromium python3 "$EVIDENCE/run.py"
CHROME=/root/anx-reader-2.1-review/work/pdf/chromium MEDIA_OUTPUT=158 python3 "$EVIDENCE/run.py"
```

对应输出为 `server.log`、`web.log`、`types.log`、`browser.log` 和 `browser158.log`，新版界面图在 `158/` 下。服务端 13 项、网页 8 项聚焦测试通过，Dart 针对修改文件的分析和 Web TypeScript 类型检查通过。服务端聚焦检查包含 M3、M4 原有集成用例和模型路由用例。Windows 和 Android 分别由两个 Flutter 隔离数据库模拟，网页为真实 Chromium 138 和 158，未覆盖 Safari、真机、生产书库与线上部署。GPU 被无头启动参数禁用。
