# 第四阶段 · 会话中的只读书库工具

## 问题界定

冻结版 2.0.17 的现役入口在 `lib/service/ai/tools/ai_tool_registry.dart`，合并工具还要核对 `scoped_query.dart` 和 `tool_selection.dart`。标签字典和单书标签共用一次工具声明，当前章和指定章也是如此。两组工具内部仍需分别验证权限。网页沿用十个授权标识，书籍和分组采用云库的稳定键。

本页核对[只读工具](../server/lib/services/library_tools.dart)、[会话路由](../server/lib/routes/ai_routes.dart)和[工具传输](../server/lib/services/model_transport.dart)。[网页普通搜索](reading-2.1-phase4-search.md)独立运行。正文证据检索、笔记搜索、联网、写入建议与可视化沿用各自入口。

## 用户可控的范围

默认无权。服务端按已保存会话本轮提供的权限和读者问题准备声明。没有匹配到的已授权工具可由模型用 `discover_tools(query)` 分次查找，每次最多返回三个名称，下一轮才可调用。声明和发现阶段不会执行查询。模型真正调用后，工具结果会随会话发给本轮使用的模型，请只开放问题所需的范围。切换会话版本、取消请求、当前书被删除或换版时，路由提供的检查函数拦截过时结果。

| 授权标识 | 模型可用工具 | 输入与返回范围 |
| --- | --- | --- |
| `bookshelf_lookup` | `bookshelf_lookup` | 可用 `query` 按标题或作者查找，`groupKey` 和 `format` 精确筛选。只列未删除书，含分组、进度及最近阅读时间。`foldersOnly=true` 按名称分页列出文件夹，含空目录，省略书目、标签与手动排序。整理提议权限不能替代此查询授权。 |
| `tags_list` | `query_tags` | 省略 `bookKeys` 仅查标签字典。 |
| `books_tags_list` | `query_tags` | `bookKeys` 指定 1 至 20 本书，只查这些书的标签。空数组报错。 |
| `reading_history` | `reading_history` | `scope` 为 `book` 或 `library`。可指定 `bookKey`、起止日期 `from`、`to`，日期格式 YYYY-MM-DD，两端均计入。分书分日扣除已清理时长，给出整个筛选范围的秒数及活跃天数。 |
| `current_reading_metadata` | `current_reading_metadata` | 无参数。返回所附书籍信息、进度、阅读位置，区分阅读器位置和已保存位置。 |
| `current_book_toc` | `current_book_toc` | 返回本版 EPUB 导航树或 PDF 书签树。保留分组、空标题、同名章节和纯图片页，可确定时附当前章节。目录仅供导航，读正文需另获授权。 |
| `current_chapter_content` | `read_chapter` | 需要当前阅读位置，省略 `href` 只看当前章或页。 |
| `chapter_content_by_href` | `read_chapter` | 指定本版目录里的精确 `href`。两个读章授权都可选 `maxCharacters`，范围 500 至 12,000，超长时明确标注截断。 |
| `calculator` | `calculator` | `expression` 支持小数、括号、加减乘除和乘方。只解析算术，采用浮点数，拒绝无穷和无效结果。 |
| `current_time` | `current_time` | 返回 UTC 时间和时间戳，有浏览器偏移量时附本地时间，`includeTimezone` 控制是否附分钟偏移。 |

列表支持 `limit` 和 `offset`，默认 20 条、每页至多 50 条。仅授权当前章时，模型传入指定章参数会被拒绝。阅读历史默认为所附书，要求全库时还会检查读者本轮是否明确提出跨书统计。只在引文、引用块里出现的全库指示不能扩大范围。同名书无明确指代时要求澄清。自然语言范围检查使用中英文规则，遇到未识别的说法可能需要重述。

## 与冻结版差异和验证范围

冻结版 `current_book_toc_tool.dart` 递归序列化阅读器的目录。Foliate 从 1 开始标层级，按先父后子的顺序从 0 编号。EPUB 3 优先读标为 toc 的导航列表，链接没文字时取 title 属性。EPUB 2 读 NCX 的 navMap。冻结版 PDF 的 `pdf_reading_page.dart` 从 0 开始标层级，书签用 `pdf_toc_0` 这样的编号。没有目标页的分组也保留。当前页取不晚于这一页的最近书签，标题空时当前位置显示 Page 和物理页码，书签本身仍保留空标题。

2.1 用书籍键和原件摘要限定本轮所附书。新增[目录提取与分页](../server/lib/storage/book_outline.dart)和[共享 EPUB 导航解析](../packages/anx_sync_core/lib/epub_extractor.dart)。目录、读当前章、读指定章分开授权。目录不返回正文、引用编号、本机路径或外链。它不会改动阅读位置、建索引或启动 OCR。

- 返回树保留 `id`、`title`、`level`、`children` 和 `formattedPercentage`。EPUB 开始百分比按可线性阅读的 spine 项未压缩大小计算，同文件的多个锚点可有相同百分比。PDF 按书签目标页之前的页数占比计算。网页读章工具沿用内部 CFI 作为 `href`。无目标分组、外部链接和找不到的锚点留空，避免误读第一页。即使目标有效，纯图片页也可能没有可读文字。
- 保留 2.1 的 EPUB 缺目录回退，使用标题、文档标题或文件名，标注 `source: inferred headings`。没有书签的 PDF 返回空目录。PDF 使用现有 Poppler 套件的 `pdfinfo` 和 `pdftohtml` 读取页数及书签树，不列正文命中页。授权读 PDF 时仍按物理页读取文本层和已有人工校正，空白页不会借用下一页。
- `totalEntries` 和 `offset` 计入全部层级。单次最多 50 个节点，目录 JSON 另限 24,000 字节，标题保留至多 180 个 UTF-16 单元。续页按 `nextOffset` 取回，跨页子节点带原始层级和 `parentId`。单轮最多调用三次。超出 10,000 节点或层级数值 32 的目录会被拒绝。EPUB 目录、按位置读章和原文精确定位使用文件流读取 ZIP，单个 XML 或章节上限为解压后 8 MiB。提取目录另限制所解析的正文文件合计 128 MiB。图片和字体不计入这些额度。读章只解压所选 spine 项和必要的元数据、导航文件，避免跨章拼接文字导致定位偏移。PDF 提取书签时只转换首页，忽略图片，XML 输出限 4 MiB。
- 仅在本轮有位置且可以确定当前章节时附 `currentLocation`。PDF 的当前位置百分比按当前物理页计算。EPUB 的网页工具收到 CFI，没有实时排版进度，只有位置与已保存进度一致时附百分比。用户自定义分章覆盖、损坏文件、加密 PDF、不同 Poppler 版本及全部非标准目录结构未验。时间工具仍使用浏览器分钟偏移量，不提供地区时区名称。

用临时 SQLite、合成 EPUB 和中文 PDF 运行[工具回归](../server/test/library_tools_test.dart)与传输用例，共 20 项通过。新增核对 EPUB 3 嵌套目录、NCX、重复锚点、空标题、图片页、无目标分组、失效位置、跨页续取与大分组、PDF 书签树、空白页和无书签原件。另跑共享提取器和原生章节隔离回归共 10 项通过。原有用例覆盖默认无权、发现、标签和章节分权、越界、撤权、换版、重复文字定位、空白页、同名书歧义、清理阅读时长、表达式边界与半小时时区。核对了读章和目录调用前后的 SQLite 总写入次数未变。

复用[全文搜索的大书样本](../server/test/large_epub_fixture.dart)，默认放入 129 MiB 图片占位数据，另用 491 MiB 复跑，后者整书 515,859,119 字节。两个样本均能从 3,203 项目录取到末章，精确位置保持 `epubcfi(/6/6406!/4/6,/1:4,/1:8)`，当前章与按目录指定章读到同一份末章原文。只有目录授权时取不到正文，只有当前章授权时拒绝传入指定章参数。另用高压缩比的超限 container、OPF、正文分别核对拒绝路径，并对照有无目录锚点时跨段短语的定位结果。

证据在审查目录 `evidence/phase34/toc/` 的 `test.log`、`large.log`、`flutter.log`、`analyze.log` 和 `poppler.log`。在 2.1 项目根目录复跑，PDF 用例需先装 Poppler 工具套件及中文编码资源。此次本地核对使用临时目录的 Poppler 25.03.0。

```sh
(cd server && dart test test/library_tools_test.dart test/model_transport_test.dart -r expanded -j 1)
(cd server && ANX_SEARCH_EPUB_MIB=491 dart test test/library_tools_test.dart -r expanded -n 'large EPUB keeps|targeted EPUB reads|quote matching')
flutter test --no-pub test/service/book_index/epub_extractor_test.dart test/service/book_index/chapter_isolation_test.dart -r expanded
```

这组测试直接调用服务端工具和模拟传输，不覆盖真实供应商的工具选择、网页授权控件或真实数据。未使用付费模型、生产书库或外部构建。
