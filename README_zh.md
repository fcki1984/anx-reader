[English](README.md) | **简体中文** | [Türkçe](README_tr.md)

<p align="center">
  <img src="./docs/images/Anx-logo.jpg" alt="Anx-logo" width="100" />
</p>
<h1 align="center">Anx Reader - 让阅读更专注</h1>

本分支基于 [Anx Reader](https://github.com/Anxcye/anx-reader)，支持 Android、Windows 和浏览器。

[下载 Android 和 Windows 版](https://github.com/fcki1984/anx-reader/releases) · [部署和恢复云书库](deploy/cloud/README.md) · [2.1.0 验收记录](docs/reading-2.1-prebuild.md) · [2.1.1 开发核对](docs/reading-2.1.1-verification.md) · [2.1.2 网页体验核对](docs/reading-2.1-web-polish.md) · [2.1.3 开发与验收记录](docs/reading-2.1.3-verification.md)

1. **单机阅读**　选择版本号为 2.1.x 的安装包。多数 Android 手机用 `arm64-v8a`，不确定时用 `universal`。Windows 提供 EXE 安装包和 ZIP 便携版。本机书库无需账号。
2. **跨端续读**　部署带密码的单用户 Anx Cloud，浏览器打开自建站点。客户端进入「设置 → 同步 → 连接云书库」，输入 HTTPS 站点地址、密码和设备名，点「查看云书库」。核对后选「下次启动打开云书库」，完全退出并重开。首版网页使用简体中文，客户端可切换界面语言。

**2.1.2**　网页在「设置 → 外观」里选择默认书架（书籍或漫画）和界面字体。阅读时不再弹出待同步条数，出现异常可点搜索旁的叹号。回收站支持批量恢复和永久删除。手动扫描导入需要先[只读挂载导入目录](deploy/cloud/README.md#从服务器扫描导入)。

在网页「设置 → AI 设置 → AI 服务」管理模型和供应商。翻译、朗读和文字识别各有独立设置，联网搜索位于「AI 设置 → AI 工具」。已连接的手机、电脑下次同步时会跟随开启同步的服务，调用经原云库转发，密钥留在云端。需要不同服务时，在客户端「设置 → 同步 → 云库服务」逐项选择「仅用本机配置」。

![](./docs/images/cloud-handoff.png)

| 功能模块 | 详细说明 | 状态 |
| --- | --- | --- |
| 多种格式 | EPUB / PDF / CBZ / MOBI / AZW3 / FB2 / TXT | ✅ |
| 云书库 | 书籍、进度、时长、笔记、想法与会话跨端续用 | ✅ |
| AI 会话 | 选中文字提问，预览引用原文，在另一台设备上继续追问 | ✅ |
| 自定义阅读体验 | 调整字间距、段间距、行间距与边距<br>自定义字体大小、样式与字重<br>配置阅读配色、背景图片<br>设置对齐方式与自定义样式 | ✅ |
| 记录笔记 | 多配色与样式选择<br>按时间、章节排序并可按颜色筛选<br>导出 TXT/Markdown/CSV 等多种格式<br>一键生成美观卡片便于分享 | ✅ |
| 阅读统计 | 记录阅读时长<br>按年/月/周/日维度查看<br>阅读热力图呈现习惯变化 | ✅ |
| 其他 | 听书功能：支持多模型、语速、音色与定时<br>书籍全文翻译：原文、译文对照阅读<br>节省空间：云端上传节省本地存储，随用随下<br>简繁转换：中文简繁体一键转换 | ✅ |

### 我遇到了问题，怎么办？

请记录应用版本、系统版本和复现步骤。分享日志前请移除书名、原文、口令与地址等私人信息。

### 截图
| ![](./docs/images/zh/wide1.png) | ![](./docs/images/zh/wide2.png) |
| :--------------------------: | :--------------------------: |
| ![](./docs/images/zh/wide3.png) | ![](./docs/images/zh/wide4.png) |
| ![](./docs/images/zh/wide5.png) | ![](./docs/images/zh/wide6.png) |
| ![](./docs/images/zh/wide7.png) | ![](./docs/images/zh/wide8.png) |

| ![](./docs/images/zh/mobile1.png) | ![](./docs/images/zh/mobile2.png) | ![](./docs/images/zh/mobile3.png) |
| :----------------------------: | :----------------------------: | :----------------------------: |
| ![](./docs/images/zh/mobile4.png) | ![](./docs/images/zh/mobile5.png) | ![](./docs/images/zh/mobile6.png) |
| ![](./docs/images/zh/mobile7.png) | ![](./docs/images/zh/mobile8.png) | ![](./docs/images/zh/mobile9.png) |

## 支持上游项目
如果你喜欢安读，请考虑捐赠支持项目。您的支持将帮助我优化功能、修复问题，并为您带来更好的阅读体验！感谢您的慷慨支持！

❤️ [捐赠](https://anxcye.com/home/7)

## 构建
希望从源码构建安读？请参考以下步骤：
- 安装 [Flutter](https://flutter.dev)。
- 克隆并进入项目目录。
- 运行 `flutter pub get` 。
- 运行 `flutter gen-l10n` 生成多语言文件。
- 运行 `dart run build_runner build --delete-conflicting-outputs` 生成 Riverpod 代码。
- 运行 `flutter run` 启动应用。

您可能遇到 Flutter 版本不兼容的问题，请参考 [Flutter 文档](https://flutter.dev/docs/get-started/install)。
