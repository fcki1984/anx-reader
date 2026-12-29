# 第四阶段 · 大文件上传、中断与重试

> 此页记录初版整文件传输。2.1.3 开始的分块上传、补传和新版确认见[开发与验收记录](reading-2.1.3-verification.md)和[自托管说明](../deploy/cloud/README.md)。

## 问题界定

对照[接手约定](reading-2.1-takeover.md)、[阶段计划](reading-2.1-plan.md)的 M1、[书架验收 L11–L12](reading-2.1-acceptance-library.md)和两轮审查中的 E2。审查曾指出整本书进入服务端内存。接手时普通书已经走流式写入，已测到 64 MiB。剩下的风险包括接近反代上限时请求阻塞、声明长度与实收不符、传输中断后残留文件、同一本书重传导致重复写入。

## 实际限制与用法

- [Nginx 示例](../deploy/cloud/nginx.conf.example) 的 `client_max_body_size 2g` 限制整个请求体，包含表单封装。网页选择书籍、补原件和新版预览均直接发送原文件，单本上限为 2 GiB（2,147,483,648 字节），TXT 为 32 MiB（33,554,432 字节）。同样大小的 2 GiB 文件加上 multipart 封装会超限。字体、背景和设备的原始 blob 请求也受整个请求 2 GiB 限制。VPS 同机导入和旧档迁移不经过此 HTTP 入口。
- 示例反代在普通 API 路径使用 HTTP/1.1，关闭请求和响应缓冲，读、写等待均为 600 秒，按相邻读写的间隔计算。客户端到反代的请求体读取超时仍取实际部署配置。[设备端](../lib/service/sync/cloud/cloud_sync_client.dart)用文件流和 Content-Length，发送超时 10 分钟，等待响应 2 分钟。慢速链路可能先超时。
- 网页按文件显示新增、重复、补件、在删除中和失败项。检查原件、连接或服务端存储后点「重试失败项」。会整份重传，刷新后需重新选文件。第一次实际上已保存而响应丢失时，重传会识别为重复，不覆盖进度或恢复删除中的书籍。

## 修复与验证

[上传校验](../server/lib/routes/upload_body.dart)统一核对 Content-Length、网页主动发送的文件大小、实际接收字节和上限。设备另核对 SHA-256，补件按原书身份核对。没有声明长度的旧客户端仍可分块上传，正常结束且未附校验值的短文件无法仅凭传输判断是否完整。书籍只做已有的格式、元数据和版本校验，不保证每个正文资源都可读。

[原件写入](../server/lib/storage/blob_store.dart)逐块等待写完，核对落盘长度，关闭后校验摘要并更名。单次同步摘要更新最多 256 KiB。[网页导入](../server/lib/routes/library_routes.dart)只在整个表单结束后发布第一份文件，保留跨数据块的分隔符和有限的表单头。设备绑定书籍、封面在更名前校验，数据库事务内再复查。已发布文件在最终事务发生并发冲突时仍可能成为未引用原件，沿用现有库清理机制，避免误删其他请求正在引用的文件。

[TXT 转换](../server/lib/import/book_importer.dart)仍需将受限文本读入内存。HTTP 入口的同一导入器依次转换，在后台 isolate 内生成 EPUB，轮到下一份前复查书库，防止三个同文请求生成三种随机标识的 EPUB。多份同时到达的 TXT 仍各自持有待转换的输入。启动时只清理暂存区中的 blob 临时文件和匹配转换器命名的目录与 EPUB，不跟随符号链接。

| 合成操作 | 观察结果 |
| --- | --- |
| Chromium 158 经 Vite 环回代理连接独立 Dart 临时服务，选择 2 GiB EPUB | 一次 POST 返回 201，书名、文件长度、原始 SHA-256 和 MD5 书籍键一致，暂存区空。再选多一个字节的文件，网页在发送前拦截 |
| 2 GiB 测试期间约每 225 ms 向 Dart 服务发健康请求 | 初次 39.12 秒，72 次探测 p95 为 604 ms，最慢 679 ms。限制单次摘要工作量并等待写入后 41.04 秒，175 次探测 p95 为 14 ms，最慢 48 ms |
| 内存抽样 | 优化后 Dart JIT 服务 RSS 从约 556.5 MiB 到峰值约 711.1 MiB。Chromium 页面 JS 堆增加约 2.3 MiB。采样不包括浏览器原生缓冲，不能作为内存上限或正式环境容量结论 |
| 空流、大小过小或过大、错误摘要、错误名称、截断表单和表单尾部中断 | 原先空原件和部分长度错误会被接受，截断表单会等待超时。修复后拒绝，库、正式文件和临时文件均空。逐字节拆分表单仍可无损保存全部 256 种字节 |
| 真实套接字以定长和分块方式写至中途断开，覆盖书籍、设备 blob 与字体 | 先确认临时文件已有内容，再断开，待清理后没有半本书。重传成功。另模拟临时文件被截短和目标目录不可写，返回 507，解除故障后可重试 |
| 三路并发上传同一原件、三路同一 TXT、设备向错误书籍或旧封面绑定 | 各组同书请求一次新增、两次重复。TXT 只留一份原件和一份 EPUB。无效绑定返回 409，临时文件和新增的未登记原件均为零。原生端可按原 TXT 身份重传已转换的 EPUB |
| 32 MiB TXT 导入并下载，与原始 SHA-256 比较 | 原文一致。原有 32 MiB 加一个字节的分块上传被拒。下载原件中途断开后用 Range 重读末段得到 206 和正确字节 |
| Chromium 上传 16 MiB EPUB，在服务端 201 后模拟浏览器未收到回执 | 通过真实失败清单重试，第二次 200，库内只有一本。协议用例复核服务端变更序号没有增加 |

## 复验入口与边界

[服务端回归](../server/test/book_upload_test.dart)和[网页回归](../web_client/src/__tests__/upload.test.ts)仅用临时目录或合成文件。在具备本地 Poppler 的环境执行以下命令。

```sh
cd server
ANX_UPLOAD_TEXT_LIMIT=1 dart test test/book_upload_test.dart test/shelf_test.dart test/edition_test.dart test/vector_clear_test.dart test/server_test.dart test/library_gc_test.dart test/library_backup_test.dart -r expanded
cd ../web_client
npm run typecheck
npm test -- src/__tests__/upload.test.ts src/__tests__/shelf-detail.test.ts src/__tests__/web_client.test.ts
```

服务端 55 项通过，跳过 1 项未配置的可选 ONNX 模型测试。上传相关 Dart 静态检查、网页类型检查及 14 项网页测试通过。独立复跑上传测试也覆盖包含中文、分号和百分号的表单文件名。

本地审查材料在 `/root/anx-reader-2.1-review/evidence/phase34/upload/`。浏览器按该目录的 `run.sh` 运行，默认生成 2 GiB EPUB。设置 `ANX_UPLOAD_BYTES=16777216 ANX_LOST_RECEIPT=1` 复查响应丢失。脚本启动和清理临时服务、书库、Vite 缓存及合成文件，保留日志和截图。对照 `limit-initial.log`、`limit-final.log`、`retry-final.log`、`protocol-final.log` 和 `book-upload-final.log`。首次未设置 Poppler 环境导致 PDF 版本预览用例失败，补齐本地工具路径后同组通过。并行修改设置页期间出现参数缺失，待该页更新后重跑类型检查通过。

只核对了 Nginx 示例文本，没有启动或更改反代。未测试真实网络、移动系统文件选择器、正式编译产物、并发多份 2 GiB 文件、实际磁盘耗尽或断电。2 GiB 样本由小篇正文与大型二进制资源构成，验证传输和登记，不能代表复杂漫画解码、超大正文排版或所有格式的内存开销。

## 追加核对 · 实际导入与逐本找回

对应[书库验收 L11、L12](reading-2.1-acceptance-library.md)。冻结版对照取自 `1dae4f7f` 的 `lib/service/book.dart`、`lib/service/kindle_import.dart` 和原混合导入记录。本轮复验使用独立本机服务和合成文件。

冻结版按文件最后一段扩展名判断，忽略大小写。原生允许 EPUB、MOBI、AZW3、FB2、TXT、PDF、CBZ。漫画和 PDF 分别调用各自的导入器，TXT 先转 EPUB 并保留原始摘要，其余交给 WebView 读元数据，Kindle 先查 Palm 记录头、加密标记和压缩类型。原生有系统分享入口，完成或取消后释放工作副本并保留来源文件。网页支持文件选择、多选、拖放到当前书架文件夹，另接受 FB2.ZIP。浏览器未接入系统分享目标，网页不删除用户选择的文件。

### 格式结果

通过网页读入真实的浏览器 File，经 `POST /api/books/import` 写入临时 Dart 服务。另一登录设备核对书籍键和原件，逐本下载后对比 SHA-256。进入实际阅读页后检查 Foliate 当前可见内容和 CFI，漫画检查解码后的图片尺寸，PDF 检查文字层和渲染像素。

| 输入 | 合成样本及实际打开结果 |
| --- | --- |
| EPUB | 混合大小写扩展名，章内文字可见 |
| MOBI | 未压缩、PalmDOC 字面量压缩、HUFF/CDIC 固定 8 位词典、MOBI6 与 KF8 合本。合本两段文字不同，读到的是 KF8 里的标记 |
| AZW3 | 有骨架和片段索引的独立 KF8，分别有、无可选 EXTH 头。两本均可见正文 |
| FB2 | UTF-8 原文、声明 Windows-1251 的西里尔字母原文 |
| FB2.ZIP | 子目录内小写文件、说明文件排在大写 BOOK.FB2 前、仅有首项旧式 XML。三本均显示预期正文 |
| TXT | UTF-8 和 GBK 两种。网页阅读转换后的 EPUB，下载原 TXT 与输入逐字节对应 |
| PDF、CBZ | PDF 实际绘制页面，漫画从两张合成图的 ZIP 解出首页 |

修复前，缺少 EXTH 的 KF8 会在构建版式时读取空对象。混合大小写的 FB2.ZIP 会误读第一项说明文件。修复后，KF8 缺少可选元数据时使用默认版式，Foliate 判断文件名及压缩包内 FB2 扩展名时忽略大小写。用本地 webpack 在临时目录复现了修改前的工作区资源，逐字节一致后再更新已跟踪的 `assets/foliate-js/dist/bundle.js`，SHA-256 为 `b8512e25066ae2af729877ec80c20ffc418494966896e0a53125f46bf42dc7dd`。

新书在临时文件改名和登记前校验。错误的 EPUB、PDF、CBZ、MOBI、FB2 和 FB2.ZIP 样本分别返回 400。Dart 测试还覆盖了不支持的压缩标记、缺正文和截断 XML，确认无暂存文件、无原件和书目残留。显式补件仍按旧版摘要和格式核对。文件名相同且内容不符不能覆盖旧本。已有书目的书名不改，新增 FB2.ZIP 默认书名去掉完整复合扩展名。

普通导入只做有界检查。PDF 允许开头带空白，无封面或第一页不能预览时仍可保留原件。EPUB、CBZ 检查 ZIP 头，带前导数据的漫画再交给现有漫画读取器检查。Kindle 检查记录表、头、未保护标记和支持的压缩类型。普通 FB2 在 4 MiB 内查 XML 根元素、正文和结构，更大的单文件只查开头的根元素，更大的压缩包内文不整项解压，保留原阅读器按目录选项的兼容行为。另存新版沿用完整检查和原有 128 MiB 上限。带正确头的损坏书、特殊编码或复杂排版仍可能在阅读时失败。未测试所有厂商变体、任意加密书、分卷漫画和原生系统分享真机。

### 逐本找回

390 像素宽的书架用选择器一次选 100 本，再切换文件夹拖入 11 本。只有这批上传的临时 503 由回环脚本模拟，所有成功重试均经过真实服务。两个文件夹各有一本同名不同内容的书。清单完整列出文件名、目标文件夹、原因，允许每本单独重试、重新选文件或整批重试。

- 单独重试一项后，另一个文件夹的同名项仍在。再次失败不会丢掉其他条目。
- 重新选文件替换一项后，原错误文件没有被整批重复提交。另一次用已存在的原件替代错误文件，返回 200 且书目数量不变。
- 整批重试仍有一本失败，再单独失败一次，恢复服务后可找回。最终 111 项分别比对书籍 MD5 键、原件 SHA-256 和目标文件夹，无重复、错位或遗漏。
- 清单只保留在当前书架页面。主动关闭、离开书架或刷新后需要重新选择文件。未添加后台上传或断点续传。

### 复查方法与记录

在仓库根目录准备 Dart、Python 3、本地 Vite 和 Playwright。设置 `EVIDENCE` 为本次输出目录，`PLAYWRIGHT` 为本机 playwright-core 入口，`CHROME` 或 `WEBKIT` 指向本机浏览器。执行 `node scripts/cloud_browser_import_matrix.mjs`。脚本调用 `scripts/cloud_format_fixture.py`、既有 EPUB 和 PDF 夹具，启动独立临时库和仅回环的 CLI、Vite，结束后删除书库及样本。无需真实存档、模型供应商或外部网络。

本机证据保存在 `/root/anx-reader-2.1-review/evidence/phase34/format/`。

- `matrix158-all.log`、`matrix138-repeat.log`、`matrix-webkit-all.log` 分别对应 Chromium 158、Chromium 138、WPE WebKit 27.2。每轮都核过 16 本正文及原件、6 次错误文件拒绝和 111 项找回。WPE 结果不能代替 iOS 真机。截图保留在同目录。
- `matrix-reader-before.log` 保留修复前两种打不开正文和三份坏书仍登记成功的对照。最初从浏览器响应直接取书籍键不可靠，已改为用源文件摘要在另一设备的书目中核对。Chromium 138 一次并行复跑在登录时被拒，原脚本提前选择了尚未绑定的端口，无法确认失败那轮的服务归属。脚本现从自己启动的 CLI 读取系统分配的回环端口，核对临时目录后再访问。重跑全部通过。
- `retry.log` 用新代码复跑 16 MiB EPUB，模拟服务端已保存、浏览器丢失 201 回执。重试返回 200，保留单一书目和同一版本，超 2 GiB 一个字节仍在发送前拦截。恰好 2 GiB 的传输沿用前文记录，本轮未重测。
- `dart-final2.log` 包含上传、书架、另存新版、服务和检索相关测试，排除独立的超大 EPUB 索引耗时样本，59 项通过，跳过 1 项需可选 ONNX 模型的测试。初次追加 CLI 测试时 ZIP 数据类型不符，改用 Uint8List 后重跑。Dart 静态检查、网页 `tsc --noEmit` 和上传、书架详情、书架笔记 12 项测试通过，见 `analyze-final.log`、`typecheck-initial.log`、`web-initial.log`。离线打包及资源对照见 `webpack-assets.log`、`webpack-after.log`。
