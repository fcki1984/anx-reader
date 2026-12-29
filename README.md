**English** | [简体中文](README_zh.md) | [Türkçe](README_tr.md) | [Русский](README_RU.md)

<br>

<p align="center">
  <img src="./docs/images/Anx-logo.jpg" alt="Anx-logo" width="100" />
</p>
<h1 align="center">Anx Reader</h1>

A fork of [Anx Reader](https://github.com/Anxcye/anx-reader) for Android, Windows and the web.

[Download Android and Windows](https://github.com/fcki1984/anx-reader/releases) · [Host Anx Cloud](deploy/cloud/README.md) · [2.1.0 checks](docs/reading-2.1-prebuild.md) · [2.1.1 development checks](docs/reading-2.1.1-verification.md) · [2.1.2 web changes](docs/reading-2.1-web-polish.md) · [2.1.3 development checks](docs/reading-2.1.3-verification.md)

1. **Read offline.** Install a release marked 2.1.x. Most Android devices use `arm64-v8a`. Choose `universal` if unsure. Windows has an installer and a portable ZIP. Neither requires an account.
2. **Read across devices.** Set up a private, single-user Anx Cloud server with HTTPS. Open its site in a browser or go to **Settings → Sync → Connect to a cloud library** in the app. Enter the site address, password and device name. Preview the library, select it for the next launch, then restart the app. The web interface is in Simplified Chinese.

**2.1.2** lets you choose books or comics as your default shelf and pick an interface font under 设置 → 外观. If syncing needs attention while you read, open the alert next to search. You can now restore or permanently delete several books from the bin. To scan a folder for imports, [mount it read-only](deploy/cloud/README.md#从服务器扫描导入).

Manage providers and models under 设置 → AI 设置 → AI 服务. Translation, speech and OCR have their own settings. Web search is under AI 设置 → AI 工具. Connected phones and computers pick up changes on the next sync for each enabled group. The server forwards requests and keeps provider keys. You can keep a local service on any device under Settings → Sync → Cloud services.

![](./docs/images/cloud-handoff.png)

| Feature | Details | Status |
| --- | --- | --- |
| Format Support | EPUB / PDF / CBZ / MOBI / AZW3 / FB2 / TXT | ✅ |
| Cloud library | Share books, notes, discussions and reading progress between devices | ✅ |
| AI conversations | Ask about selected text, check cited passages and continue a conversation on another device | ✅ |
| Custom Reading Experience | Tune letter, line, paragraph, and margin spacing<br>Adjust font size, style, and weight<br>Customize themes, backgrounds, alignment, and styles | ✅ |
| Notes Workspace | Multiple color/style presets<br>Sort by time or chapter with color filters<br>Export to TXT/Markdown/CSV<br>Create shareable, well-designed cards | ✅ |
| Reading Insights | Track reading time<br>View daily/weekly/monthly/yearly stats<br>Visual heatmap reveals reading habits | ✅ |
| Advanced Extras | TTS with multi-voice, speed, tone, and sleep timer controls<br>Full-book translation with side-by-side view<br>Store books in the cloud and download on demand<br>One-tap simplified/traditional Chinese conversion | ✅ |

## I Encountered a Problem, What Should I Do?

For this fork, record the app version, platform and reproduction steps. Remove private data before sharing logs.

### Screenshots
| ![](./docs/images/wide1.png) | ![](./docs/images/wide2.png) |
| :------------------------------: | :----------------------------: |
|   ![](./docs/images/wide3.png)   |  ![](./docs/images/wide4.png)  |
|   ![](./docs/images/wide5.png)   |  ![](./docs/images/wide6.png)  |
|   ![](./docs/images/wide7.png)   |  ![](./docs/images/wide8.png)  |

| ![](./docs/images/mobile1.png) | ![](./docs/images/mobile2.png) | ![](./docs/images/mobile3.png) |
| :----------------------------: | :----------------------------: | :----------------------------: |
| ![](./docs/images/mobile4.png) | ![](./docs/images/mobile5.png) | ![](./docs/images/mobile6.png) |
| ![](./docs/images/mobile7.png) | ![](./docs/images/mobile8.png) | ![](./docs/images/mobile9.png) |

## Upstream donations
If you like Anx Reader, please consider supporting the project by donating. Your donation will help me maintain and improve the project.

❤️ [Donate](https://anxcye.com/home/7)

## Building
Want to build Anx Reader from source? Please follow these steps:
- Install [Flutter](https://flutter.dev).
- Clone and enter the project directory.
- Run `flutter pub get`.
- Run `flutter gen-l10n` to generate multi-language files.
- Run `dart run build_runner build --delete-conflicting-outputs` to generate the Riverpod code.
- Run `flutter run` to launch the application.

You may encounter Flutter version incompatibility issues. Please refer to the [Flutter documentation](https://flutter.dev/docs/get-started/install).

## Upstream signing and sponsors
- Committers and reviewers: [Members team](https://github.com/anxcye/anx-reader/graphs/contributors)
- Approvers: [Owners](https://github.com/anxcye)
- [Privacy Policy](https://anx.anxcye.com/privacy.html)
- [Terms of Service](https://anx.anxcye.com/terms.html)

### Sponsors
| ![signpath](https://signpath.org/assets/favicon-50x50.png) | Free code signing on Windows provided by [SignPath.io](https://about.signpath.io/),certficate by [SignPath Foundation](https://signpath.org/) |
|------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------|

## License
This project is licensed under the [MIT License](./LICENSE).

Starting from version 1.1.4, the open source license for the Anx Reader project has been changed from the MIT License to the GNU General Public License version 3 (GPLv3).

After version 1.2.6, the selection and highlight feature has been rewritten, and the open source license has been changed from the GPL-3.0 License to the MIT License. All contributors agree to this change(#116).

## Thanks
[foliate-js](https://github.com/johnfactotum/foliate-js), which is MIT licensed, it used as the ebook renderer. Thanks to the author for providing such a great project.

[foliate](https://github.com/johnfactotum/foliate), which is GPL-3.0 licensed, selection and highlight feature is inspired by this project. But since 1.2.6, the selection and highlight feature has been rewritten.

And many [other open source projects](./pubspec.yaml), thanks to all the authors for their contributions.
