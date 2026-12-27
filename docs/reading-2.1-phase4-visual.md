# 2.1 第四阶段 · 网页导航、设置和阅读统计

## 问题界定

对照[接手计划](reading-2.1-takeover.md)、[原计划第 3 节](reading-2.1-plan.md)和冻结版 2.0.17 的首页、设置、统计与对应测试。目标是让同一云库的设备和浏览器沿用同一组可共享偏好，改完能看见效果，编辑统计时保护其他设备的阅读记录。验证使用临时空库和合成文本，未改冻结版、连接生产库或调用收费服务。

## 用法与实现

| 操作 | 行为与边界 |
| --- | --- |
| 首页与搜索 | 宽度超过 600 px 时左侧显示品牌标识和导航，600 px 及以下改用底栏。书架、统计、AI、笔记和设置是一级页面。底栏保留全库搜索按钮和连接标志，也支持 Ctrl/Cmd + K。可关闭统计、AI 和笔记入口，或让底栏在下滚时收起，上滚或键盘聚焦时恢复。 |
| 外观 | 六套主题，跟随系统、浅色和深色，另有 OLED 纯黑和墨水屏。墨水屏切至白底黑字和黑边，系统或浏览器要求减少动效时关闭导航、AI 入场和统计图过渡。浏览器的减少动效选择按库在本机保存。 |
| 共享设置 | 网页读取数值，不在打开时回写默认值。主题颜色使用原生 ARGB 和逐项时钟，导航、书架、看板、阅读、笔记、漫画与 PDF、朗读和翻译沿用原生分组。网页只提交改过的字段。服务端在同一事务合并旧设备发来的快照，同项并发冲突保留版本，网页不能用默认值覆盖冲突。旧网页外观仅作缺项回退。原生云库没有设置过外观同步时默认读取，按账号明确关闭的选择继续生效。 |
| 阅读与服务 | 设置按外观、阅读、AI、服务、设备分组。接入默认排版、字体管理、漫画、分章与正文替换、会话压缩、翻译与朗读、搜索和 PDF 识别设置。共享偏好不授予工具权限，不开启自动发送原文，不搬运密钥、设备音量和系统音色。服务密钥在专用设置中提交，更改引擎、协议或地址时清空相关未提交密钥。 |
| 模型 | 无内置供应商时按需添加。支持 Chat Completions、Responses、Anthropic 和 Gemini，默认模型和其他模型在同一供应商下维护。对话、想法、翻译、识别和标题可各选模型或跟随默认，显示已保存的实际目标。推理强度仅对兼容模型生效。测试连通性由用户确认。 |
| 旧资料与设备 | 设置初次只查询有无旧资料，进入历史资料才下载，保留原始归属和版本，只读查看与导出。可重命名和吊销设备、创建 SQLite 热备份。热备份只含数据库，换机恢复仍需整库备份。 |
| 统计 | 可切换周、月、年、全部，点击柱形图下钻，用年度热力图定位到日。排行可开书籍详情、筛选明细、翻看更多书目与明细。看板可增减、排序和恢复默认，兼容 13 个历史类型，已停用的“继续阅读”仅保留在旧布局。两张趋势卡各自切换近 7 天或 30 天。即将读完按原生在读状态取进度至少 60% 的前五本。随机划线每次只返回一条、只含定位和引文所需字段。 |
| 时长 | 补录或修改时明确单日总量，保留秒数。可清除单日或所选时段内一本书的时长。事务内核对显示的总时长，变化时返回 409 并刷新。删除记录各个写入设备的已清除量，旧计数重传不回流。离开统计页前可撤销，以补回增量的方式保留期间新读的时间，重复撤销请求只生效一次。 |

## 验证和复跑

证据目录为 `/root/anx-reader-2.1-review/evidence/phase34/visual/`。浏览器脚本在回环地址启动独立临时 Dart 云库和 Vite，使用独立浏览器上下文和合成手机凭据，退出时清理服务与数据。可在 `/root/anx-reader-2.1` 运行以下命令。

```bash
export PATH=/tmp/flutter/bin:$PATH
export TMPDIR=/root/anx-reader-2.1-review/work/tmp
out=/root/anx-reader-2.1-review/evidence/phase34/visual
CHROME=/tmp/chromium node "$out/check.mjs"
CHROME=/root/anx-reader-2.1-review/work/pdf/chromium node "$out/check.mjs"
(cd server && dart test -r expanded test/shared_display_test.dart)
(cd server && dart analyze lib/services/{shared_preferences,preference_policy}.dart lib/routes/{sync_routes,taxonomy_routes,ai_routes}.dart test/shared_display_test.dart)
(cd web_client && node_modules/.bin/tsc --noEmit && node_modules/.bin/vitest run src/__tests__/{visual-settings,web_client}.test.ts)
flutter test --no-pub test/service/work_preferences_codec_test.dart test/widgets/reading_statistics_test.dart test/widgets/home_navigation_test.dart -r expanded
```

- `browser138.log` 和 `browser158.log` 记录 Chromium 138.0.7204.0 和 158.0.8127.0。合成检查覆盖未登录、空库无反推、320/360/600/601/1220/1320 px、主题和减少动效、自动隐藏、另一设备更新导航、设置面板宽度、设备改名和撤销后返回 401。用本地无效域名配置两个模型，翻译指定第二个并选择中等推理，再恢复自动跟随。模拟阿里云凭据只填一项时禁止保存，切到 OpenAI 后密钥框为空。
- 用 32 本合成书和 97 条逐书逐日记录检查更多条目、看板、热力图和修改。单日 3621 秒改到 1041 秒后清除，再推旧计数仍为 0，手机累计增加 17 秒后只显示 17 秒。整段清除 66 天后旧值仍不回流，手机新读 10 秒，再撤销，原当日 17 秒与新增相加得 27 秒。
- 截图按浏览器主版本区分，可看 `158-appearance.png`、`158-ink.png`、`158-models.png`、`158-heatmap.png`、`158-ranking.png`、`158-edit.png`、`158-undo.png` 和同目录各设置页。
- `flutter.log` 含 32 项原生偏好和部件测试。`server.log` 含两组接口集成检查，覆盖历史资料摘要和原始版本、偏好合并、冲突、密钥过滤、非法值、双写入端与重复撤销。`vitest.log` 含 11 项网页单元检查。静态检查见 `tsc.log` 和 `dart-analyze.log`。

## 仍需核对的边界

- 这里的两端为浏览器与合成设备接口。尚未在 Android、Windows 安装包和 Safari 真机上复验这条路径，未验证实际软键盘、墨水屏硬件刷新或多端逐像素一致性。全库检索、PDF、漫画、EPUB、翻译和朗读的深层流程另由各专项核对。
- 看板和长列表按需展示，热力图按日密排，手机可横向滚动，也可用日期字段补录。32 本合成书只证明越过原有的 30 本和 60 条展示上限，无法据此推断大型书库的耗时。统计接口仍返回全部逐日记录。
- 本轮未正式编译、打包和发布。应与各专项结果合并后，按阶段分别核对编译与发布条件。
