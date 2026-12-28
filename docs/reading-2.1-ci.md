# 2.1 原生交付和跨端验证

## 问题界定

Android 和 Windows 按新用户首次安装验收。两端都须能离线阅读，也能登录同一座独立云库。云库和本机库各自保存进度。安装包检查不下载、不运行旧版。书籍、笔记和会话是否能从服务器恢复，另在隔离环境验证。

开发中只验证改动和直接受影响的路径。复用同一代码上有效的检查记录。只在发布前或确有必要时做一次全量回归。编译与发布前分别核对计划，核对本身无需把测试重跑一次。

## 当前验收平台

| 平台 | 要检查什么 |
| --- | --- |
| Android | 保留 Flutter 阅读交互、跨库和离线回归，构建后核对四个 APK 及发布签名。用户在手机上实际使用后反馈。模拟器只用于定位问题。 |
| [Windows](../scripts/windows_install_test.ps1) | 全新安装 EXE，创建本机库，核对漫画阅读、退出码、ZIP 版重开、登录云库和离线返回。另测桌面长会话。托管系统和实际 Windows 11 分开报告。 |
| 浏览器 | 托管 Chromium 和[本地 Linux WebKit](reading-2.1-phase4-safari.md)都需通过。现场验收使用待部署镜像的编译产物。 |

从 2.1.1 起，Android 模拟器默认关闭，不列入编译和发布验收。跳过模拟器不跳过网页、Windows、同步、签名或包内容检查。安装门槛和 APK 架构保持不变。早期彩排的时间顺序和范围调整见[逐项复核](reading-2.1-prebuild.md)。

## 必须走通的操作

1. [本机与云库](../test/service/cloud_sync_test.dart)用合成书籍和各自独立的客户端目录，检查登录、下载、断线续读、重连、切库与恢复。单机库和云库各自保持阅读位置。
2. Windows 的 EXE 和 ZIP 分别限制外发，另给 WebView2 单独的临时目录。安装版生成数据库后加入[合成内容](../scripts/install_fixture.py)，从真实窗口打开漫画，退出和便携版重开均查页码。[登录检查](../scripts/windows_cloud_test.py)覆盖空库、重新登录、网页引擎打开书、离线返回本机库与配置目录隔离。
3. [离线接力](../test/service/sync_handoff_test.dart)用两份独立数据模拟手机和电脑，核对双方离线编辑后重连合并。[浏览器接力](reading-2.1-phase34-handoff.md)另用真实页面读写，验证服务端直接交付的数据。在记录中区分客户端身份、模拟器与真机。
4. [浏览器](../scripts/check_web_reader_assets.mjs)运行类型检查、单测、构建和真实浏览器检查。使用系统 Chrome 和独立安装的 Playwright Core 驱动，检查新书库的首页、偏好与伴读资料冲突、稍后保存的服务、电脑同步后发出的模拟对话及 OCR 请求。另用日常导入生成书目，经过手机、网页与电脑后在空目录恢复备份。四项流程各自检查成功标记，不能用未选中或跳过的结果过关。对照候选镜像复核登录、实际打开书、选文、笔记和跨端续读。
5. [交互回归](reading-2.1.1-verification.md)核对键盘收起后的面板尺寸、草稿和光标、返回顺序、遮罩和下一次独立翻页。另看[会话基准](../test/benchmarks/chat_baseline.dart)的会话、滚动、草稿、消息数量、切换用时和帧耗时。

## 手机反馈和可选排查

- 真机反馈优先看常读的 EPUB 能否打开、退出半途反向是否留在原句、目录快速切换、收键盘看长回复、锁屏朗读及重开续读。无需等待反馈才出包。
- 确需排查时才手动勾选 `run_android_smoke_test`。保留 [API 36、37 诊断](../scripts/android_smoke_test.sh)、[离线与云库切换](../scripts/android_cloud_test.py)及 Android → Windows → Android 的接力脚本。可选作业独立记录结果。未运行或中断都不记为通过。已经证实的应用缺陷仍须处理。

## 交付检查

- [工作流](../.github/workflows/build-fork-android-windows.yaml)在 `2.1` 分支手动运行，关闭自动发布。使用仓库已有的发布签名，缺签名直接失败。上传诊断仅允许指定的合成截图、步骤和指标，不上传密码、原始 logcat 或读屏 XML。
- `android-artifacts` 和 `windows-artifacts` 是中间产物，单独出现时不能发布。两端都勾选时，`verify-delivery` 等待 Android 签名打包、Windows 新装及网页交接完成。[验包脚本](../scripts/verify_fork_artifacts.py)核对四个 APK、一个 EXE 和一个 ZIP。检查 APK 签名、包名、版本、架构、内置版本、PDFium 和媒体资源，核对安装版与便携版文件。
- 发布前重新核对同一提交的计划、测试证据、六份附件和 SHA-256。存在未获接受的缺项时保留草稿。
