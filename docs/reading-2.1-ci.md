# 2.1 原生交付与覆盖升级彩排

## 问题界定

用户要在 2.0.17 上直接升级，断网还能读原书，原有进度和笔记不能丢。旧工作流允许缺少签名时回退到调试证书，签名命令失败也能通过。覆盖验证截至 2.0.16，Windows 只查打包目录，单平台成功也存在直发入口。

本文保留早期彩排的时间顺序。后续构建结果及修正见[逐项复核](reading-2.1-prebuild.md)。以下为当前发布标准。

## 当前验收平台

| 平台 | 要检查什么 |
| --- | --- |
| Android 16（API 36） | 新装、2.0.17 断网升级、本机库和云库切换、进度补交、Android 与 Windows 接力、阅读全流程、Markdown 编辑、输入法、目录手势、朗读和锁屏。 |
| Android 17（API 37） | 新装和运行签名包、输入法开合与反向、弹层和目录实滑、后台和锁屏朗读。Google SDK 的镜像包名为 `android-37.0`，启动后必须实际报告 SDK 37。 |
| Windows | 安装版与便携版、覆盖升级、离线阅读、连接临时云库、跨端接力、长会话和窗口切换。托管系统和实际 Windows 11 桌面分开报告。 |
| 浏览器 | 托管 Chromium 和本地 Linux WebKit 都需通过。现场验收还要用同一候选镜像的编译产物。 |

Android 常规及专项都只测 16、17。覆盖升级的旧应用版本与模拟器系统版本是两件事。原有安装门槛和 APK 架构保持不变。早期报告中 Android 13 至 15 的结果只供排查。macOS 不参与交付流程，单独的 Safari 诊断保留手动入口。

## 公开基线

此前已从 [2.0.17 公开发布页](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.17-0fd9f98)取得下表三件旧包。此前匿名读取 GitHub 公开元数据，标签所指提交为 `0fd9f98ef7e8d3eb11a19fa99110b6ff327c190a`。发布条目公开且非预发布，四个 APK、EXE 和 ZIP 都为 `uploaded`。下表三件旧包的 SHA-256、下载地址与发布记录一致。

| 样本 | SHA-256 |
| --- | --- |
| Android x86_64 APK | 90827a69043efa3ce5d631b35120764733f419ee72413ced9c9794f54e812063 |
| Windows EXE | 61bf83e475dd65ec181ea19aa1ba828f8242929c3b2391950e1ffb9d66e8ca4e |
| Windows ZIP | c5fdd015079e801f2bedb7043020bf90770ab18dbaf824d69423412d264d508b |

- 原 APK 的包名为 `com.anxcye.anx_reader`，版本 `2.0.17+6865`。apksigner 验证 v2 签名通过，唯一签名证书的 SHA-256 为 `8d1d12774f4f86a24c4b040581d7b4a1b4cc4e363e0d782acbda17d3f61a17df`。
- Windows 原 ZIP 通过 CRC。主程序的公司名 `com.anxcye`、产品名 `anx_reader` 决定默认存储目录。原版与当前 Inno 脚本都沿用 `32610E5D-B613-420A-B68F-A57E2102BCE3`。旧 EXE 与原 ZIP 内的主程序均未包含 PE 证书表，Windows 沿用原版的未签名安装方式。实际安装、Authenticode 结果与注册表仍待验证。

## 获准构建后的检查

[手动工作流](../.github/workflows/build-fork-android-windows.yaml)沿用默认分支已有的输入格式，运行分支须选 `2.1`。只有读取仓库的权限，`publish_release` 设为真会拒绝执行。保留双平台、模拟器和会话基准的默认勾选，版本后缀留空。最终版本取 pubspec，构建号为其基数加本次 Actions 运行序号。只选单平台或跳过模拟器会缺少最后的六件套核验，不能当作完整交付。

`android-artifacts` 和 `windows-artifacts` 是候选包，测试失败时也可能已上传。重跑生成候选包的作业会覆盖同名附件。仅当 Android 模拟器矩阵、跨端接力、Windows 升级、Chrome 迁移都成功时，`verify-delivery` 才按名称取回两组候选包。校验内容和六个精确文件名后，作业摘要列出提交、版本、Android 证书摘要、Windows 未签名状态及六个文件的 SHA-256，另存独立核验报告 `package-report-<重跑序号>` 与六件套 `verified-<版本>-<构建号>-attempt-<重跑序号>`。复核本次作业状态与序号后再取件。该附件不创建 Release。仓库另有由 `v数字.数字.数字` 等标签推送触发的[上游发布流程](../.github/workflows/build.yaml)。本手动作业不生成或推送标签。

| 关卡 | 自动核对 | 待单独验证 |
| --- | --- | --- |
| [APK 与附件](../scripts/verify_fork_artifacts.py) | 逐包验签、包名、版本、架构、内置版本、PDFium 和媒体资源。构建号须大于 6865。最终重新下载四个 APK、Windows EXE 和 ZIP，列出本次提交和六份 SHA-256。 | 真实新包的签名及兼容性。旧版四种架构互换安装和物理真机未覆盖。 |
| [Android](../scripts/android_upgrade_test.py) | API 36 在一次性模拟器关闭蜂窝与 Wi-Fi，确认没有默认网络。在 2.0.17 经分享导入合成三页漫画，删除下载区原件，翻到第二页。直接 `adb install -r`，核对安装后的版本号与本次构建号、升级提示、列表偏好、重启后再次打开仍在第二页。另保留新装检查及可选更早版本升级链。 | 尚未实跑。需检查读屏标签、网络状态、文件位置与读书截图。真机生命周期、WebView 和系统差异需另报。 |
| [Windows](../scripts/windows_upgrade_test.ps1) | 独立托管作业拒绝已有数据或安装。旧安装版创建真实数据库后加入[合成书、笔记和时长](../scripts/upgrade_fixture.py)。从窗口查找合成封面，打开第 2 页。新安装程序自行找到旧目录，校验同一卸载记录、版本和可执行文件，并用 Authenticode 检查安装程序和主程序延续未签名状态。升级后翻至第 3 页，ZIP 版重开同页。窗口像素只在内存处理。安装版再经过登录、空库重启、重新登录、两库 EPUB 阅读和离线返回。 | 真实 Windows 包尚未实跑。需要可交互的托管桌面、可用的 WebView2 与生效的防火墙。窗口、配置目录和阅读位置任一证据缺失都会失败。 |
| [临时云库](../test/service/cloud_sync_test.dart) | Linux 用旧 TXT 合成库、回环服务、本地模拟模型、原生手机与电脑数据目录和真实 Chrome 核对接力及二次备份恢复。要求出现结束标志，跳过测试不会被计为通过。另保留 Android 模拟器 → Windows Flutter 测试 → Android 模拟器的合成记录接力。 | 需要另验两台已安装的正式客户端和浏览器同时登录一个隔离测试库的完整流程，包括断网重连与切库。 |
| [Web 静态资源](../scripts/check_web_reader_assets.mjs) | 在 Linux 执行网页单测、类型检查与 Vite 构建，用临时 Dart 服务对实际 `web_client/dist` 检查七张分享背景、思源宋体和 18 张阅读纸张。每条响应都比较状态、类型和原文件字节。 | 本地只验开发服务和插件登记的资源，正式构建结果仍待 CI。 |
| [本地 WebKit](reading-2.1-phase4-safari.md) | 使用候选镜像的服务端和网页，在 Linux WebKit 通过中文 EPUB 真实拖选、笔记写入、断线续传、另一浏览器续读与漫画恢复。 | 交付脚本另核对候选摘要与日志。未实测 Mac 的系统 Safari。 |
| [追加动效检查](reading-2.1-interactions.md) | API 36、37 连接系统输入法、真实返回手势与书内 WebView，核对目录快慢开关、短滑、遮罩、原句和下一次独立翻页。Windows 单独检查目录、窄屏、缩放、键盘焦点、AI 二级窗口与 PDF 重排返回。 | 必须看到手势步骤完成并核对位置。Windows 中的键盘与尺寸由组件测试驱动，不代替实体显示器及实体手机感受。 |
| [会话基准](../test/benchmarks/chat_baseline.dart) | 动画关闭时先等异步历史记录与输入框就绪，等待计入原耗时，保留原会话、滚动、草稿、消息数量、图像和引文断言。 | Android Debug、Windows Profile 基准未实跑。 |

## 托管作业准备与复跑

- 手动触发要求默认分支已有同路径的工作流，触发时明确选择分支 `2.1`。通过网页运行需要有对应仓库的 Actions 操作权限。通过 GitHub CLI 触发需要调用者对该仓库有 `Actions: write`，只读查询使用 `Actions: read`。作业内部的 `GITHUB_TOKEN` 仅请求 `contents: read`，检出后不保留凭据。同次运行的附件由 Actions 内置工具传递，无需另配个人令牌或发布权限。
- Android 签名仅需 `KEYSTORE_BASE64`、`KEYSTORE_PASSWORD`、`KEY_PASSWORD`、`KEY_ALIAS` 四个仓库秘密，在取依赖和代码生成后交给单独步骤。包生成后即使前一步失败也会清除临时签名文件。版本号、签名证书摘要和产物摘要可公开核对。本地没有读取或验证秘密值。
- Ubuntu 依赖仓库指定的 Flutter、Zulu JDK 21、Android SDK Build Tools 的 `aapt2` 和 `apksigner`、Python 3.11 以上、KVM、Google APIs x86_64 模拟器和 Google Chrome。网页使用 Node 24.23.0、pnpm 12.31.0、锁定的网页依赖与 Python 3。服务端按锁文件还原。Windows 的独立测试作业指定 Dart 3.14.2。
- Windows 编译需要 Flutter 桌面工具链、7-Zip 和 Inno Setup 6。已有编译器时直接使用，缺少时由 Chocolatey 安装并复查路径。服务端回归在该步骤优先使用应用随附的 SQLite。安装升级另用 Python 3.12、pywinauto 0.6.9、psutil 7.0.0、PowerShell 7.4 以上、可交互桌面、WebView2 与已启用的系统防火墙。旧版下载可重试三次，摘要不符直接停止。
- Android 上传限定的合成截图、测试步骤和渲染指标，不附原始 logcat 或读屏 XML。浏览器临时密码由测试服务生成，避免命令行和失败输出携带密码。Android 诊断保存七天，Windows 升级、Web 资源和 Chrome 迁移各有作业摘要。其余候选、接力 JSON、基准、核验报告和成品沿用仓库附件保留时间。所有设备和服务从一次性合成样本开始。
- 重跑失败作业时，已成功的上游候选沿用同一次运行的附件。重新生成候选或接力数据时同名覆盖，六件套和验签报告按重跑序号区分。只接受通过当前运行全部关卡的六件套。缺少任意实际安装、签名或浏览器证据时，按对应关卡复核，不能把模拟结果作为实测通过。

## 离线复查

本轮本地证据位于 `/root/anx-reader-2.1-review/evidence/phase34/ci`，包含 `public-baseline.log`、`static-checks.log` 与 `rehearse.log`。后两项有同名脚本可重跑。检查使用 Python 3.13、Android Build Tools 36.0.0、actionlint 1.7.7 和 PowerShell 7.5.4。运行静态检查仅解析 PowerShell，不执行安装或打包。

- actionlint、Bash、全部相关 Python 包括内嵌代码、PowerShell 解析及差异空白检查通过。Dart 分析仅有原先的 `material.dart` 弃用提示。
- 模拟运行序号 1 时解析为 2.1.0+6901。错误分支、直发请求、无效后缀、版本溢出均被拒绝。
- 公开 APK 与 ZIP 正向检查通过。反例覆盖错架构、错版本、错证书、缺包、构建号回退及断网证据缺失。使用冻结版建表语句创建临时数据库后，第二页与第三页检查通过，重复写入、过期进度与丢笔记均被拒绝。

## Android 已安装签名包的临时云库检查

[API 36 脚本](../scripts/android_cloud_test.py)接在[离线升级](../scripts/android_upgrade_test.py)之后，仍用同一份 x86_64 签名 APK 和原来读到第 2 页的本地漫画。该脚本仅允许 GitHub 托管的 API 36 模拟器运行，保持飞行模式、关闭蜂窝和 Wi-Fi，确认没有默认网络。

1. 使用[共用测试服务](../scripts/upgrade_cloud_fixture.py)在临时目录启动空的 Dart 云库。另生成一册合成三页漫画，先留在服务数据目录外。服务只监听操作系统分配的 `127.0.0.1` 端口。用 `adb reverse --no-rebind` 连接模拟器回环地址。现有 `CloudSyncClient.isValidServerUrl` 和 Android 网络配置允许该地址，不增加明文例外或改动认证。
2. 从「设置 → 同步」填写地址。在向密码框输入之前核对实际地址、应用包名、密码框属性和焦点。预览时确认零本、零字节，选择下次启动打开云库，跳过复制。检查仅登记一台 Android 设备，重启后要求界面显示空书架、服务端收到成功的首次拉取，书、笔记、时长和文件均为空。在同步设置中打开本库的 CBZ 文件传输，停下应用并再次确认空库。此时才从服务端导入合成漫画。重新打开后要求云书架只显示新书、看不到本地书，下载并打开第 1 页。
3. 强制停止应用，移除并检查转发，确保先前的 HTTP 和事件流不能继续传输。重启后从缓存打开第 1 页，离线翻至第 3 页，再重启验证仍在第 3 页。临时云库的只读查询必须证明位置仍未变化。重建转发、启动应用，等待自动同步，核对云端 `cbz:1:3:3:0` 和 100%。选择下次启动打开本机库，再次确认本地原书仍能打开第 2 页，云库仅一册且仍在第 3 页。
4. 登录期间不采集 logcat 或保存账户画面。随机一次性密码通过标准输入分别交给测试服务和 adb 已聚焦的密码框，不传给主机命令行、不写入报告。脚本清理端口转发和服务目录，恢复模拟器网络。`android-smoke-diagnostics-36` 中的 `android-cloud-checks.txt` 记录最后执行步骤，`android-upgrade-cloud-*` 仅保留合成书的阅读截图。重跑时从 API 36 作业开始，以重新生成升级前的本地样本。

升级后找回的旧资料包括由旧签名包实际导入并保存的本机原书、页码和书架偏好。Android 的旧主题记录在应用私有数据库目录，签名包的这条路径不注入私有文件。Windows 另验旧主题记录。实际界面、输入法、权限、回环连接、断线补交、应用重启与清理仍待托管模拟器验证，物理设备另验。

## Windows 已安装客户端的临时云库检查

[升级脚本](../scripts/windows_upgrade_test.ps1)在一次性 GitHub 托管的 Windows 桌面上运行。准备阶段下载固定摘要的旧安装包和作业依赖。运行时给安装版、ZIP 版的主程序分别加临时出站阻止规则，保留回环通信，结束时移除规则。给 WebView2 设置仅回环直连的代理参数，独立设置子进程的 `TMP` 和 `TEMP`。不修改整机网络，第三方浏览器组件的所有后台流量仍需在 Windows 实测。

1. 在旧版首次建库后，脚本按冻结版 `TopicRecordStore` 的 v1 格式加入一条本机主题记录，含问题、两项搜索词和心得。升级与 ZIP 回读通过后，[界面脚本](../scripts/windows_cloud_test.py)从「设置 → AI → AI 会话管理 → 更多 → 主题记录」打开记录，逐项核对内容。此样本检查缺少原始书籍时仍能找回保存的资料，未覆盖原文跳转。随后启动[临时 Dart 服务](../server/tool/windows_cloud_fixture.dart)。它用新目录、随机一次性密码和操作系统分配的 `127.0.0.1` 端口跑服务端登录、同步及文件处理。密码经标准输入传给服务，界面输入后清空剪贴板。该准备步骤只给新库预设更新检查时间，选库、认证与同步均通过安装版操作。
2. 从「设置 → 同步」输入并回读回环地址，填写密码，预览 0 本，选择下次启动打开云库，跳过复制。核对独立数据库、偏好作用域和服务端设备令牌摘要。完全退出再启动，要求新进程完成首次拉取且界面显示空书架，客户端与服务端均无原书、笔记或时长，且本机原库仍在，云库目录没有旧主题记录。再次登录后必须沿用同一台设备并更新令牌。
3. 空库验证通过后，单独向临时服务添加合成 EPUB。重启安装版，要求新会话能同步并打开这本书。检查实际 WebView2 浏览器子进程的 `--user-data-dir` 正好指向 `TMP/anx-cloud/<书库标识>` 或其 `EBWebView` 子目录，并且应用数据库写入 EPUB CFI。服务端导入的书初始位置为空。最迟到下次启动时必须收到本次阅读产生的进度或完整同步请求，云端数据库的位置应与客户端 CFI 逐字一致。切回本机，确认保留云库登录，关闭并清理临时服务。安装版必须能离线打开原漫画第 3 页，保留文件、笔记、时长与列表偏好。最后只给本机加入另一册合成 EPUB，要求能读到 CFI 且 WebView2 使用 `TMP` 或 `TMP/EBWebView`。
4. 出错时查看 `windows-upgrade` 步骤日志中最后一条 `PASS` 和失败的操作名。临时服务只为登录、拉取、提交、进度、状态和事件请求输出固定接口名与 HTTP 状态码。界面查找超时会带上可访问性节点数。登录过程不上传截图、数据库、用户目录、密码或令牌。复查需从全新的托管作业开始。

本地证据在 `../anx-reader-2.1-review/evidence/phase34/ci/windows/`。准备好 actionlint、PowerShell 和服务端 Dart 依赖后，在仓库根目录分别用 Bash 和 Python 运行该目录中的 `static.sh` 与 `rehearse.py`。`static.log` 记录工作流、PowerShell、Python、依赖关系和 Dart 检查。`rehearse.log` 记录 Linux 合成回环服务的预览、登录、旧令牌失效、导书与停服，以及错库、凭据串库、非空库和错误路径的拒绝结果。另用合成控件核对隐藏项、合并标签与预填地址的识别。客户端状态和浏览器路径由合成样本提供。未启动 Windows 或工作流，尚需核对托管桌面的 Flutter 可访问性、焦点、剪贴板、网络限制、真实安装与 WebView2 子进程。

## 本次复核证据

`../anx-reader-2.1-review/evidence/phase34/ci/recheck/` 收录本次的 `release.log`、`static.log`、`final-static.log`、`rehearse.log`、`windows.log` 和 `roundtrip.log`。在仓库根目录用 `python3 -B ../anx-reader-2.1-review/evidence/phase34/ci/recheck/roundtrip.py` 重跑共用回环服务测试，需服务端已解析的 Dart 依赖及 PyYAML。它用两套空临时目录模拟手机与电脑，预览、登记设备、拉取空库、服务端导入、回传阅读进度均走真实回环接口，模拟客户端用合成文件和数据库。反例检查缺少注册、错误书名、空库混入书籍、过期回执和客户端与服务端位置不一致。此前 `android/offline.py` 对应旧版命令行预置书籍的流程，当前使用 `recheck/roundtrip.py`。真实安装版、托管界面、新成品、签名秘密可用性和公开发布仍未验证。

## 托管路径末次离线核对

证据位于 `../anx-reader-2.1-review/evidence/phase34/ci/runner/`。下列脚本从仓库根目录执行，使用已缓存的依赖和旧版公开包。本次没有查询远端、读取令牌或签名秘密、触发工作流、构建或发布。

| 本地证据 | 通过范围 |
| --- | --- |
| `static.log`、`native-static.log`、`windows-static.log`、`runner.log` | 两份工作流经 actionlint 检查，所有 Windows 内联步骤经 PowerShell 解析，引用路径存在且可加入版本库。模拟缺签名环境会拒绝执行。核对了附件范围与重跑条件。模拟 Safari 缺完成标志、缺截图或驱动失败全部被拒绝。六件清单与摘要数量用占位文件检查，额外文件被拒绝。Dart 分析仅有已有的 Material 弃用提示。 |
| `dependencies.log`、`typecheck.log` | 在空临时目录使用缓存、禁止安装脚本，离线还原 301 个网页包与服务端依赖，两份锁文件未变。`tsc --noEmit` 通过。 |
| `assets.log`、`safari-init.log` | Vite 开发入口及插件登记的临时文件经 Dart 回环返回，26 个资源类型及字节匹配。将分享背景截短后正确报错。另验证 Safari 使用的一次性密码能在内存获取，失败输出不回显密码。 |
| `rehearse.log`、`windows.log`、`roundtrip.log` | 重新用缓存的 2.0.17 样本验签和核对摘要，验证构建号、分支、发布开关、错误证书和原库丢笔记等反例。两套独立合成目录通过真实回环接口完成空库登录、首轮拉取、导入、进度回执及混库、陈旧回执反例。 |

这一轮离线核对没有执行 `pnpm build`、制作安装包、运行托管作业或访问真实书库。该轮后的平台范围按本文开头更新，实际结果按后续各轮记录。

## 首轮托管复核

按[编译前核对末节](reading-2.1-prebuild.md)修复环境和产品问题。原生包签名检查已用 SDK 36.0.0 和 37.0.0 对同一份公开 2.0.17 样本验证。Windows 仍执行完整服务端测试，另在 Linux 配齐 PDF、OCR 与 MOBI 工具，依赖缺失不能误记成功。macOS 15 改用标准 Intel 机器检查系统 Safari。新结果以各轮实际提交为准。


## 追加交互核对

Windows 的阅读与面板作业各自加入随实际发布程序打包的 PDFium 和 SQLite 目录。运行器各步骤的临时 PATH 不互相继承。Windows 上的 PDF 重排要保留滚动位置，普通按钮、输入区、菜单和抽屉分别验证 Esc 顺序，关闭动画时重复操作。第三次运行与其余修正见[逐项复核](reading-2.1-prebuild.md)。
