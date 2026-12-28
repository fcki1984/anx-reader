## 2.1.1
- Keep the expanded thoughts and chat panels in place when the keyboard closes. Use the reading side panel and keyboard navigation in wide windows on Windows.
- Retry an interrupted reading page in place without replacing saved progress.
- Pick Books, Comics, or All as your web home. Preview search results without losing your place, keep drafts when switching chats, and manage tools, skills, PDF text recognition, and local search models on the web.
- Connected clients pick up the services you configure in your cloud library on the next sync. Service keys stay on the server. You can keep a device on its own configuration.
- 阅读时收起键盘，想法和 AI 对话仍保持展开。Windows 宽屏可在正文旁查看内容，支持键盘操作和逐层返回。
- 书页显示中断后可原地重试，保留已记录的阅读位置。
- 网页默认打开书架，可改为漫画或全部。查找结果可原地预览，切换会话保留草稿，网页可管理工具、技能、PDF 文字识别和索引模型。
- 网页配置的云库服务会在下次同步后供客户端使用，密钥保留在服务器。需要独立配置时，可以选择仅用本机。

## 2.1.0
- Read offline on Android and Windows or connect to a self-hosted Anx Cloud library shared with the web reader. Each library keeps its own files and settings.
- Android 和 Windows 可独立使用，也可连接自托管的 Anx Cloud，与网页共享书库、进度、笔记和会话。各书库的本机文件和配置互相隔离。

## 2.0.17
- Make EPUB, PDF, and comic interactions interruptible and reversible: rapid turns, mid-gesture takeovers, RTL/vertical paging, comic zoom cancellation, and statistics/settings panel reversals stay aligned with your final intent.
- Keep reading positions, outlines, bookmarks, progress previews, and AI conversations steady during fast scrolling, streaming replies, keyboard motion, and layout resizing.
- Unify back navigation layer by layer, move upgrade notices to a dismissible shelf banner, keep onboarding on first launch, and cache local font and image metadata for smoother controls.
- Apply reduced motion and e-ink settings consistently at runtime across routes, sheets, toolbars, and loading feedback, and decouple background sync, cache, and import/export tasks from the current page.
- 改进 EPUB、PDF 和漫画的连续操作与中途反向体验：连续翻页、手势接管、从右向左与竖排翻页、漫画缩放取消待翻单击，以及统计详情和阅读设置反向切页均与最终意图一致。
- 快速滚动目录和书签、拖动进度预览、AI 流式回复、键盘升降及窗口跨断点缩放时，保持阅读位置、草稿、筛选条件与滚动锚点稳定。
- 统一阅读器与全应用分层返回，升级提示改为书架内可关闭横幅、首次安装直达引导页，并缓存本地字体与大图元数据以减少卡顿。
- 在路由、面板、工具栏与加载反馈中统一即时响应减少动画和墨水屏模式，并将同步、缓存清理和导入导出任务与当前页面解耦。

## 2.0.16
- This version stops updating the Calibre Manager database. Back up your library before switching services. You can preview a legacy library once or start with your local library.
- Use standard WebDAV or the optional self-hosted server. Choose which settings follow a primary device, pause groups, and remove or restore old devices.
- Progress updates skip routine file listings. Use the full file check in Sync settings to find missing files. Interrupted syncs can recover reading time without counting it twice.
- Keep your place when switching between contents and bookmarks. The notes and chat panels stay expanded after you close the keyboard.
- 本版停止向 Calibre Manager 写回旧数据库。换服务前请备份完整书库。仅有旧库时可先预览再迁移，也可从本机书库开始。
- 支持标准 WebDAV 和可选的自托管服务。可选择跟随主设备的设置组、暂停跟随、移除或恢复旧设备。
- 仅更新进度时减少文件目录查询。缺少文件可到同步设置做完整检查。修复同步中断重试时可能重复计算阅读时长的问题。
- 开书时沿用阅读底色。目录和书签各自记住滚动位置。想法和书内 AI 对话收起键盘后保持展开。

## 2.0.15
- Check which model will receive a request and see affected tasks before disabling a service. Missing selections stay visible until you fix them.
- See why a reply stopped. Revise a message as a new question, review the destination before saving a reply to notes, and resume long conversations with fewer repeated image conversions.
- See the scope of book and web searches. Local semantic search reuses the loaded model while indexing, with keyword search available separately.
- Check proposed changes before applying them. Review memory sources, context limits and compression failures. Old templates remain available until copied.
- Check update sources, data transfers and log redaction in Settings. Copy the version directly. The vibration test is debug-only.
- 发送前可核对实际模型，停用服务前能查看受影响的任务。已失效的选择保留修复入口。
- 会话区分主动停止、断线和服务拒绝。改写后另起一轮，存入笔记前核对书名、章节与已有笔记。长会话减少重复处理旧图片。
- 书内检索和联网搜索显示可用范围。本地语义检索与建索引共用模型，仍可单独使用关键词搜索。
- 应用工具建议前可核对改动，查看记忆来源、上下文占用和压缩失败原因。有旧模板且未复制时可取回原文。
- 设置中可查看更新来源、数据传输说明及日志脱敏提示，直接复制版本信息。振动测试仅保留在调试版。

## 2.0.14
- Pick the text and quick lookup result to bring to a named book conversation. Review or remove them before sending. See which books were searched and preview a source without moving your reading position.
- EPUB scripts now require permission each time you open a book. Imports, indexing and reference windows keep them off. Use the translation settings page to manage automatic selection translation.
- Listen to corrected PDF pages and cached full-page OCR. Preview adjacent pages when trimming margins, compare reflowed text to the original and choose text or LaTeX for an AI selection.
- Temporarily view a whole comic spread, then return to the split view. Restore the original cover and see how many books a tag deletion affects.
- Reading time counts from five seconds in the foreground. New entries split at local midnight. Switch between 7 and 30 days on a trend card. Existing Continue Reading cards stay in place.
- 选文追问时可核对话题，单独带上原文或快查结果，发送前仍能移除。跨书查找显示覆盖范围，点出处先预览，主动接读才改变进度。
- EPUB 书内脚本改为每次打开单独允许，旧版全局授权失效。导入、索引和参考窗保持关闭。「选中自动翻译」统一在设置 → 翻译中管理。
- PDF 朗读优先采用整页校正文字，扫描页也能读已有整页 OCR。裁边可对照相邻两页，重排可查看原页，AI 框选识别可选文字或 LaTeX。
- 漫画拆页可临时看完整原图。书架支持恢复原封面，删除公共标签前显示影响册数。
- EPUB、PDF、漫画单次前台阅读满 5 秒计时，短暂停留仍保存位置。新时长按本地午夜拆分。趋势卡可切换 7 天或 30 天，已有的统计续读卡仍可使用。

## 2.0.13
- Choose WebDAV sync groups for narration, search, translation, reading, bookshelf, notes, comics and PDF, AI preferences, and individual books. Preview the changes before following a device. Sharing narration and search credentials requires a separate opt-in.
- Check which controls your voice supports. Skip to a sentence without preloading the next few until playback resumes. Open audio cache management from narration settings.
- Retry failed imports individually, compare replacement files, and check storage space before moving a Windows library.
- See which replies were omitted from an AI discussion, retry a failed reply, and compare edits before saving. Keep the original question visible if a chat image is missing.
- Undo edits or deletions in a discussion within 10 seconds, including replies. Batch cleanup skips pinned, archived, and active conversations.
- WebDAV 可分别选择朗读、搜索、翻译、阅读、书架、笔记、漫画与 PDF、AI 偏好及单书设置。跟随主设备前可核对变化。朗读和搜索密钥需单独授权。
- 朗读控制按服务能力显示，跳读先合成目标句，读完再预取后续内容。从朗读设置可直接清理语音缓存。
- 混合导入后可只重试失败项。替换书籍前可比较文件，Windows 迁移书库前先核对可用空间。
- 写想法时可查阅未送给 AI 的楼层、重试失败回复、对照编辑前后内容。会话图片缺失时仍显示原问题。
- 想法编辑或删除后 10 秒内可恢复原楼层及回复。批量清理会话时保留置顶、归档及正在回复的会话。

## 2.0.12
- Choose a settings source for your WebDAV account. Follow only the groups you want. Books, notes and progress still sync both ways.
- Check pending changes, conflicts and individual file failures. Switching accounts keeps permissions and retries separate.
- Restore a removed book from Recently Deleted for 30 days, including progress, notes and any retained files. Replacing a shared book keeps both editions.
- Confirm uploads before freeing space when the original is missing from WebDAV. Backup previews now list missing originals.
- 可为 WebDAV 账号指定设置主设备，按组跟随。书目、进度和笔记仍双向同步。
- 在同步中心查看待传更改、冲突和失败的文件。不同账号的授权、记录和重试任务分开保存。
- 书架删除后可在「最近删除」中恢复书目、进度、笔记和留存的文件，保留 30 天。已同步的书替换时另存新版。
- 释放空间前若缺云端原件，先确认上传，核对一致才移除本机副本。备份时可查看缺少原件的书。

## 2.0.11
- Start at the first sentence when changing EPUB chapters. Keep the sleep timer across panel changes. Resume at the same sentence after a voice sample or service change.
- Save identical replies separately and find their notes after switching languages or syncing between updated devices.
- Sync default AI model choices independently of API keys. If a model is missing, add it to the provider or select another default.
- Keep tool permissions, volume and automatic translation on this device. Restoring a library leaves service and proxy settings in place.
- EPUB 换章从首句开始。收起面板不影响定时停止。试听或换服务后，点播放从原句继续。
- 同一处内容相同的回复可分别摘录。切换语言或在两台已升级的设备间同步后，仍可从原回复查看笔记。
- 开启通用设置同步后，默认 AI 模型也能跨端沿用，无需同步密钥。缺少模型时可在供应商设置中添加或改选。
- 工具权限、音量和自动翻译开关保留在本机。恢复书库时沿用本机服务和代理设置。

## 2.0.10
- Find visible AI answers even when tools were used. Keep the cursor and unfinished input when editing translation and narration settings.
- Use the mouse wheel alongside EPUB keyboard shortcuts. Keep the PDF selection menu upright when rotating the page.
- Align near-completion statistics with the shelf. Reduce repeated reading time and battery queries and complete the Traditional Chinese translations.
- 搜索会话时可找到用过工具的回答。编辑翻译与朗读服务时保留光标和未完成的输入。
- EPUB 翻页快捷键和鼠标滚轮可同时使用。旋转 PDF 页面后，选文菜单保持正向。
- 「即将读完」与书架使用相同的读完标准。减少重复查询阅读时长和电量，补齐繁体中文界面文案。

## 2.0.9
- Swipe to delete only the reading time shown for that book and period. Undo on the statistics page. Update both devices to see the corrected time after syncing.
- Clearing temporary files keeps translations, audio and chat images. Local backups omit service connections. Confirm self-signed certificates for each supported service in Advanced settings.
- Check sources before resuming EPUB or PDF reading. Filter chapter titles without losing text search results. Improve translated text, annotations, footnotes and fixed-layout spreads.
- Retry narration from the failed sentence. Reach all comic defaults on small screens and open CBZ folders such as Re:Zero.
- 统计页滑动只删除这本书在所选时段的阅读时长，可在本页撤销。请将两端都升级后再核对同步时长。
- 清理临时文件保留译文、朗读音频和会话图片。本地备份排除服务连接配置。使用自签证书时，请到高级设置按服务确认。
- 从出处接读前核对 EPUB 和 PDF 定位。筛选目录标题后可返回原有正文查找结果。修复译文、标记、脚注和定版双页定位。
- 朗读失败后可从原句重试。小屏设备能滚动修改漫画默认设置，支持含 Re:Zero 等目录名的 CBZ。

## 2.0.8
- Stop sync if the library cannot be read. Review unconfirmed deletions in the sync center and compare a backup before restoring it.
- Keep this device's sync identity after a restore. Avoid counting mirrored reading time twice. Review conflicting annotation edits separately.
- Keep original files when importing or repairing covers. Limit WebDAV redirection and remove sensitive connection details from diagnostics.
- 书库读取失败时停止本轮同步。来源不明的删除可在同步中心核对，恢复备份前可先查看书籍和笔记差异。
- 恢复后沿用本机同步身份。修复阅读时长重复累计，普通标注文字发生冲突时可分别查看并选择。
- 导入和补封面时保留原文件。限制 WebDAV 重定向，隐藏诊断日志中的连接凭据。

## 2.0.7
- Keep the Android media controls in release builds. Narration checks system playback at startup and when leaving the app, and pauses if playback cannot start.
- Keep the position you just read when a sync response arrives late. Reopen comics with the latest saved progress and restore EPUB percentages after layout.
- Close the import dialog after a successful batch. Keep skipped files and errors visible for review.
- Android 正式包保留朗读媒体控件。启动朗读和切到后台时检查系统播放状态，启动失败时暂停朗读。
- 同步期间翻页会保留刚读到的位置。漫画重开时读取最新进度，EPUB 排版完成后刷新百分比。
- 批量导入全部成功后自动关闭弹窗，跳过的文件和失败原因仍可查看。

## 2.0.6
- Select separate models for book and web searches under AI tools. Both start off, including after an upgrade. The globe only grants this chat permission to go online. In-book search remains available offline.
- Read CBZ pages in pairs, split wide scans or trim white borders without changing the original files.
- Choose which custom roles, skills, chapter rules, replacement rules, OCR corrections and personal memories to sync. Review conflicting versions in the sync report.
- 在「AI 工具」中分别设置书内检索与联网搜索子代理。升级后两项默认关闭。地球按钮仅允许本会话联网。阅读器本机查找仍可离线使用。
- CBZ 漫画支持双页、跨页图拆分与切白边，保留原图和原页码。
- 在「同步 → 可选同步」按需开启自定义角色、技能、分章规则、替换规则、OCR 校正和个人记忆。两端改动冲突时，请到同步报告的「待处理」中对照选择。

## 2.0.5
- This revision adds optional interactive views in AI tools. Open a view to interact locally. Suggested follow-ups stay in your draft until you send them.
- Ask again for the original passage in the same chat. Preview book and note sources without moving your reading position. Unavailable references are flagged.
- Enter now inserts a line in chats and thoughts. Use Shift + Enter or the send button to submit, or enable Send with Enter in AI settings.
- Stabilize the reader menu as index progress loads. Keep background narration independent of on-screen highlighting and improve pause and resume between clips.
- Edit formatted Markdown or source in chats and thoughts. Both modes send the same formatted message.
- Use your current chat to organize notes, discuss images, compare sources, explore mind maps and flip flashcards. Four separate model settings have been retired.
- Fixed book filters for notes and reading history. Search can include adjacent passages. Reading private thoughts requires your permission for that turn.
- 修订版新增「交互展示」，可在 AI 工具中开启。点开演示后可在本机操作，演示提出的追问经你确认后只加入草稿。
- 在原会话中可以继续追问出处。预览原文或笔记时保留阅读进度，无法核对的编号会提示失效。
- 会话和想法默认回车换行，Shift + 回车或点按钮发送。可在 AI 设置开启「回车发送」。
- 修复语义索引进度加载时阅读菜单突然变宽。后台朗读不再逐句等待画面高亮，改善锁屏续播和段落间暂停恢复。
- AI 会话和写想法都能直接编辑排版后的文字，一键切换 Markdown 源码。两种模式发送后均显示排版结果。
- 直接在会话中整理笔记、讨论图片、对照出处、展开导图和翻卡。移除四个重复的模型设置。
- 修复检索笔记和阅读记录时混入其他书籍的问题。正文可按需查找相邻段落。检索私人想法须经本轮授权。

## 2.0.4
- Keep the comic image in place as controls appear. Refresh just the active reply while streaming and reduce work during chat transitions.
- Cite saved passages, notes and conversation turns. Pin references locally, edit Markdown with inline formatting and review AI-proposed changes to conversation titles, tags and archives.
- Fix note mind maps and study cards, and cancel pending memory extraction when a conversation is deleted.
- 漫画呼出工具栏更快，减少 AI 会话动画和流式回复时的重复绘制。
- 支持跨书暂存多条出处，引用选文、想法与会话问答，按需固定。会话与想法可切换 Markdown 样式和源码。可以用对话整理会话标题、标签与归档，确认后生效。
- 修复笔记导图与闪卡的工具调用。删除会话时取消未完成的记忆提取。

## 2.0.3
- Choose models for follow-up suggestions and @AI comments, turn scenes on or off, and see the active model in translation and OCR settings. Reasoning defaults to automatic.
- Refresh available tools in existing conversations, switch long conversations more smoothly and see the share of cached input for each reply. New compression settings use eight turns per batch and two retries.
- Keep comic pages still while showing controls and tap the page number to jump. Improve multilingual chapter detection and check for updates from this fork.
- 智能追问和写想法 @AI 可独立选模型。各场景可开关，推理默认自动。翻译和文字识别设置可查看模型并进入配置。
- 旧会话可识别新开启的工具，优化长会话切换，回复用量显示本轮输入缓存命中率。会话压缩默认每批 8 轮，最多缩小批次重试 2 次。
- 漫画呼出工具栏时保持画面位置，点页码可跳页。完善多语言分章，更新检查改用本分支的正式安装包。

## 2.0.2
- EPUB narration follows page breaks. Background playback and resume controls are more reliable.
- Improve chat and comment prompt reuse, book search, synced chats and comic progress. Retire chapter summaries and the unused answer cache limit.
- Adjust indexing batches, edit automatic memory rules, preview a replacement from chat and select individual replies for export.
- EPUB 朗读跟随跨页句翻页，修复后台续读和播放按钮状态异常。
- 优化会话与想法的输入缓存、书内检索、同步后续聊和漫画页内进度。移除旧章节摘要和闲置的回答缓存上限。
- 可调整索引批次、编辑自动记忆规则、通过会话预览本书替换规则，以及单选回复导出。

## 2.0.1
- Continue the last conversation you opened. Book search in chat can combine exact matches and local semantic results. Conversations and comments can reuse cached input on compatible services.
- Choose a PDF area for text recognition or check individual lines with your OCR model. Remote uploads require confirmation.
- Set comic reading direction and image width, override them per volume and drag books or comics into a custom folder order.
- 回到上次打开的会话。会话可结合关键词与本地语义检索书籍，兼容的服务可复用多轮会话和评论的输入缓存。
- PDF 支持框选识别，也能用 OCR 模型逐行校对。远程上传前会请你确认。
- 可以设置漫画默认读法和画面宽度，也能单独调整每一册。在文件夹里拖动书籍或漫画即可自定义顺序。

## 2.0.0
- Freeing space now reads and verifies the entire cloud copy first. Use Wi-Fi for large files. Batch downloads keep existing local files.
- Back up your library and settings before upgrading. Install over your current version to keep your books, notes and reading progress.
- Read EPUB translations alongside the original, revisit replies in Notes, and continue conversations across books.
- Open CBZ files on the Comics shelf. Comic file transfer is off by default on each device. WebDAV can still sync your reading position.
- 释放空间前会完整读取并核对云端副本，大文件建议使用 Wi-Fi。批量下载会保留本机已有文件。
- 升级前请先备份书库和设置。覆盖安装可保留书籍、笔记和阅读进度。
- EPUB 支持平行双语对照。可以从笔记回看最新回复，也能在书外继续已有对话。
- 导入 CBZ 可使用漫画架。每台设备默认关闭漫画文件传输，WebDAV 仍可同步阅读进度。

## 1.15.0
- Fix(reader): Keep oversized images within the content area in continuous scroll mode while preserving their aspect ratio (#1001) Thanks @mattuylee
- Fix(desktop): Hide the window immediately on close and bound resource cleanup with timeouts to avoid shutdown freezes (#1000) Thanks @1Cookie2gavh
- Fix(log): Keep the app usable when log files cannot be created, written, read, or exported (#999) Thanks @1Cookie2gavh
- Feat(ai): Add Requesty as a built-in OpenAI-compatible AI service (#994) Thanks @1Cookie2gavh
- Fix(l10n): Restore day-count plurals in Traditional Chinese reading statistics (#993) Thanks @owgreen-dev
- Feat(reader): Add single/double-page selection, continuous scrolling, and zoom for PDF and other fixed-layout books; fix renderer errors and restore saved page positions (#991) Thanks @Serprogramming
- Ci(android): Play Store beta CI now completes Closed testing (alpha) and Open testing (beta) tracks so testers can download without a Console roll-out
- Ci(android): Play Store alpha uploads to the internal track now publish as completed so testers can download without a Console roll-out
- Fix(sync): Reject WebDAV database upload when the local library has no non-deleted books, to avoid wiping the cloud library with an empty DB (#911, #898 mitigation)
- Feat(notes): Export/import book notes as JSON with book fingerprint (md5/title/author) for per-book migration across devices (#898, #911 escape hatch)
- Fix(webdav): Follow 301/307/308 redirects (vendored webdav_client) so AList-style redirect strategies work (#345)
- Fix(android): Optional setting to trust user-installed / custom CA certificates for HTTPS WebDAV (e.g. private Nextcloud) (#719)
- Feat(sync): WebDAV URL hint — fill a writable directory; the app creates `anx/` under it
- Feat(android): Long-press expands CJK selection to a word (Intl.Segmenter); selection handles remain freely draggable
- Fix(reader): Honor writing-direction setting for EPUBs that set writing-mode on body (e.g. vertical Japanese books) (#867)
- Fix(log): Silence Chromium iframe sandbox WebView warning that already had an ignore entry but failed exact match due to trailing period (#877)
- Ci: Upgrade lock-threads to v6 and use github.token so lock-closed-issues stops failing daily on long GITHUB_TOKEN secrets
- Feat(search): Add in-app search results with configurable search engine and display modes (#894)
- Feat(ai): Add configurable delay threshold for auto-summary when reopening a book (#922)
- Feat(ai): Make custom user prompts available in the Home AI tab for parity with reader AI (#853)
- Fix(bookshelf): Show book file format in detail metadata so users can see the extension inside the app (#910)
- Feat(network): Add global HTTP proxy support in advanced settings (#838) Thanks @dddXzz
- Feat(network): Add HTTP proxy connectivity test feature (#838) Thanks @dddXzz
- Fix(reader): Fix Android selection auto-page turn — continuous turns and missed turns when dragging across pages (#875) Thanks @addtion99
- Fix(l10n): Update Russian translation (#874) Thanks @Xapitonov
- Fix(ai): Avoid native WebView2 crash when running book content search on Windows (#978) Thanks @bazzdug-arch
- Perf(reader): Reduce Android reading-page scroll jank by deferring relocate during scroll (#914) Thanks @dddXzz
- Fix(reader): Restore reader keyboard focus after clearing text selection / closing context menu (#967, #966) Thanks @zyx-31415
- Fix(reader): Open selection menu on single-word long-press on Android (#990, #968, #900) Thanks @tobernguyen
- Fix(sync): Strip special characters (e.g. # @ $ %) from file names on import so WebDAV servers like Jianguoyun accept uploads (#989)
- Feat(appearance): Disable open-book animation, page transitions, and dialog motion when e-ink mode is on (#986)
- Fix(bookshelf): Make group rename more obvious with an edit icon (#972)
- Fix(ai): Preserve Gemini thought_signature across tool-call round-trips so thinking models work with tools (#977)
- Fix(reader): Page-turn keys clear selection and turn pages instead of panning while text is selected (#966)
- Fix(ai): Null-safe custom provider config parsing and clearer errors when required fields or response shape are invalid (#868)
- Fix(ai): Quick prompt chips insert into the composer for editing; long-press still sends immediately (#969)
- Feat(linux): Add Linux AppImage and tar.gz packaging via CEF (#952)
- Fix(ai): Make the Add Prompt button in AI settings full-width to match the surrounding rows
- Fix(ai): Fix AI settings showing a grey error screen on fresh installs and provider edits failing to save, by restoring generated AiProvider JSON serialization with lenient converters
- Chore(android): Target Android 16 (API 36) and upgrade to Google Play Billing Library 8 to meet Google Play requirements

- Fix(reader): 连续滚动模式下将过大图片限制在内容区域内，并保持图片比例 (#1001) 感谢 @mattuylee
- Fix(desktop): 关闭时立即隐藏窗口，并为资源清理设置超时，避免退出卡顿 (#1000) 感谢 @1Cookie2gavh
- Fix(log): 日志文件无法创建、写入、读取或导出时安全降级，避免应用卡死或异常 (#999) 感谢 @1Cookie2gavh
- Feat(ai): 新增内置 Requesty AI 服务，支持 OpenAI 兼容接口 (#994) 感谢 @1Cookie2gavh
- Fix(l10n): 修复繁体中文阅读统计中的天数复数显示 (#993) 感谢 @owgreen-dev
- Feat(reader): PDF 等固定版式书籍支持单/双页选择、连续滚动和缩放，并修复渲染器错误及阅读位置恢复 (#991) 感谢 @Serprogramming
- Ci(android): Play 商店 beta CI 现会将版本同步发布到 Closed testing（alpha）与 Open testing（beta）并设为 completed，测试者无需在 Console 手动发布即可下载
- Ci(android): Play 商店 alpha 上传至 internal 轨道时自动设为 completed，测试者无需在 Console 手动发布即可下载
- Fix(sync): 本地书库无未删除书籍时拒绝上传 WebDAV 数据库，避免用空库覆盖云端 (#911, #898 缓解)
- Feat(notes): 支持按书导出/导入笔记 JSON（含 md5/书名/作者指纹），便于跨设备迁移批注 (#898, #911 逃生舱)
- Fix(webdav): 跟随 301/307/308 重定向（vendored webdav_client），兼容 AList 等 302 策略 (#345)
- Fix(android): 新增可选设置以信任用户安装/自定义 CA 证书，便于私有 Nextcloud 等 HTTPS WebDAV (#719)
- Feat(sync): WebDAV URL 提示——填写可写入目录，应用会在其下创建 `anx/`

- Feat(android): 长按单字 CJK 选区通过 Intl.Segmenter 扩展为词语，仍可自由拖动手柄调整选区
- Fix(reader): 修复部分 EPUB（如在 body 上设置竖排 writing-mode）忽略写作方向设置的问题 (#867)
- Fix(log): 修复因句末句点导致精确匹配失败、未能屏蔽 Chromium iframe sandbox WebView 警告的问题 (#877)
- Ci: 升级 lock-threads 至 v6 并改用 github.token，避免 lock-closed-issues 因过长 GITHUB_TOKEN 每日失败
- Feat(search): 支持应用内搜索结果显示，可配置搜索引擎和显示方式 (#894)
- Feat(ai): 新增自动摘要延迟阈值配置，可控制重新打开书籍时的摘要触发时机 (#922)
- Feat(ai): 让自定义用户提示词在首页 AI 标签页中可用，并与阅读器 AI 保持一致 (#853)
- Fix(bookshelf): 在书籍详情元数据中显示文件格式，方便用户在应用内查看扩展名 (#910)
- Feat(network): 新增全局 HTTP 代理支持，可在高级设置中配置代理服务器地址和端口 (#838) 感谢 @dddXzz
- Feat(network): 新增代理连接测试功能 (#838) 感谢 @dddXzz
- Fix(reader): 修复 Android 选区跨页自动翻页的连续翻页与漏翻问题 (#875) 感谢 @addtion99
- Fix(l10n): 更新俄语翻译 (#874) 感谢 @Xapitonov
- Fix(ai): 修复 Windows 上书籍内容搜索触发原生 WebView2 崩溃的问题 (#978) 感谢 @bazzdug-arch
- Perf(reader): 优化 Android 阅读页滚动卡顿，滚动期间推迟 relocate (#914) 感谢 @dddXzz
- Fix(reader): 修复清除选区/关闭上下文菜单后阅读器键盘焦点未恢复的问题 (#967, #966) 感谢 @zyx-31415
- Fix(reader): 修复 Android 长按选中单字不弹出菜单的问题 (#990, #968, #900) 感谢 @tobernguyen
- Fix(sync): 导入时移除文件名中的特殊字符（如 # @ $ %），避免坚果云等 WebDAV 拒绝上传 (#989)
- Feat(appearance): 开启墨水屏模式时关闭开书动画、页面转场与弹窗动画 (#986)
- Fix(bookshelf): 分组重命名入口增加编辑图标，更加明显 (#972)
- Fix(ai): 修复 Gemini 工具调用时缺失 thought_signature 导致思考模型报错的问题 (#977)
- Fix(reader): 选中文本时方向键/翻页键先清除选区再翻页，避免页面平移 (#966)
- Fix(ai): 自定义供应商配置解析更空安全，并在必填项或响应格式异常时给出明确错误 (#868)
- Fix(ai): 快捷提示词芯片点击写入输入框以便编辑，长按仍可立即发送 (#969)
- Feat(linux): 新增 Linux AppImage 与 tar.gz 打包支持（基于 CEF）(#952)
- Fix(ai): AI 设置中“添加提示词”按钮改为占满整行，与上下设置项对齐
- Fix(ai): 修复全新安装时 AI 设置页灰屏、供应商增删改无法保存的问题（恢复 AiProvider 生成式 JSON 序列化并保留宽松解析）
- Chore(android): 目标 SDK 升级到 Android 16（API 36），并升级到 Google Play Billing Library 8，满足 Google Play 上架要求

## 1.14.0
- Fix(translate): Remove legacy Microsoft reverse-engineered translation service and migrate saved full-text translation preference to Microsoft Azure API
- Fix(l10n): Remove legacy Microsoft translation localization entries
- Feat(ai): Support separate AI reasoning content with lightweight collapsible thinking UI in chat and stream views (#787)
- Feat(reader): Add background image fit mode setting with cover and stretch options
- Feat(appearance): Add setting to toggle action button labels visibility in selection context menu
- Feat(reader): Add background image blur and opacity controls in reading settings (#753)
- Feat(tts): Add Narrator option to text selection toolbar to start TTS from selected text (#794) Thanks @deskangel
- Feat(tts): Add click to pause/resume TTS playback on currently reading text (#794) Thanks @deskangel
- Feat(tts): Add floating action button in reader for quick TTS controls (previous, pause/resume, next, stop) (#723)
- Feat(reader): Add Ctrl+[ and Ctrl+] page turning shortcuts on macOS, support Logitech Options+ mouse button mapping (#794) Thanks @deskangel
- Feat(ai): Add global AI RPM rate limiting in AI service layer
- Feat(ai): Add AI Provider Configuration Center with support for OpenAI-compatible, Claude, and Gemini protocols
- Feat(ai): Support multiple API keys per provider with round-robin rotation
- Feat(ai): Add provider-level reasoning_effort configuration with auto mode and advanced settings entry
- Feat(ai): Add provider test connection with streaming preview
- Feat(ai): Add AI chat display mode settings with adaptive, split, and popup options
- Feat(ai): Add resizable AI panel with drag to resize, sizes persisted
- Feat(ai): Add AI panel position settings (bottom/right) for non-popup modes
- Feat(ai): Add font size setting for AI chat via three-dot menu
- Feat(ai): Add quick model switcher in AI chat input bar (tune icon button)
- Feat(ai): Add model picker in provider detail page with showMenu dropdown after fetching
- Fix(ui): Fix context menu action buttons layout and icon color issues when labels are hidden
- Fix(reader): Fix background image effects not applying and switch reader background fill mode to cover (#753)
- Fix(reader): Fix RangeError crash when read theme color is null/invalid (#759)
- Fix(tts): Fix TTS type selection having no effect when changed in reading interface (#794) Thanks @deskangel
- Fix(tts): Fix incorrect reading position after modifying pitch or rate (#794) Thanks @deskangel
- Fix(tts): Fix crash when SystemTts speak() receives null text from WebView
- Fix(ai): Fix unable to use AI for full-text translation
- Fix(ai): Fix test connection using default provider instead of current provider
- Fix(ai): Fix AI crash prevention by adding guards for null webViewEnvironment on Windows
- Fix(ai): Fix type cast error when using Gemini AI with tools (#747)
- Fix(reader): Desktop resource lifecycle, WebView stability, and scroll UX optimization (#790) Thanks @yi124773651
- Fix(reader): Fix window close cleanup to properly stop server, dispose WebView2, close database, and destroy window
- Fix(reader): Add scroll debounce mechanism for smoother page turning experience
- Fix(reader): Fix image saving permission issue on Android 10+ devices by removing unnecessary storage permission requests (#793)
- Fix(reader): Disable WebView2 right-click context menu (back, reload, save as, print) on Windows (#746)
- Feat(tts): Add adjustable TTS speed, pitch, and volume settings with slider controls
- Feat(tts): Add system TTS engine selection with dropdown picker in TTS settings
- Feat(tts): Add TTS voice selection with language filtering based on device locale
- Feat(reader): Add long press to select text in EPUB reader for highlighting and note-taking
- Fix(reader): Fix text selection not working properly on Android devices
- Fix(reader): Fix crash when opening corrupted EPUB files with invalid metadata
- Feat(settings): Add reading theme customization with custom background colors and text colors
- Feat(settings): Add font size and line height adjustment in reading settings
- Fix(settings): Fix settings not persisting after app restart on iOS devices
- Feat(sync): Add WebDAV sync support for reading progress and bookmarks
- Fix(sync): Fix sync conflicts when multiple devices modify the same book
- Feat(import): Add support for importing CBZ comic book archives
- Fix(import): Fix PDF import failing for files with special characters in filename
- Feat(export): Add highlight and note export to Markdown format
- Fix(ui): Fix dark mode colors not applying correctly in some settings screens
- Feat(search): Add full-text search within EPUB books with result highlighting
- Fix(search): Fix search results not updating when switching between books
- Feat(collections): Add custom collections with drag-and-drop book organization
- Fix(collections): Fix collection order resetting after app update
- Feat(stats): Add reading statistics dashboard with daily/weekly/monthly views
- Fix(stats): Fix reading time calculation including background time on Android
- Feat(backup): Add automatic backup scheduling with configurable intervals
- Fix(backup): Fix backup file corruption when backup is interrupted
- Feat(ui): Add smooth page turn animations with customizable transition styles
- Fix(ui): Fix flickering when turning pages in fast scrolling mode
- Feat(accessibility): Add screen reader support for all major UI elements
- Fix(accessibility): Fix focus traversal order in settings menus
- Feat(i18n): Add Turkish, Romanian, and Ukrainian translations
- Fix(i18n): Fix missing translations for AI-related settings in all languages
- Feat(developer): Add debug logging toggle in advanced settings
- Fix(developer): Fix crash reports not including device information on Android 14+
