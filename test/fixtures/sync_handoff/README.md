# 跨端续读样例

在仓库根目录执行以下命令，生成临时书库并跑完三段离线同步。只使用测试生成的书、想法和假密钥。

```sh
flutter test --no-pub --dart-define=HANDOFF_EXPORT=true test/service/sync_handoff_test.dart
python3 -m http.server 8765 --bind 127.0.0.1
```

打开 [浏览器样例](http://127.0.0.1:8765/test/fixtures/sync_handoff/web.html)。页面使用现有 Foliate 阅读器，分别按两次上传的位置打开《夜航》，再把想法和回复的选区还原到原文。正常浏览器加载源码，在用户代理中使用 Chrome/99 可复查打包入口。检查完成后停止临时服务器。

导出目录为 `build/sync-handoff/`。两份快照里的设备编号、时间和书籍校验值由本次运行生成，请成套使用。

- `file/夜航.epub` 和 `positions.json` 可供浏览器独立导入、续读和选区测试。
- `phone.json` 和 `desktop.json` 是两次上传后的模拟 WebDAV 快照。每个 `files` 键为远端路径，值为文件字节的 Base64 编码。包括原书、Sync v2 清单、设备状态和已授权的偏好。设备名分别是 `phone` 和 `pc`。读取 `anx/sync_v2/devices/<设备编号>/state.json` 可按书籍键关联 `books` 和 `notes`。
- 离线运行只证明当前系统能完成同步往返。跨系统工作流另在 Android 模拟器发送书库、Windows 测试进程接读、第二台模拟器恢复手机的本机数据库与离线编辑后收取结果。Windows 只收到模拟 WebDAV 快照。两种测试都不连接真实 WebDAV 服务。
