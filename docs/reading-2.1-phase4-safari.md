# 第四阶段 · macOS Safari 验证入口

## 问题界定

[Linux WebKit 检查](reading-2.1-phase4-webkit.md)已覆盖登录、中文 PDF、漫画、EPUB 及离线重开，也曾复现受保护字体请求失败。Linux WPE 使用的浏览器标识也可能含有 Safari 字样。确认系统 Safari 需要核对 macOS 运行环境、系统驱动和实际会话。**第一轮 macOS arm64 运行器容量不足，未启动系统 Safari。改用 GitHub 标准 macOS 15 Intel 运行器复测。**

[独立工作流](../.github/workflows/check-safari.yaml)使用 GitHub 托管的标准 `macos-15` 运行器和系统自带的 `/usr/bin/safaridriver`。它只需要仓库内容读取权限，无需签名、发布权限、外部书库、API 密钥或浏览器安装。测试临时启动 Vite 和 Dart 服务，只监听回环地址，用随机口令创建合成库。工作流安装项目依赖，不制作发布包，不运行模型。结束时删除浏览器会话并清理临时库。

## 如何运行

- 手动检查需要工作流文件已在仓库默认分支注册，并且目标分支含有相同路径及对应脚本。获得运行授权后可在 Actions 选 **Check Web Reader in Safari**，点击 **Run workflow**，选择目标提交所在分支。也可运行 `gh workflow run check-safari.yaml --ref 2.1`。需要仓库写入权限、允许 Actions 和标准 macOS 托管运行器。本地远端记录里默认分支为 `develop`，仅在 2.1 新增文件时可能看不到独立入口。
- 也可在已注册的构建工作流里用 `jobs.<job_id>.uses: ./.github/workflows/check-safari.yaml`。相对路径取调用方本次提交的版本，不要求单独执行第二次构建。调用方负责确定触发条件及是否将此项列入交付核对的依赖。
- 托管运行器需要有图形登录会话、允许 `sudo -n /usr/bin/safaridriver --enable`，且同一时间只有一个 Safari 自动化会话。如果系统版本或策略阻止启用，应保留失败日志，换有图形登录且开启 Safari 远程自动化的 Mac 复跑。

已允许 Safari 远程自动化的 Mac 可从仓库根目录执行以下命令。对应托管任务采用 Node 24.23.0、pnpm 12.31.0、Dart 3.14.2 和 Python 3。

```bash
pnpm --dir web_client install --frozen-lockfile
(cd server && dart pub get --enforce-lockfile)
EVIDENCE="$(mktemp -d)"
export EVIDENCE
echo "$EVIDENCE"
node scripts/cloud_browser_safari.mjs
```

## 验收证据

[脚本](../scripts/cloud_browser_safari.mjs)通过 WebDriver 点击按钮和输入，在已登录的网页中调用上传接口导入[含中文段落的 EPUB](../scripts/cloud_browser_epub_fixture.mjs)和两页合成 PNG 漫画。公开仓库的运行日志和附件只应使用合成内容。按本次提交核对以下结果。

| 检查 | 通过条件 |
| --- | --- |
| 登录与笔记 | 登录后出现书架，从书卡进入 EPUB。选中“渡口潮声”，点击“写想法”并发送。服务端仅返回一条选文、正文和位置均匹配的笔记。 |
| 断线翻页 | 临时 Web 代理中断发往书库的新 API 请求。点击下一页后，阅读位置变化，实际进度请求被中断，网页待传队列里保留同一本书和同一个位置。 |
| 重开与回交 | 离开网页，恢复连接并重开。核对待传进度已清空，直接读取服务端原始进度，确认与断线时一致。再验证原位置处于 Foliate 当前可见页。 |
| 漫画 | 分别验证第一、二页图片的解码宽度、可见状态和页码。服务端确认第二页进度后刷新，仍显示第二页。 |

查看运行日志中的 `sw_vers`、SafariDriver 版本和会话能力，再核对 `safari-reader-<运行尝试号>` 附件中的提交哈希、三条 PASS 记录和四张截图。附件保留七天，登录后失败时尽量保留失败截图。启动阶段若无附件，请检查工作流日志。

## 本地验证和局限

编译前完成 Linux 本地核对。Node 语法检查和 actionlint 1.7.7 通过。Linux 直接执行真实入口会明确失败。另用临时 WebDriver 适配器把同一脚本的命令转给 Playwright WPE WebKit 27.2，验证临时库、实际页面、网络中断、队列、重开与服务端断言。1440 × 900 下三项流程通过，记录和截图在审查目录 `evidence/phase34/safari/`，见 `static.log`、`linux-webkit.log` 和 `sim.sh`。该次 Linux 验证未触发 GitHub Actions。

第二轮 macOS 15 Intel 实际启动了系统 Safari 27.2。截图中四字选中，但 DOM Range 加合成事件未能打开选文菜单。脚本现用章节字形矩形计算屏幕坐标，发出 W3C WebDriver 鼠标拖选。必须出现真实选区，打开选文菜单，且云端唯一一条笔记对应精确 CFI。想法侧栏收起后等原页恢复再测离线翻页，以免把重排识别成翻页。同尺寸的 Linux WebKit 27.2、Chromium 158 均通过三项检查并保存四张截图，见 `candidate/safari-3/`。实际 macOS 结果以修正后对应提交的托管运行记录为准。

第三轮 06cc396a 已用 W3C 鼠标操作，第四轮 e4b44e7c 又增加了鼠标松开、点击观察和章节事件记录。两次真实系统 Safari 都能选中四字，仍未出现“写想法”。第四轮 `52107370151` 的 `safari-reader-1` 截图有蓝色选区，日志读到精确四字，但跟踪里只有初始章节，连按下和选区变更都没有。故障发生在保存之前，无法据此下结论说系统鼠标也一定失败，或只丢了松开事件。

### 如何核对拖选

- 临时服务先提供同一段合成文字。脚本用相同的 W3C 鼠标动作依次拖选顶层、普通 iframe 和仅允许同源的沙箱 iframe。每条 `WebDriver control` 单列当前会话是否为自动化、选中文本、焦点和浏览器事件。自动化鼠标也能生成可信事件，单凭 `isTrusted` 无法证明物理输入。
- 真实 EPUB 的 `EPUB selection trace` 和 `EPUB failure trace` 记录两个端点命中的元素、章节是否仍连在当前阅读器里、各层收到的事件。顶层另采样章节焦点、按下状态和选区端点，避免观察完全依赖章内回调。核对消息来自同一个阅读器窗口、同源、令牌匹配，再核对菜单和最终保存。对照页结果不会代替任何实际书库断言。
- 桌面精细指针按住时，浏览器也会将外层阅读视图和对应章节标成 `:active`。当章内没有鼠标按下回调时，阅读器仅在这次按住期间跟踪该状态。松开后若同一章节仍有焦点且存在选区，交给原来的 Foliate 逻辑处理可见范围和 CFI。正常事件、触屏和脚注保留原路径，未给书籍开启脚本权限。

本机 Linux WPE WebKit 27.2 受控拦截章节输入和选区事件后，旧版可重现四字保留且菜单超时。修正后保留相同拦截，真实鼠标拖选仍只报告一次正确选区，写入唯一笔记、离线重开补交、漫画恢复均通过。WebKit 普通输入和 Chromium 158 普通输入也通过。另在 WebKit 验证程序选择和按住鼠标 600 毫秒不弹出菜单，松开后显示，点正文可收起。日志和截图见 `candidate/safari-5/`。**此次修正仍待 macOS 系统 Safari 实测。** 若对照失败，先按最早丢失事件的窗口层级检查。若同一文档中完整观察到按下和松开，再按选区消息、菜单挂载、服务器笔记的先后顺序核对。

断线模拟的是书库 API 不可达，系统网络状态保持不变。此入口未验证物理输入设备、系统输入法、整机断网、iOS Safari、PDF、系统字体、朗读、后台回收或正式部署资源。
