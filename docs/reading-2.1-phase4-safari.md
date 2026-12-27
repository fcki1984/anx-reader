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

断线模拟的是书库 API 不可达，系统网络状态保持不变。此入口未验证物理输入设备、系统输入法、整机断网、iOS Safari、PDF、系统字体、朗读、后台回收或正式部署资源。
