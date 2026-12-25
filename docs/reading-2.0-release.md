# Anx Reader 2.0 发布与验收

当前正式版为 [2.0.17](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.17-0fd9f98)。建议先备份书库和设置，再覆盖安装。后续 2.0.x 继续完善 Android 和 Windows 的书籍与漫画阅读，2.1.x 增加并完善 Web 阅读端，详见[开发路线](roadmap.md)。

## 2.0.17 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.17-0fd9f98) · [应用提交](https://github.com/fcki1984/anx-reader/tree/0fd9f98ef7e8d3eb11a19fa99110b6ff327c190a) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/51812572387) · [19 项逐条核对](reading-2.0.17-verification.md#发布前核对) · [长会话复测](reading-2.0.17-chat.md)

第 112 次构建的 4 个 APK 和 2 份 Windows 文件已发布，应用代码冻结于 `0fd9f98e`。Android 13～16 模拟器通过安装、后台锁屏朗读与 API 36 侧滑返回/输入法复焦；Android 14 通过 19 条签名覆盖升级路径（含 2.0.16 直升）及 34 项集成测试（含真实 WebView `epub_motion_test.html`、双语/卷页与聊天/想法 Markdown 编辑）。跨端样例完成 Android → Windows → Android 三段接读。Windows 通过 661 项常规回归、原生 SAPI 语音与关窗验证，并完成 6 组 Profile 长会话复测（纯文字与图文切换 0 帧栅格超预算，带出处 53 / 29 帧均低于 2.0.16）。Android 14 Debug 长会话基准脚本因模拟器开启 `disable-animations: true` 下未等异步历史加载完成而缺跑，不影响应用本体功能，已获用户明确接受后发版。物理真机交互手感、保留观察的 `status_bar.dart` / `page-curl.js` / `ClipRSuperellipse` 三项及实机流畅度由用户升级后继续验收。

## 2.0.17 下载校验

安装版本为 `2.0.17+6865`，Android 包名 `com.anxcye.anx_reader`，APK 签名证书 SHA-256 为 `8d1d12774f4f86a24c4b040581d7b4a1b4cc4e363e0d782acbda17d3f61a17df`（v2 签名，与 2.0.16 一致）。Windows 为 x64，安装版应用标识保持不变（`{32610E5D-B613-420A-B68F-A57E2102BCE3}`），便携版主程序版本为 `2.0.17+6865`，安装版和便携版均未签名。公开前核对了草稿附件的名称、大小和摘要，并核对了 arm64 APK 与 Windows ZIP 内全部 108 份 `foliate-js` 资源；公开后从六个公开下载链接重新取回完整文件，与构建产物逐个核对一致。

| 安装文件 | SHA-256 |
|---|---|
| Anx-Reader-android-2.0.17-arm64-v8a.apk | `bc6a90822d5be64c21396d7cf19fdd97ecb09bbb249c3966a5ab9564135d07e0` |
| Anx-Reader-android-2.0.17-armeabi-v7a.apk | `01fd6ee283dcc583cf49cc1147c1212742ceeaebd1b54ee7fccfffb3e890445e` |
| Anx-Reader-android-2.0.17-x86_64.apk | `90827a69043efa3ce5d631b35120764733f419ee72413ced9c9794f54e812063` |
| Anx-Reader-android-2.0.17-universal.apk | `7cd9005f5fbe392e91b2b4c4aa5c88e2c9033349c72a0f8aa81f8f6cd800ac38` |
| Anx-Reader-windows-2.0.17.exe | `61bf83e475dd65ec181ea19aa1ba828f8242929c3b2391950e1ffb9d66e8ca4e` |
| Anx-Reader-windows-2.0.17.zip | `c5fdd015079e801f2bedb7043020bf90770ab18dbaf824d69423412d264d508b` |

## 2.0.16 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.16-11b2614) · [应用提交](https://github.com/fcki1984/anx-reader/tree/11b2614767c3669a20a1daaee5a3233a11756822) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/51105008039) · [10 项逐条核对](reading-2.0.16-verification.md#发布前核对) · [长会话复测](reading-2.0.16-chat.md)

第 106 次构建的 4 个 APK 和 2 份 Windows 文件已发布。Android 13～16 模拟器通过安装和朗读，Android 14 通过 18 条覆盖升级路径，包含 2.0.15 直升。跨端样例完成 Android → Windows → Android 接读。Windows 通过 516 项常规检查、原生语音和退出验证。两个平台各完成 7 项长会话测试。带出处会话切换仍可能不够流畅，开书、目录和键盘的真机体验另验。

已有标准 WebDAV 可继续用。旧 Manager 数据库停止写回，升级各端前先在旧版同步和备份。仅有旧库时可先预览再选择是否迁移。指定主设备或移除设备需要强 ETag 和条件写入。详见[升级说明](reading-2.0.16-verification.md#升级时怎么看)、[传输实测](reading-2.0.16-webdav.md)和[轻量自托管 WebDAV](../deploy/webdav/README.md)。

## 2.0.16 下载校验

安装版本为 `2.0.16+6858`，Android 包名 `com.anxcye.anx_reader`，APK 签名证书 SHA-256 为 `8d1d12774f4f86a24c4b040581d7b4a1b4cc4e363e0d782acbda17d3f61a17df`。Windows 为 x64，安装版应用标识保持不变，安装版和便携版均未签名。公开前核对了草稿附件的名称、大小和摘要。公开后从六个下载链接重新取回文件，与构建产物逐个核对一致。

| 安装文件 | SHA-256 |
|---|---|
| Anx-Reader-android-2.0.16-arm64-v8a.apk | `b1d47d2c3c928c084445c96d6ffa6ecf52c7ad7353174ef8cded41d3d1fcb7cc` |
| Anx-Reader-android-2.0.16-armeabi-v7a.apk | `45a5c4b3a17c6fc17b9c87eec4ce6713fe708a34d8b50b78de5f7511b275ee8d` |
| Anx-Reader-android-2.0.16-x86_64.apk | `f8a68bf5b605c8e29188d31e2352e60030f64bdf19d1f94d846d607a2380cbf3` |
| Anx-Reader-android-2.0.16-universal.apk | `af9ed726457f194450ccabb507b20c615b9c13a91f7361afcfd7f5271e1a7711` |
| Anx-Reader-windows-2.0.16.exe | `80b712c6b798ed56cee4ffe487968e164d73b975ebd84d51d83e1d61dedfbd9c` |
| Anx-Reader-windows-2.0.16.zip | `955c3c0354584f7f5bb1d0af7a97db226d00e470947602708a20efe6d30282f8` |

## 2.0.15 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.15-5c02fb2) · [应用提交](https://github.com/fcki1984/anx-reader/tree/5c02fb2c76c73d69f5221f6fa07bf7e7a7646b5c) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50986668149) · [78 项和 6 项补查](reading-2.0.15-plan.md#发布前核对) · [长会话复测](reading-2.0.15-chat.md)

第 104 次构建未发布。修复 Markdown 提示遮挡发送键后，第 105 次在 Android 14 模拟器复测两处输入、32 项集成测试及 17 条签名升级路径。Android 13 下载依赖时限流，同提交补跑通过。Windows 常规回归 527 项通过，另验系统语音、关窗和长会话。Android 模拟器与 Windows 使用同一套样书完成往返。实体机体验由用户继续验证。

### 2.0.15 下载校验

4 个 APK 均为 2.0.15（6856），沿用原证书 v2 签名。Windows 安装包沿用 AppID，便携版主程序为 2.0.15+6856。两份 Windows 文件面向 x64，均未签名。公开前检查草稿内 6 个附件的文件名、大小和 SHA-256，公开后从下载链接回读完整内容复核一致。

| 文件 | SHA-256 |
|---|---|
| Anx-Reader-android-2.0.15-arm64-v8a.apk | `cad37e885b44efd4cd9a4173b75e347953f36ce316ed84766a2080652ec637f0` |
| Anx-Reader-android-2.0.15-armeabi-v7a.apk | `02c8c9b5502e361c472a15120393f5ccd4fdafd395adb456f8ff242c5774ac49` |
| Anx-Reader-android-2.0.15-x86_64.apk | `699c69f130578714f6dc002dc2f8e0ba01925f202fdeba7db9a6d2d6864c5057` |
| Anx-Reader-android-2.0.15-universal.apk | `d45ef5aa87c99436ef2b459003520e50cf0e615afaee62088e9ead67e81d110a` |
| Anx-Reader-windows-2.0.15.exe | `4cd1d27a06a9655791aaac181791419f1377d3860005dbe62ab9943542e8153c` |
| Anx-Reader-windows-2.0.15.zip | `133f7cc3bf1e3a8121b560b8e0005d8466ff08f714b30334109bedb8df0bd50f` |

## 2.0.14 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.14-4feb9bc) · [应用提交](https://github.com/fcki1984/anx-reader/tree/4feb9bc9a257c43eb576407f6dfbc922b2974aa1) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50945090284) · [77 项及 7 个专项的逐项复核](reading-2.0.14-plan.md#发布前核对)

本机回归 1,464 项通过，候选提交另核对 46 个文件共 372 项。Windows 十组回归 510 项，另测系统语音、取消、切换和关窗。Android 13 至 16 模拟器通过锁屏朗读。Android 14 集成 32 项通过，16 条签名升级路径保留书架并成功重开。Android 与 Windows 会话测量各 7 项。第 102 次构建未发布，跨书接读、书库预览与小屏趋势卡在第 103 次复测通过。

### 2.0.14 下载校验

4 份 APK 的包名、架构、版本 2.0.14（6854）、原证书 v2 签名和非调试标志均已核对。Windows 安装包沿用 AppID，便携版主程序版本为 2.0.14+6854，均面向 x64，未签名。全部 6 个附件在公开前核对大小及 SHA-256，公开后从下载链接回读完整文件再次比对通过。模拟器与实体机的验证范围见逐项复核。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.14-arm64-v8a.apk | `91ed7b29345618cf1df8c6a43f9c59cc68b1732739e5c61080cab1b4a9348872` |
| Anx-Reader-android-2.0.14-armeabi-v7a.apk | `7740c4681879f10b456dd0d7436649a43b7d2c398408ebec614c10555d2ba806` |
| Anx-Reader-android-2.0.14-x86_64.apk | `cbcbc7474fbe3d5cb516c71830ffbf00158dc23cc45d7e17ddbcba327c97c1f3` |
| Anx-Reader-android-2.0.14-universal.apk | `b49b180ce155e2906c658845a594921b34bf8c696fb354da73df256d14a4ebbf` |
| Anx-Reader-windows-2.0.14.exe | `2afdf375f33a791c0e20455cb270201864501ea20d6f52ff494fa0e66265f677` |
| Anx-Reader-windows-2.0.14.zip | `2da5b98aad87b79b40de443d2d2eafe0a66ff8fc1d38c42f864e81e0b35cbd21` |

## 2.0.13 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.13-96d9891) · [应用提交](https://github.com/fcki1984/anx-reader/tree/96d989161d7d1f03a3c0c43bb29744fb73f11954) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50821704117) · [60 项与追加决定复核](reading-2.0.13-plan.md#发布前核对)

本机全量通过 1,414 项，候选提交另核对 62 个文件共 756 项。Windows 十组回归通过 509 项，系统语音、拖窗和关闭检查通过。Android 13～16 模拟器检查锁屏朗读，Android 14 通过 32 项集成测试、15 条签名包覆盖升级与冷启动分享。另查 Android 和 Windows 长会话。个人服务器和实体机体验另验。

### 2.0.13 下载校验

4 份 APK 的包名、架构、版本 2.0.13（6852）和原证书 v2 签名均已核对。Windows 安装包沿用 AppID，便携版主程序版本为 2.0.13+6852，均面向 x64，未签名。草稿附件与公开下载均已核对。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.13-arm64-v8a.apk | `c492890e958a5eb49715287e715a52c6ce7a0630c308733f1432326523bbeb8f` |
| Anx-Reader-android-2.0.13-armeabi-v7a.apk | `753d0ab63df5fd718f737e2398a535ee4621f429f2a1c4e2e475f5f06d1f53f4` |
| Anx-Reader-android-2.0.13-universal.apk | `12ca1fd4945dc47e06667d866e137b3c3bff3b4db95802c5251966a4306bdbc9` |
| Anx-Reader-android-2.0.13-x86_64.apk | `c0f7347e0aa7a19d1d2d7b47036241cc06f4b65a49caab42f3e28868e1886178` |
| Anx-Reader-windows-2.0.13.exe | `4ffae407bc1819cd17f862b5166f5425dbccddbab9e8c62eb3808245ce4effb7` |
| Anx-Reader-windows-2.0.13.zip | `4f7286efd6ba89f495a3935c2a1b2fa807622dcfa5a68b64b53dc02851ae18f3` |

## 2.0.12 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.12-4211d8b) · [应用提交](https://github.com/fcki1984/anx-reader/tree/4211d8b9e80eb0fad7056cfcf52c9c9d9ad8632b) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50742114958) · [25 项与追加决定复核](reading-2.0.12-plan.md#发布前逐项复核)

两轮本机回归各通过 1,218 项，候选提交另跑 450 项专项检查。Windows 八组回归共通过 409 项，包含本机跳过的文件占用恢复。Android API 34 模拟器通过 32 项集成测试、14 条签名包覆盖升级路径和冷启动分享漫画检查。Android Debug 和 Windows Profile 各另有 7 项会话测量测试通过。主设备设置用三套独立配置和数据库、本机 HTTP WebDAV 及模拟服务验证。个人服务器的兼容性与物理真机体验另验。

### 2.0.12 下载校验

4 份 APK 的包名、架构、版本 2.0.12（6848）和原证书 v2 签名均已核对。Windows 安装包沿用 AppID，便携版主程序版本为 2.0.12+6848，均为 x64 应用，未签名。公开前核对草稿的全部 6 份附件，公开后从 GitHub 下载地址逐份读取，大小与 SHA-256 均匹配本次构建文件。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.12-arm64-v8a.apk | `d1e1ff2696e6fbe2973291a09b3d1815e60a91d43ac24646ccd4cc830c933880` |
| Anx-Reader-android-2.0.12-armeabi-v7a.apk | `0b70529a6499c5674306fea70f7cdee859f1c9fcc98ea11bfdfaa7de7fb16523` |
| Anx-Reader-android-2.0.12-x86_64.apk | `b8a3118386ab22e36d990eb328c55d5f29b8deb1d878112ee9fafa2afeaa0df3` |
| Anx-Reader-android-2.0.12-universal.apk | `1fdbaa87f0426ca881d762dd925f7d4a337088e3ae267cabbd4c46ad407f8647` |
| Anx-Reader-windows-2.0.12.exe | `dd63f4823fb2021a94e75df43318246a89b923085f579f304d4fcefb89a0e414` |
| Anx-Reader-windows-2.0.12.zip | `b859dfed48f843cdb71d27d52dd0bc0aa0391e269b1edb11e13ad3d0acdf91a6` |

## 2.0.11 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.11-2cf497b) · [应用提交](https://github.com/fcki1984/anx-reader/tree/2cf497bbaa086339623ff765a718aff7971aceb3) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50623176609) · [逐项复核](reading-2.0.11-plan.md#发布前逐项复核) · [10 轮与 200 轮测量](reading-2.0.11-chat.md#两端复测)

本机回归 962 项通过，候选提交另跑 135 项专项检查。Windows 通过 197 项，含文件占用时的恢复。Android API 34 模拟器通过 32 项集成测试及 13 条升级路径，包含 2.0.10 安装后保留书架覆盖至 2.0.11。Android Debug 和 Windows Profile 各测 18 次问答。锁屏朗读使用模拟服务和离线音频，手机听感与流畅度另验。新旧版摘录用独立数据库和旧版同步代码验证。

### 2.0.11 下载校验

4 个 APK 的包名、架构、版本 2.0.11（6847）和原证书 v2 签名均已核对。Windows 安装包沿用 AppID，便携版主程序版本为 2.0.11+6847，均为 x64 应用，未签名。公开后从 GitHub 下载全部六份文件，逐份核对大小及 SHA-256，与本次构建文件一致。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.11-arm64-v8a.apk | `99bcaa02d32258e8d99e54b0326a1c95ca84f6e0ab769dae56d8bc0f77fcfa10` |
| Anx-Reader-android-2.0.11-armeabi-v7a.apk | `118519ddfd5cdae191c60649cbdb5b2dae3d76f2e0395be931eb6ef4cd1530b0` |
| Anx-Reader-android-2.0.11-universal.apk | `36eb708ef32317f9c055a36fd372246dcc65685d9bf802694c88798072243f7d` |
| Anx-Reader-android-2.0.11-x86_64.apk | `8e4e93335c5effae759c9d0e0c1bc1e39c6f8f2a929a9317c88975c1153fc315` |
| Anx-Reader-windows-2.0.11.exe | `c8c4056e1e7ddd2ff0e076f5fb36fbf3c104f7ee1a6020ecb6f3f838bc6e0a94` |
| Anx-Reader-windows-2.0.11.zip | `38e92d6f53a814a66b13880bee561a5003d163cf481c4c3169546f33bd14b77d` |

## 2.0.10 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.10-384eaaa) · [应用提交](https://github.com/fcki1984/anx-reader/tree/384eaaa6c66f74c2b666aef5cf24dbd933128294) · [构建与模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50587083450) · [逐项复核](reading-2.0.10-plan.md#发布前逐项复核)

本机 Flutter 全量通过 906 项，发布前再跑本版相关的 37 项。Windows 通过 130 项，含本机跳过的文件占用恢复及本轮翻页输入测试。Android API 34 模拟器通过 12 条签名包覆盖升级和同提交测试包 30 项集成检查。2.0.9 直接覆盖到 2.0.10 后保留书架，重启正常。PDF 四向旋转、漫画快速切白边、EPUB 组合键翻页和并排返回均已复查。实体手机由读者升级后继续验证。

### 2.0.10 下载校验

4 个 Android 安装包的包名、架构、版本 2.0.10（6845）和原证书 v2 签名均已核对。Windows x64 安装包沿用 AppID，便携版程序版本为 2.0.10+6845，两者均未签名。下表来自发布构建，已核对草稿和正式附件，并重新下载六个公开文件进行校验。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.10-arm64-v8a.apk | `2814adb881b23adbd65807ba47aa5a4bdca7630e1b8e4cd246233a7e9bde5f86` |
| Anx-Reader-android-2.0.10-armeabi-v7a.apk | `933795f1bcd8d1082c5b69791062996af1d4e5a98d90d8f75c4bd8c5b0f638d7` |
| Anx-Reader-android-2.0.10-universal.apk | `fe9d900753a919465656c7f5e16028ff099e5aa777cde589b5ced114d3ce4d5b` |
| Anx-Reader-android-2.0.10-x86_64.apk | `6ff7f9d871cdc2d897194745e6fe93985b7bfdf501ce95346892f111919246bd` |
| Anx-Reader-windows-2.0.10.exe | `afaa7b49b0fbd4e1350a37d1aa417a508fb88968893848f4a5c6106869e2b276` |
| Anx-Reader-windows-2.0.10.zip | `2e80f48e24b4953c5f093280b52922600059bf36b8290f1323611911c93862b9` |

## 2.0.9 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.9-f390336) · [应用提交](https://github.com/fcki1984/anx-reader/tree/f390336c6dcba23da93a9e7eab0b4845a86681de) · [Actions 第 93 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50526667713) · [16 项逐条结果](reading-2.0.9-plan.md#发布前逐项复核)

**升级顺序**　先备份各端书库，另行保存服务账号和密钥，再将参与时长同步的设备全部覆盖升级。旧客户端仍可能显示删除前的累计值。新本地备份排除服务连接和凭据，恢复保留目标设备已有配置。需使用自签证书时，在本机核对具体站点的证书后再连接。

本机 Flutter 通过 888 项。Windows 通过 127 项，包含本机跳过的文件占用恢复。Android API 34 模拟器通过 11 条正式包覆盖升级和 23 项集成检查。重点复核了 2.0.8 书架保留、跨书接读、系统返回关闭脚注、横竖屏定位以及两种兼容朗读接口退到后台和熄屏后继续播放。语音使用本地样例，真机试读与听音按既定流程在发布后反馈。

### 2.0.9 下载校验

4 个 APK 的包名、架构、版本 2.0.9（6844）及原证书 v2 签名均已核对。Windows x64 安装包沿用 AppID，便携版程序版本为 2.0.9+6844，均无 Authenticode 签名。发布前核对草稿的 6 个文件，公开后从下载链接逐一重新下载，大小和 SHA-256 与原始构建产物一致。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.9-arm64-v8a.apk | `743b166fcc8fe523297e47a38ae3af99abe25391b0eb6f12a773dea1e3107509` |
| Anx-Reader-android-2.0.9-armeabi-v7a.apk | `f07e7008c6594bd5b7a90102fcb36245caf13eb99b8388d101366dce4b1a0981` |
| Anx-Reader-android-2.0.9-universal.apk | `93a603850a30afb3cd6dbf8660e9e16f025df26e61b92fc09566f5c75725820b` |
| Anx-Reader-android-2.0.9-x86_64.apk | `08650bad8add58ab3fb514ab1146ccdd65f655861b94c5ae3e79a5dcaa10cdfb` |
| Anx-Reader-windows-2.0.9.exe | `04865ae2c545819cc4fb1476e4df6215bf450f714baeb2489736b27bd1147121` |
| Anx-Reader-windows-2.0.9.zip | `8bf3007c30d46a645d802a170835f621ca424185bbd5c945d7f2614ef9aaae8d` |

## 2.0.8 发布前复核

[正式版下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.8-8701869) · [应用提交](https://github.com/fcki1984/anx-reader/tree/87018698782831e774ee1494f68a8c961b6acf9e) · [Actions 第 86 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50459859104) · [编译前逐项结果](reading-2.0.8-plan.md)

**升级顺序**　先暂停各端同步，分别保存本地备份。所有参与同步的设备覆盖升级后，从内容完整的一端核对书库。如两端数据已有差异，另存云端副本，查看差异后再决定是否恢复。历史误删只能从仍保有内容的设备或备份找回，过去虚高的时长不自动改写。

| 本版范围 | 最终复核 |
| --- | --- |
| 书库 | 故障注入和 SQLite 实际锁超时均未发布删除，另一端保有三书三笔记。短锁恢复、离线重试、旧库、两端缓存通过。旧端删除可核对后保留或删除，新端主动删除含兼容同步通过 |
| 恢复 | 旧库和完整备份先查看差异。关闭、复制、校验、重开故障保有原库。Windows 使用另一条 SQLite 连接占用文件，拒绝替换后重开原库，释放后同一备份重试成功。实测打包、解压、还原及含 WAL 的旧库。换机保留目标路径和独立身份，旧备份不删除对端新书 |
| 时长 | 兼容桥开关和换机测试通过。反复同步保持 100 秒，另一端增加 30 秒得到 130 秒。外部增加 20 秒及本机增加 10 秒后保持 160 秒 |
| 笔记和变更 | 先后改写、删短、清空保留最终文字，离线双改和删改保留版本。书签与标注可共存，时长、标签、分组和书签能置为待同步 |
| WebDAV 和隐私 | 模拟同源与跨域请求、改端口、降级、写入、循环、认证重试和日志脱敏通过。阅读 WebView 使用调试构建开关，四包检查及模拟器正式包均无调试标志 |
| 文件保护 | 分享导入在取消、跳过和失败重试后保留原件。补封面测试使用模拟回调，保留来源、书目和进度。TXT 多语言及同名并发转换通过 |

应用代码对应本机完整回归 849 项，Linux 跳过 Windows 专属占用检查。修改测试方式后重跑本机关联 19 项。Windows 任务 61、13、17、27 项共 118 项通过，含实际文件占用。静态分析无错误，保留两条已有警告。同步使用临时库和模拟 WebDAV，未接触个人书库。

Android API 34 模拟器通过正式包安装、从 2.0.7（6832）等旧版升级、保留书架后重开、EPUB、漫画、PDF 和离线音频后台检查。模拟器与物理设备验收分开，真机由读者反馈。未发起付费模型调用。

### 2.0.8 下载校验

发布前确认四个 APK 版本为 2.0.8（6837），使用原证书 v2 签名。Windows x64 安装包沿用 AppID，便携版程序版本为 2.0.8+6837，二者无 Authenticode 签名。正式发布前核对草稿附件大小和 SHA-256，公开后从下载链接再次校验。

| 文件 | SHA-256 |
| --- | --- |
| Anx-Reader-android-2.0.8-arm64-v8a.apk | `898bc2d0a584ea695e07338087bbe1fcb765c8a2453ab9916b894d397a091932` |
| Anx-Reader-android-2.0.8-armeabi-v7a.apk | `ac278beb275eb6f8c7e0394a29b3e1359899006061b501366210a9aa607a823c` |
| Anx-Reader-android-2.0.8-universal.apk | `dd5d0db0cd142839a158bad0426f55ce48c11fbee6e9eac87c4be6f8d517ef63` |
| Anx-Reader-android-2.0.8-x86_64.apk | `588b955d8919679c960c5c435588e89ebf4f06ed29f3a87dff6de8bd6548f9bb` |
| Anx-Reader-windows-2.0.8.exe | `11fff05b59bba8ecb841b40de20b8d1a734b1e37b11fdabb0ec9caa67ba5ba30` |
| Anx-Reader-windows-2.0.8.zip | `5fbc0edb2cece49bbee99749102cc5fbda61cb4113c928fb37c5d573533e60e0` |

## 2.0.7 发布前复核

[正式下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.7-6dc4746) · [第 81 次构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50303408061) · [应用提交](https://github.com/fcki1984/anx-reader/commit/6dc474629bfc9e3c6830dc7ec2dcf18e5be6f8fb) · 构建号 6832

对照[本版计划](reading-2.0.7-plan.md)和 2.0.6 真机报告中的四个问题，按读者确认的范围逐项复核。

| 问题 | 修复和验证 |
| --- | --- |
| B3 后台朗读无声，进度仍前进 | 2.0.6 四个 APK 均缺 5 个播放器图标，新四包均已保留。Android API 34 模拟器在回桌面和锁屏时的 6 次前台服务检查均通过。两个兼容接口在模拟启动失败时都没有请求音频，暂停期间进度不动，单击可恢复。系统播放器使用离线音频，`audio/speech` 和 `chat/completions` 分别完成 25 和 24 段。 |
| A8 漫画偶发回到封面 | 已复现并修复同步期间旧进度覆盖新进度的问题。用两套已有数据模拟同步，远端记录为第 1 页或第 3 页时，两端最终都保留了本机刚翻到的第 6 页。原 CBZ 在多次切换模式后重开到 6/8 后半。模拟器核对了重开、双页、切白边和原文件完整性。缺少真机当时的同步时序，无法认定唯一原因。 |
| A4 EPUB 重开显示 0% | 排版数据有效后更新百分比，即使定位没变也能刷新。原样书 6 组打开和恢复条件下均显示第三章 13.88%。Android WebView 另测了原文定位和翻页。 |
| 混合导入后要点取消 | 组件测试模拟 EPUB 和 CBZ 同批导入，核对了全部成功后自动关闭及部分失败时保留结果。原机文件选择器可在下次导入新书时复核。 |

本机 Flutter 全量 808 项和重点复测 97 项通过，Chromium 通过 5 组阅读测试。静态分析无错误，保留旧分析器插件和第三方 WebDAV 两条既有警告。Windows 74 项和 Android 模拟器 18 项测试通过，9 条签名升级路径通过，含从 2.0.6 覆盖升级。

模拟器未启用声音输出。本轮未在日常设备操作或请求付费服务。按读者确认的顺序，发布后由机主在一加 Ace 5 的 Android 17 上试听，重点核对回桌面、锁屏 5 分钟、拔线、跨章和单击恢复。

### 2.0.7 下载校验

发布前核对提交、草稿附件的名称、字节数和 SHA-256。四个 APK 均为 `2.0.7+6832`，通过原证书 v2 签名校验。Windows x64 安装包沿用 AppId，便携版包含 PDFium、Flutter 和 ONNX，两个包均无 Authenticode 签名。发布后复核正式标签和最新版本，从公开链接重新下载全部附件，逐个比对构建文件。

| 文件 | 字节 | SHA-256 |
| --- | ---: | --- |
| [Anx-Reader-android-2.0.7-arm64-v8a.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-android-2.0.7-arm64-v8a.apk) | 43459955 | `7c1ef52e75bb939af787ede5fe7e72d903c05e8dcc82ed290cb708c70aa76ebe` |
| [Anx-Reader-android-2.0.7-armeabi-v7a.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-android-2.0.7-armeabi-v7a.apk) | 43101583 | `1fff963640eb25400de0fbca2f6de5e26e6361f1140e23e9d7379874eaf690ac` |
| [Anx-Reader-android-2.0.7-universal.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-android-2.0.7-universal.apk) | 99957671 | `13cb214481a3a57da064adf98743e086057d7a63a8b80ee72cdcffc7bc525f8f` |
| [Anx-Reader-android-2.0.7-x86_64.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-android-2.0.7-x86_64.apk) | 45246719 | `608d75ef2b50f9a3ac06eb32470f3bdd74c592a6991c190d39620268ff8fa207` |
| [Anx-Reader-windows-2.0.7.exe](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-windows-2.0.7.exe) | 35358648 | `aba2b97e6ef8610fd3abe3e94129e7b707f44257f513b4ae2cb53568a2f93762` |
| [Anx-Reader-windows-2.0.7.zip](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.7-6dc4746/Anx-Reader-windows-2.0.7.zip) | 45032791 | `13a3e2a06b257c69f6ea931042537773d6b6c88fa08fffc586293e28fe55de2c` |

## 2.0.6 发布前复核

[正式下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.6-0aac7c9) · [第 80 次构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50278865262) · [应用提交](https://github.com/fcki1984/anx-reader/commit/0aac7c92f5f01b9b507d2d744fbed75b4a826f74) · 构建号 6831

对照[本版计划](reading-2.0.6-plan.md)、[最初的漫画和同步需求](reading-2.0.3-feedback.md)及读者确认的委派、权限和冲突处理方式复核。升级后如需 AI 查书或联网，请在「设置 → AI → AI 工具」中分别指定子模型。普通本机查找照常可用。

| 功能 | 交付与验证 |
| --- | --- |
| 书内检索 | 主模型决定何时委派，未配置时不回退直搜。脚本对真实测试 EPUB 做四轮追问，六次查找，每轮选回一条原文。核对了错书、伪造结果、出处定位和进度不变。 |
| 联网搜索 | 单独选模型，地球按钮只控制本会话联网。用模拟接口检查 Tavily 补查、撤权中止、选中网页片段和来源回传。 |
| 隔离和追问 | 子代理不带记忆、角色、压缩摘要或通用工具。检查越权请求、切换模型和过期清理。只临时复用最近四个成功检索词，空闲 15 分钟失效。 |
| 漫画切白边 | 默认关闭。像素测试覆盖边缘对白和深色图，模拟器重开 CBZ 后原件校验值未变。 |
| 漫画跨页拆分 | 测试左右读序、奇数宽度、倒翻、切换模式与本机重开。跨端进度保存原图页码，半页位置仅在本机保存。 |
| 漫画双页 | 测试封面、末页、横图、坏图及指定页跳转。Android 模拟器核对双页重开。 |
| 自定义角色、技能 | 分别测试两端已有记录及离线编辑。角色选择保留在本机，新收到的技能默认关闭。 |
| 分章、替换规则 | 分别测试同步及冲突。保留本机目录选择和启用状态，新收到的替换规则默认关闭。 |
| OCR 校正 | 同步已校正的文字和位置，按文件指纹和原页码匹配。测试超过 2 MB 的校正重开。 |
| 个人记忆 | 单独确认，验证取消、账号切换和启用状态。以上六项按设备和账号分别授权，默认关闭，WebDAV 文件为明文。 |
| 冲突与重试 | 两端改同一条或一删一改时保留两个版本。验证报告对照选择、断网重试和最终一致。模拟 503 后关闭开关，确认停止重试。 |
| 朗读 | [第 79 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50272628148)发现暂停后完成数变化，6830 未发布。本机复现迟到的播放完成事件导致位置前进，修复后复测。第 80 次 Android 模拟器使用真实播放器和离线音频，两个接口暂停都未再推进，点一次恢复，背景播放分别完成 28 段和 29 段。 |

本机 Flutter 801 项、Windows 73 项、Android 模拟器 18 项通过。8 条签名升级路径均保留书架并成功重开，包括 2.0.5 修订版从 6829 升至 6831。四种语言的 34 条新增文案齐全。静态分析无错误，旧分析器插件及第三方 WebDAV 客户端的两条既有警告仍在。

按读者确认的离线范围验证。未追加付费请求，商业模型自主委派、选材质量和上下文节省比例未实测。同步使用两套本地数据和本机 WebDAV 服务。真机上的长时间锁屏朗读和实际跨设备体验由读者反馈。

### 2.0.6 下载校验

发布前核对了草稿附件的名称、字节数、SHA-256 和提交。四个 APK 版本为 `2.0.6+6831`，均通过原证书 v2 签名校验。Windows x64 安装包沿用 AppId，便携版包含 PDFium、Flutter 和 ONNX，两个包均无 Authenticode 签名。发布后再次核对正式标签和最新版本，从公开链接重新下载全部附件，逐个比对构建文件。

| 文件 | 字节 | SHA-256 |
| --- | ---: | --- |
| [Anx-Reader-android-2.0.6-arm64-v8a.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-android-2.0.6-arm64-v8a.apk) | 43437627 | `6f9816e284a519a16ffe8f067439bda0001a25908ac7cb7085f12f79f973418b` |
| [Anx-Reader-android-2.0.6-armeabi-v7a.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-android-2.0.6-armeabi-v7a.apk) | 43080127 | `35355fff4d600e3d77a967c10c63f0985d9d54c2c819401f550fedd85dd25ac6` |
| [Anx-Reader-android-2.0.6-universal.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-android-2.0.6-universal.apk) | 99937579 | `2a2a6ed58f37fab3580f0431457eb9728ae9ec144ed1dee956736098e44565ce` |
| [Anx-Reader-android-2.0.6-x86_64.apk](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-android-2.0.6-x86_64.apk) | 45225851 | `3bf0afe463821657c3bc4b42a58b0a58457f8be062905615038f2d50b665bafc` |
| [Anx-Reader-windows-2.0.6.exe](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-windows-2.0.6.exe) | 35351953 | `8427d53a77015e880c4790edb019f220323d49ff77a3754ff4585d274068335f` |
| [Anx-Reader-windows-2.0.6.zip](https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.6-0aac7c9/Anx-Reader-windows-2.0.6.zip) | 45016018 | `e4d4595244b1f2928ad4df1b80efdb92973eda071bc360f3efe3ed19884108ab` |

## 2.0.5 修订版验收

[正式下载](https://github.com/fcki1984/anx-reader/releases/tag/fork-2.0.5-0fac2ee) · [构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50248296486) · 应用提交 `0fac2ee6`，构建号 6829。原版 6827 的更新检查可能忽略同版本的新构建。请手动下载修订版覆盖安装，保留原应用数据。

[最初计划](reading-2.0.5-proposal.md) · [编译前逐项检查](reading-2.0.5-fix.md) · [检索与追问记录](reading-2.0.5-retrieval-review.md) · [工具和技能对照](reading-2.0.5-tools-skills-fix.md)

[第一次模拟器验证](https://github.com/fcki1984/anx-reader/actions/runs/50241565921)中，夜间样例没有拿到文字替换，交互页面等待前台状态超时。修正测试载入顺序，单独处理模拟器桌面切换和真实点按，保留原检查。

按读者确认的多轮查证标准和离线验证范围，发布前对本次提交、模拟器记录和草稿附件逐项复核。未追加付费请求。

| 项目 | 发布前复核 |
| --- | --- |
| 1 交互展示 | 默认关闭。离线 Chromium 验证滑块、禁止联网、拒绝外部依赖。Android WebView 点按演示，取消保留草稿，确认只追加到草稿。本机模型有时生成不可运行的脚本，亦曾写错初始价格，需核对演示内容。 |
| 2 混合检索 | 五本英文长书首轮 29/50 找齐依据。另三组自编中文样例在一至两次追问后均可核对所需原文。仍会漏查、答错，尤其是跨语言、多处证据。 |
| 3 引文 | 同名书隔离、权限、失效来源、预览位置与进度检查通过。Android 实测 EPUB 定位与临时引用范围。一次追问重测只列出查阅材料，可手动核对。 |
| 4 缓存 | 沿用原验收。未重测服务端命中率，不能保证普通会话每轮 95%。 |
| 5 工具 | 笔记整理归入搜索，章节、标签保留独立权限。各六题对照为离线请求体积，未测真实调用频次和费用。 |
| 6 笔记和评论 | 本机验证授权、跨书核对、分页缺口与未读数量。不会擅自续发请求来补齐全部页。 |
| 7 技能 | 八项技能，160 题回归、32 轮纠错回放。小模型的四轮纠错没有调用技能，无法据此证明技能提升。 |
| 8 后台朗读 | Android 模拟器回桌面、熄屏再恢复，兼容语音两条路径使用离线音频，分别播完 24 和 27 段。长时间锁屏跨章仍需真机观察。 |
| 9 场景和输入 | 保留六个场景。沿用菜单宽度和图片路由测试。Android 验证会话、想法编辑排版、源码发送与回车换行，检查 12 张编辑及交互截图。 |

本机 Flutter 774 项通过，静态分析无错误，保留两条已有警告。Windows 37 项检查通过。Android 模拟器通过 18 项集成测试，覆盖八条升级路径，含 6827 升至 6829 后重启及保留书架设置。四种 APK 的版本码、架构和 v2 签名均已验证。Windows 安装包和便携主程序未签名，已核验内部版本和架构。公开后从六个下载地址重新下载，SHA-256 均与构建产物相同。未在 Android 实体手机、Windows 安装向导和 WebView2 中操作。

## 2.0.5 原版验收

**发布状态与计划完成度分开记录。** 安装包已公开，通用交互工具仍未交付。按 [2.0.5 原计划](reading-2.0.5-proposal.md)复核，四种交互显示只覆盖了呈现部分。检索从自然提问到最终引文的验证、工具合并的真实调用成本比较及普通会话逐轮缓存目标也未完成。见[逐项复核](reading-2.0.5-audit.md)。

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50093755068) · 应用提交 `05adad33`，版本码 6827。四个 APK 通过 v2 签名校验，证书与 2.0.4 一致。Windows 安装包和便携主程序未签名。公开后从六个下载链接重新校验 SHA-256。

- 本地 744 项 Flutter 测试通过。用同名书籍、本地数据库和模拟的模型接口检查授权范围、后续请求和来源预览。静态分析无错误，分析插件和随附 WebDAV 客户端各有一条既有警告。
- Windows 37 项检查通过。Android 14 模拟器通过 17 项集成测试，跑通从 2.0.4、2.0.3、2.0.2、2.0.1、2.0.0、1.19.5 的直接升级及分阶段升级。未测试实体手机、Windows 安装向导或私人 WebDAV 服务。
- 阅读菜单在索引数据读取前就为百分比预留位置。测试加载 0%、50%、100% 时弹窗边界保持不变。AI 会话和想法共用「回车发送」设置，默认回车换行，Shift + 回车或点按钮发送。设备间独立保存。
- 较早的 [第 75 次构建](https://github.com/fcki1984/anx-reader/actions/runs/50063257203) 发现聚焦阅读位置和聊天编辑后旧字符回流各一次，同一提交重跑均未复现。本轮在测试中等候实际定位，核对完整段落锚点，并用 Android 逐键编辑避免测试输入与系统输入法不同步。AI 对话和写想法都测了 `# A` 的排版与源码发送、切换后编辑二级标题，以及交互回复中的勾选和翻卡。模拟器使用本机模拟回复。复杂嵌套格式可切回源码编辑。
- 朗读在后台跳过逐句高亮，回到前台跟进当前句。系统发声使用模拟回调。两种 OpenAI 兼容路径以本地 MP3 和 Android 播放器验证返回桌面、熄屏和恢复，各播完 29 段。另以两条自编短句核验兼容服务合成和解码，均得到非静音 MP3。没有把外部凭据或语音样本交给构建服务。手机完全冻结 WebView 时，跨过本地 128 段文字窗口或章节边界仍有中断风险。暂停会保留媒体服务，直到停止或播放结束。
- [模型场景与工具取舍](reading-2.0.5-proposal.md)和[检索实测](reading-2.0.5-search.md)记录了为何保留分开的章节、标签权限及原有检索排序。明确姓名并补邻段能找齐 12 组材料，整句检索仍可能将近名人物排在前面。
- [候选版缓存、引文和技能对照](reading-2.0.5-cache.md)使用自编材料。普通会话第 21–30 轮有 2 轮、第 31–40 轮有 8 轮达到 95%，写想法第 21–30 轮全部达到。后续收窄交互说明的触发条件，未再次计费测试。交互回复的内容仍需对照原文。

## 2.0.4 正式版验收

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50038130508) · 应用提交 `32d8d8db`，版本码 6823。四个 APK 通过 v2 签名校验，证书与 2.0.3 一致。Windows 安装包和便携主程序未签名。公开后从六个下载链接重新校验 SHA-256。

- 本地 Flutter 全量测试 700 项通过。静态分析无错误，分析插件和随附 WebDAV 客户端各有一条既有警告。
- Windows 37 项检查通过。Android 14 模拟器通过 14 项集成测试，跑通从 2.0.3、2.0.2、2.0.1、2.0.0、1.19.5 的直接升级及分阶段升级。未测试实体手机、Windows 安装向导或私人 WebDAV 服务。
- [反馈逐项核对](reading-2.0.4-review.md)包含十个模型场景的调用路径和动画优化前后的重建次数。设备帧率仍待真机验证。

## 2.0.3 正式版验收

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/50024012559) · 应用提交 `40269181`，版本码 6822。四个 APK 通过 v2 签名校验，证书与 2.0.2 一致。Windows 安装包和便携主程序未签名。公开后从六个下载链接重新校验 SHA-256。

- 本地 Flutter 全量测试 677 项通过。静态分析无错误，分析插件和随附 WebDAV 客户端各有一条既有警告。
- Windows 37 项检查通过。Android 14 模拟器通过 14 项集成测试，并跑通从 2.0.2、2.0.1、2.0.0、1.19.5 的直接升级及分阶段升级，另覆盖 EPUB 阅读与 PDF 集成测试。未测试实体手机、Windows 安装向导或私人 WebDAV 服务。
- [本轮 21 项反馈](reading-2.0.3-feedback.md) · [每轮缓存表现](reading-2.0.3-cache.md) · [检索对照](reading-2.0.3-search.md)。普通会话在使用工具后的部分轮次仍低于 95%。三套新排序均有回退，保留原检索排序。

## 2.0.2 正式版验收

[正式构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49993494272) · 应用提交 `b9cf45aa`，版本码 6821。四个 APK 通过 v2 签名校验，证书与 2.0.1 一致。Windows 安装包和便携主程序仍未签名。公开后从下载链接取回六个文件，逐个核对大小及 SHA-256，均与构建产物相同。

- Flutter 本地全量测试 659 项通过，Windows 34 项检查通过。静态分析无错误，旧版分析插件、第三方 WebDAV 库各一条警告，分析进程返回非零。
- Android API 34 模拟器通过全新安装、从 2.0.1、2.0.0、1.19.5 分别直接升级，以及第十六轮经两版 RC 连续升级。14 项集成测试通过，包含返回桌面、熄屏、恢复和中断重试。使用真实 WebView 和音频服务，模拟发声回调。
- [旧计划与反馈](reading-2.0.2-audit.md)列出仍需检查的功能。[多轮输入缓存](reading-2.0.2-cache.md)和[本机书内检索](reading-2.0.2-search.md)分别记录测量方法、结果和局限。物理手机、Windows 安装过程以及个人 WebDAV 服务器未实测。应用内更新检查仍指向上游。

## 2.0.1 正式版验收

[正式构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49980955041) · 应用提交 `356244d8`，版本码 6820。四个 APK 通过 v2 签名校验，证书与 2.0.0 一致。Windows 安装包和便携主程序仍未签名。六个文件均已从公开链接重新下载并核对 SHA-256。

- Android 14 模拟器通过全新安装、从 2.0.0 和 1.19.5 分别直接升级，以及第十六轮经 RC1、RC2 连续升级。均保留书架布局，重启不会重复显示更新说明。13 项集成测试通过，新增 PDF 原生裁切尺寸与内容、漫画默认宽度检查。
- 640 项本机 Flutter 测试、34 项 Windows 测试通过。静态分析无错误，旧分析插件与第三方 WebDAV 库的两条警告仍会导致非零返回。
- MinerU 官方服务在三张自制样图上正确识别 31 行。修复中文句末标点与英文不等宽字体造成的选区偏移后，离线重放原图和返回行框，目标字命中从 329 / 523 提升到 523 / 523。另换文本、字体测试，使用合成行框离线命中 498 / 502。样本不代表复杂扫描件。
- 未验证独立 AI 视觉模型实际校对质量、实体手机触屏、Windows 安装过程和个人 WebDAV 服务器。应用内检查更新仍指向上游，请从本仓库获取后续版本。

## 2.0.0 正式版验收

[正式构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49838700981) · 应用提交 `3ae0af18`，版本码 6817。四个 APK 使用与 1.19.5 和 RC2 一致的签名，Windows 安装包和便携版未签名。六个附件均已从公开链接下载并核对 SHA-256。应用内检查更新仍指向上游，请从本仓库获取后续版本。

- 首次验收复现一项 P1。设备查完目录后，另一端向同一路径上传的 EPUB、PDF 或封面可能被覆盖。[首次构建](https://github.com/fcki1984/anx-reader/actions/runs/49837485320)已取消。新版本在补传缺失文件时禁用预先删除，要求 WebDAV 服务器仅在文件不存在时写入。保护依赖服务端支持条件请求。冲突时两份原件各自保留，重试会重新读取目录，不自动合并不同内容。
- 修复后重新验收，未发现未解决的 P0 或 P1。632 项本地 Flutter 测试、34 项 Windows 测试通过。另用本机 HTTP 服务做了四项并发写入检查和一项漫画上传、释放与回读检查。静态分析无新增诊断，原有两条警告仍会导致严格分析返回非零。
- Android 14 模拟器通过全新安装、从 1.19.5 直接升级和第十六轮经 RC1、RC2 连续升级。两条路径均检查了书架布局、更新说明和重启。13 项阅读集成测试通过，覆盖 EPUB、原生 PDF 和漫画。旧书库、笔记恢复和断网合并使用独立测试数据验证。
- 实体手机、Windows 桌面实际操作和真实双端 WebDAV 未实测。2.0.x 优先跟进跨端续读、离线想法合并和关闭漫画文件同步后的进度保留。

[覆盖升级脚本](../scripts/android_upgrade_test.py) · [书库恢复](../test/service/reading_library_upgrade_test.dart) · [并发上传与离线合并](../test/service/sync_v2_and_font_fix_test.dart)

## 2.0.0-rc.2 验收

**使用 WebDAV 请先备份书库和设置，覆盖升级后再使用「释放空间」或批量下载。** RC1 可能依据过期的同步状态移除本机唯一副本，批量下载还可能覆盖已有文件。

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49829590566) · 应用提交 `f56ab109`，版本码 6815。四个 APK 的签名与前版一致。Windows 安装包和便携版未签名。六个文件均从公开链接下载并核对了 SHA-256。

- 「释放空间」会完整读取云端副本，与本机文件逐块计算的 SHA-256 比对。缺少远端副本时先尝试上传。校验不通过、断网或切换账号会保留本机文件。核验需要约一个文件大小的下载流量，大文件建议使用 Wi-Fi。
- 单本和批量下载保留本机已有文件。带有效原始 MD5 的 CBZ 和 PDF 还会校验临时文件，失败后可重新下载。部分旧版 EPUB 记录的是转换前的摘要，未强制套用这项下载校验。
- 本地 Flutter 628 项和 Windows 30 项通过。用临时书库验证了两端已有缓存、断网重试和关闭漫画文件同步，另用本机 HTTP 服务验证上传、核验、释放和重新下载，并单测 128 MiB 分块读取。见[文件与同步测试](../test/service/sync_v2_and_font_fix_test.dart)和[WebDAV 请求测试](../test/service/comic_webdav_test.dart)。
- Android 14 模拟器通过全新安装、从第十六轮经 RC1 覆盖升级至 RC2、书架设置保留、重启和 13 项阅读集成测试。实体手机、Windows 桌面交互和实际双端 WebDAV 仍待体验。下一步优先在两端核对同一本 EPUB 和 CBZ 的续读位置、离线想法合并，以及关闭漫画文件同步后已有文件是否保留。

## 2.0.0-rc.1 验收

[构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49814093705) · 应用提交 `4524b4a9`，版本码 6814。四个 APK 的签名与第十六轮一致。Windows 安装包和便携版未签名。六个文件均从公开链接下载并核对了 SHA-256。

- Android 14 模拟器通过全新安装、从第十六轮签名包覆盖升级、书架列表设置保留、关闭更新说明后重启，以及 13 项阅读集成测试。第十六轮内置版本为 1.19.5，升级来源按此显示。候选版已对齐安装包和应用内版本。
- 首次构建的模拟器测试发现 EPUB 跨段引用偶发高亮缺失。修复后增加阅读页恢复显示的场景，重排与固定版式均通过。首次构建未发布。
- 本地 Flutter 618 项、Windows 19 项通过。用模拟旧库演练了升级、写入新想法、从独立副本恢复及重新打开，核对书籍文件、进度、分组、字号和批注。备份时点之后的变更不会留在恢复后的书库中。
- 实体手机、Windows 桌面交互和实际双端 WebDAV 仍待体验。先备份书库和设置，在一台设备核对常读 EPUB、既有想法与会话，再升级第二台。优先检查离线写入后交叉同步，及关闭漫画文件同步时的进度恢复。

[覆盖升级脚本](../scripts/android_upgrade_test.py) · [升级与备份恢复](../test/service/reading_library_upgrade_test.dart) · [版本检查](../test/service/app_version_test.dart) · [EPUB 跨段引用](../test/epub_passage_test.html)

## 第十六轮试用重点

[安装包](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.16-d2b852b) · [构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49800630998) · 应用提交 `d2b852b9`，版本码 6812。四个 APK 的升级签名与上一轮一致，Windows 安装包和便携版未签名。六个文件均已从公开链接下载并核对 SHA-256。

1. 在书架点「＋」导入 CBZ，检查「漫画」页签、分组、搜索和独立的「继续看」。没有漫画时不显示页签。EPUB、MOBI 和 PDF 仍按书籍打开。
2. 轻点画面中央切换工具栏，试左至右、右至左、长条、双击和双指缩放。在长条中间退出，重新打开检查停留位置。每册的阅读模式保存在本机。单图上限为 32 MiB、3200 万像素，暂不支持加密 CBZ。
3. 建议两台设备一起升级。「设置 → 同步 → WebDAV → 同步漫画文件（CBZ）」按设备和账号保存，默认关闭。关闭时书目、封面和进度仍可同步，已有文件保留。另一台设备可直接导入同一份 CBZ，核对续读位置。开启后下次同步可上传当前账号的全部缺失漫画，另一端也须开启才能下载。

本地 Flutter 615 项、Windows 12 项和 Android 14 模拟器 13 项集成测试通过。模拟器覆盖 CBZ 导入、自然排序、翻页及进度落库。本机模拟 WebDAV 覆盖双端已有缓存、断网重试和传输中途关闭开关。实体手机、Windows 桌面交互以及真实双端同步仍待体验。

[阅读器测试](../test/widgets/comic_reader_test.dart) · [本地补档](../test/service/comic/comic_library_test.dart) · [同步开关](../test/widgets/comic_sync_test.dart) · [中断传输](../test/service/comic_webdav_test.dart) · [Android 模拟器](../integration_test/comic_smoke.dart)

## 第十五轮试用重点

[安装包](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.15-d5d4cb5) · [构建与 Android 模拟器](https://github.com/fcki1984/anx-reader/actions/runs/49791014697) · 应用提交 `d5d4cb5e`，版本码 6811。四个 APK 使用相同的升级签名，Windows 安装包和便携版未签名。六个文件的公开下载均已核对 SHA-256。

1. **EPUB 替换净化**。选文后点「更多 → 替换净化」带入查找内容，或从阅读页右上角「更多」管理已有规则。普通文字按字面匹配，正则可使用 `$1` 等分组。替换留空即可删除匹配的字串。可按书或所有 EPUB 生效，正文与译文分别设置。规则按列表顺序执行，可拖动排序和单独停用。当前章节用原文预览单条规则，译文用输入的样例离线预览。
2. **再引一处**。从书甲选文，在「更多」里暂存为出处，回到书乙写想法时添加这段选文。也可直接挑选已有标注。点引文先预览，再决定是否看原文。第二出处跟随想法同步。暂存的选文在当前应用会话内可用。两端都升级后再测试离线修改和删除引文。
3. **导出和恢复**。沿用书籍笔记原有导出入口、所选范围、排序和合并章节选项。Markdown 按讨论整理作者、回复和两处引文，JSON 保留 v1 版本且附加可选的第二出处。CSV 只在有第二出处时追加字段。复制和纯文本仍可用。仅导出部分回复时不会带出未选中的父帖。对同一份 JSON 重复导入可避免重复记录。
4. **篇章想法**。点 EPUB 目录里卷、章、节行尾的气泡。无链接的卷借用首个可定位子项，按目录路径区分讨论。变更目录后旧路径的讨论仍可从笔记页查看。
5. **PDF 裁边与栏序**。单页试自动逐页裁边和手动左右裁边，双页对开保持完整页面。扫描件使用文字重排和 OCR 选字核对左右栏顺序。缺少位置的文字回退到原顺序。原生 PDF 选字和朗读顺序沿用原实现。

替换参考 [Legado 规则定义](https://github.com/LegadoTeam/legado/blob/330e606c4d57e08adc056ff8ab7a4132c784da9a/app/src/main/java/io/legado/app/data/entities/ReplaceRule.kt) 和 [正文处理](https://github.com/LegadoTeam/legado/blob/330e606c4d57e08adc056ff8ab7a4132c784da9a/app/src/main/java/io/legado/app/help/book/ContentProcessor.kt)。本轮适用于可重排 EPUB 的连续文本块，不跨标签、跨段匹配，也不处理书架元数据。规则留在本机，原书文件、原文索引及翻译缓存不变。旧的翻译术语表继续参与生成译文，替换规则可处理已经缓存的译文。

自动验收覆盖 [替换和预览](../test/widgets/text_replacement_page_test.dart)、[选文坐标](../test/epub_sentence_test.html)、[笔记导出](../test/service/notes/export_notes_test.dart)、[离线合并](../test/service/sync_v2_and_font_fix_test.dart)、[目录讨论](../test/service/toc_thought_test.dart) 和 [PDF 栏序](../test/service/pdf_page_layout_test.dart)。实体 Android 手机和 Windows 的跨书跳转、长期书库升级、同账号双端 WebDAV 仍需实测。

## 第十四轮回归项目

| 场景 | 预期结果 | 验证边界 |
| --- | --- | --- |
| 选一段恰好跨页的长段落 | 手拖至页尾，停两秒仍在本页。复制结果止于最后一个可见字。点「段」仍能取到完整段落。横屏时以整个可见区域为界 | 本地真实书样和匿名样例通过。物理手机长按和系统选区手柄待试 |
| 找回一次讨论 | 「最近」、单书和阅读页优先展示最新回复。点开定位到那条回复。搜早先发言，优先显示匹配发言。纯标注保留原文 | 本地数据库与组件测试。建议用长期积累的笔记再看一次 |
| 换翻译服务 | 只列添加、配置过或明确选过的服务。选文和全文各自保留当前选择。阅读缓存归入翻译，仍能分别清理音频与译文 | 已测迁移、取消添加、切换、移除和网页服务限制。未调用付费接口 |
| 续聊及离线合并 | 气泡下方显示发送时间和编辑按钮，旧消息没有时间则留空。双端离线续聊后重试，时间、引用与用量仍跟随对应消息 | 已用模拟 WebDAV 测试双端缓存与断网重试。实体设备跨端实测另记 |

## 第十四轮实测结果

[第十四轮预览版](https://github.com/fcki1984/anx-reader/releases/tag/fork-1.19.5-reading.14-64151cf)已公开。版本码 6810，四个 APK 的升级签名一致，Windows 安装包和便携版未签名。公开下载的六个文件与构建产物逐个核对 SHA-256，全部一致。

本地 Flutter 566 项测试通过。Android 14 模拟器通过安装冒烟测试和 12 项集成测试，Windows 12 项测试通过。原书仅用于本机 Chromium 验证，自动化构建使用独立编写的匿名样例。浏览器中覆盖源码和打包脚本，五组拖选测试均停在可见页。静态分析无错误，旧版分析插件及第三方 WebDAV 库各有一条警告。

## 发布顺序

1. 用最新预览版覆盖安装，确认原有书籍、进度、阅读样式、想法、会话和已配置的服务可用。试用期间优先修复丢失数据、错位、异常翻页和设置失效。
2. 保留一份可恢复的旧库和设置备份。用工作副本验证 Android、Windows 各自升级，离线编辑后交叉同步，检查冲突提示，打开同一本书比对原文位置。回退演练使用备份，避免直接用旧包打开新库。
3. 候选版固定功能范围。复核 EPUB 横竖屏、连续滚动、PDF 识别校正稿、对话收起后续传、并排读书退出后的主进度。分开记录自动化测试与物理设备体验。真实 MinerU 与第三方模型的效果只按已实际验证的范围说明。
4. 正式发布前对最终提交重新执行构建和模拟器测试。核对 Android 包名、版本码递增、升级签名、四个 APK 及 Windows EXE 和 ZIP。先用草稿核对六个文件的校验值和版本号，再按批准的发布类型公开并复验下载。

[第十四轮构建记录](https://github.com/fcki1984/anx-reader/actions/runs/49781534489) · [升级测试](../test/service/reading_library_upgrade_test.dart) · [离线会话合并](../test/service/sync_ai_history_deletion_test.dart) · [EPUB 选文回归](../test/epub_focus_test.html)

## 旧计划取舍

沿用 [历史路线](roadmap.md) 和 [19 项验收记录](reading-19-validation.md)。第十五轮已落实双书引文、通用替换、笔记导出、目录讨论和 PDF 改进。

- **个人知识库**。先沿用 Markdown、JSON，不直接写入 Obsidian 或 Logseq。后续若要增量写入，需在独立目录验证重复导出、手动改写和移动文件时不会误覆盖。Logseq 还要验证移动讨论块后的层级。
- **本地嵌入**。[量化 E5 对照](embedding-comparison.md)中，Base 在 64 道跨语言题里多命中 3 个首位，前三命中均为 61，向量空间接近翻倍。现有 small 保留，Base 暂不加入应用。Linux 结果不能推算手机的内存和延迟。

保留暂缓决定。离线 MDX / StarDict、生词本、FSRS 和 MCP 暂不排期。防剧透仅记录。不恢复独立问书、摘要分类、旧主题综述入口或独立 AI 起草按钮。
