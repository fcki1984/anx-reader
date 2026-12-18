# 2.0.5 修订版 · 阅读检索与追问实测

## 问题界定

读者可以继续问「我说的是书里的渡船规定，能把修改前后的原文给我吗」。本轮关心的是应用能否把这一问交给同一段会话、允许再查、让读者当场核对、关掉后接着读。首轮漏查仍影响体验，单独记录。预览错书、未授权读取、丢失进度或把不存在的编号链接到其他段落，仍算应用错误。

**结果**　五本英文长书共 50 题，首轮混合检索前五条有 29 题找齐依据。三组自编中文对话经一到两次追问，最后一轮均能从应用中核对需要的原文。首次三组都有引文，重复测试有一组只列出了查阅材料。两组测试材料、任务、评分都不同，不能把两者拼成 50 题追问后的成功率。也没有用本机小模型的结果推算线上主模型的表现。

## 追问能解决什么

使用本机 Qwen3-4B-Instruct-2507，Q4_K_M，温度 0，种子 42，上下文 8,192。输入自编的[十章短文](../test/fixtures/embedding_bench/reading_dialog.tsv)，接通正文检索、目录、按目录读章、当前章、笔记五个工具。每组从空会话开始，组内保留此前的问答。模型自己选工具和查询词。最后一问提示查原文和给出处，没给段号和答案。

| 连续讨论 | 最初的问题 | 追加问题后 | 复核 |
|---|---|---|---|
| 施肥与收成，3 轮 | 没查书就谈试验结果 | 要求核实八月到底记录了什么 | 取到第 5 段。试验只记叶数，未测收成，无法证明增产。 |
| 过河与急救，3 轮 | 把红线理解成比喻 | 说明问的是渡船，要求对照修订前和例外 | 取到第 4、7 段。区分一般停航与病患转运。最后一句受测试输出上限截断，两项依据在截断前均已给出。 |
| 河岸种植与表决，2 轮 | 找对内容，只有章名 | 要求提供两处可核对的出处 | 取到第 1、10 段。两轮返回顺序变了，按当轮编号解析仍正确。 |

[逐轮原问](../test/fixtures/embedding_bench/reading_retry.tsv) · [实际工具参数、返回顺序与回答](../test/fixtures/embedding_bench/reading_retry_results.tsv) · [编号回放](../test/widgets/interactive_reply_test.dart)

实测发现模型会写 `[source:1]`、`[source 2]`、`[来源：1]` 或 `[1，2]`。修订版能识别这些格式，排除普通 Markdown 链接、行内代码和普通代码块。不存在的编号显示失效，不借用上一轮编号。识别出编号仅说明能核对，引文是否支持结论仍需人读。

[首次对照记录](../test/fixtures/embedding_bench/reading_results.tsv)保留失败。前 7 道有答案题，旧对照 1 题有完整引文，改后只提供正文工具时 4 题，提供上述五种工具时 2 题。另两道无答案题未提供编号。对照还包括目录、笔记同意和拒绝三题，模型有一次选错了章节。笔记获准后能结合正文，拒绝时无法读取。工具可用不保证模型每次都会查。对话使用本地回环服务，不发送读者的书或笔记。

### 目录与正文分开核对

本机模型对「书中第二章叫什么」一度按正文相似顺序列章节，漏掉了第二章。把查目录规则写到所有问题后，虽然能答「二、测量」，但重试三组问题时，模型只给一组提供了完整的当轮编号。渡船问题只读到了修订章，还把章节号写成了来源。放弃这版指令。最终将查询章名、数量、目录与正文检索分开，仅当有权限且询问目录结构时才引导查目录。章节编号与来源编号分开，模型给出的无效编号仍会标记失效。

用保留的方案[重新跑完八轮](../test/fixtures/embedding_bench/reading_retry_recheck.tsv)后，三组末轮又都取到必要段落。渡船和种植两组给出了编号，种植组在编号后附带了包含顿号的章名，已加入解析与回放。施肥组引用原话并正确说明试验不能证明增产，但把工具调用写到文末，没有给来源编号。此时应用只显示实际查到的材料，读者仍能点开原文。两次运行中相同问题的模型行为会波动，不能依赖生成格式始终一致。

## 五本长书

采用 Project Gutenberg 无图 EPUB，分别为 [Pride and Prejudice](https://www.gutenberg.org/ebooks/1342)、[On Liberty](https://www.gutenberg.org/ebooks/34901)、[The Chemical History of a Candle](https://www.gutenberg.org/ebooks/14474)、[The Autobiography of Benjamin Franklin](https://www.gutenberg.org/ebooks/20203)、[Harvard Psychological Studies 第一卷](https://www.gutenberg.org/ebooks/16266)。每本 10 题，中文和英文各半。先定 [30 题](../test/fixtures/embedding_bench/long_books.tsv)，再用另 [20 题](../test/fixtures/embedding_bench/long_books_check.tsv)复核改动。普通查找、会话文字检索、纯向量、混合检索分别执行。

| 判定口径 | 文字检索 | 纯语义 E5-small | 修复前混合 | 修复后混合 | 修复后混合再带最多两段邻文 |
|---|---:|---:|---:|---:|---:|
| 预先指定的原文都在结果里 | 18 | 25 | 26 | 26 | 29 |
| 人工核对后也接受能独立说明同一事实的其他原文 | 18 | 28 | 29 | 29 | 30 |

第二行增加三处可替代依据，分别涉及伊丽莎白的自责、缺少争辩的代价、富兰克林的美德表格。[逐题结果](../test/fixtures/embedding_bench/long_books_results.tsv)保留原始判分，[人工复核](../test/fixtures/embedding_bench/long_books_review.tsv)单列依据。用原问题比较，修订前后同分。不能声称混合模式普遍大幅超过语义检索。

- **原句查找**　对 50 题涉及的 54 个定位短语逐一用普通关键词模式查找和还原，按书和短语去重为 51 个。另对 83 次查询的前五条共 415 条结果校验定位和文本摘要，均能取回原文。这只验证这批可提取的正文。
- **跨语言**　按预定原文计，英文问英文书 20/25，中文问英文书 6/25。只把中文问题交给本机模型[改写成英文](../test/fixtures/embedding_bench/long_books_rephrased.tsv)后为 19/25。增加 14 题，丢失 1 题，出现把人物换成另一个人的错误。没有在普通检索中引入自动模型调用。
- **分散证据**　四道需要两处依据的问题，单次找齐 0 题，接受替代出处后为 1 题。英文改写找齐 2 题。人工[拆成八次查找](../test/fixtures/embedding_bench/long_books_followup.tsv)再合并，每题都能凑齐依据。这说明补查有用。拆题由人完成，不能当作模型自主成功。
- **性能**　五本书分别提取 1,514、667、525、897、2,826 段。本机首次建立向量索引约 52、20、18、30、99 秒。未在手机上测这些耗时。

## 中文书与改动取舍

[《如何阅读一本书》44 题](../test/fixtures/embedding_bench/reference_results.tsv)为已重复使用的诊断题，逐题列出所需事实和替代段，`+` 表示必须同时满足，`|` 表示任一段即可。没有把读者的书或向量库放进仓库。

| 编码器 | 文字检索 | 纯语义 | 修复前混合 | 修复后混合 | 加邻文 |
|---|---:|---:|---:|---:|---:|
| E5-small | 13 | 27 | 30 | 31 | 34 |
| BGE | 13 | 26 | 27 | 27 | 30 |

保留同章、同一文档中两段之间语义排名更高的遗漏段。第 22 题先前取到第 359、361 段，修复后补入说明哲学家倾向的第 360 段。原先按旧编号口径计的成绩另保留在[前次复测](reading-2.0.5-retrieval-recheck.md)。书名、人名与特定测试段号没有写入排序逻辑。

提高文字权重，两套模型各降 1 题。扩大中文二字扫描，E5 从 30 降到 27，BGE 从 27 到 28，查询中位耗时约从 30 增至 61 毫秒。额外保留一个文字结果，首批多找对 1 题，另一批丢了 1 题。这三项均未采用。E5-base 纯语义为 29/44，本机峰值约 1.13 GB。MiniLM 对 E5 的前八条重排为 33/44，平均每题多花约 440 毫秒。保持现有索引和模型。现有证据同时指向语言、查询、排序与模型选择，无法只归因于嵌入模型。

## 复查方法

- [长书测试](../test/fixtures/embedding_bench/long_books.dart)读取 `ANX_LONG_BOOKS` 下的 `lit`、`phil`、`science`、`history`、`psych` 五个目录，每个目录放一份 `sample.epub`。将 `ANX_TEST_MODELS` 指向含 `e5/model.onnx` 和 `e5/tokenizer.json` 的测试模型根目录。用 `flutter test --no-pub -j1 -r expanded test/fixtures/embedding_bench/long_books.dart`。每书单独建测试库，版本变动可能导致定位短语或段号改变。
- [对话测试](../test/fixtures/embedding_bench/verify_dialog.dart)使用同一测试编码器，另需在本机回环地址的 18592 端口启动兼容模型，模型名 `qwen3`。执行 `EVIDENCE_FIXTURE=reading_retry EVIDENCE_OUTPUT=/tmp/reading-retry.jsonl EVIDENCE_TOOLS=reader flutter test --no-pub -j1 -r expanded test/fixtures/embedding_bench/verify_dialog.dart`。该脚本记录实际回答，答对与否按上表核对，测试进程成功仅表示流程走完。
- [端到端会话回归](../test/service/reading_evidence_flow_test.dart)用脚本驱动工具，验证补查、同名书隔离、笔记授权、无效编号、打开预览和保持原进度。常规组件回归可离线重放三组追问的实际编号，不要求安装对话模型。
