# 迁入回归样本

`export.json` 来自冻结版 2.0.17 的提交 `1dae4f7f`。测试在独立副本中填入合成数据，调用原版的 `SyncOptionalModules.syncAiHistory`、`ReadingDataSync.sync`、`DeviceStateSnapshot`、`DeviceManifest` 与 ZIP 写出逻辑。为便于测试，仅在临时副本中将私有 ZIP 写出方法改成可调用的名字。设备和数据由测试创建，未使用个人目录或真机导出。

键是相对路径，JSON 文档保留对象形式，ZIP 和二进制文件使用 Base64。还原方法见 [legacy_import_test.dart](../../legacy_import_test.dart) 的 `setUp`。两份输入用同一个占位书籍文件来核对归属和校验值，不能用它验收排版。实际可阅读的 EPUB 来自独立的 TXT 转书和 Chromium 阅读测试。

在 server 目录执行 `dart test test/legacy_import_test.dart`。如需更新样本，应从冻结版写出，避免直接用待测迁入器生成预期数据。
