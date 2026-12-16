# 本地检索实验 · 量化 multilingual E5-small 与 E5-base

## 问题界定

**建议保留现有 E5-small，暂不把 E5-base 加入应用。** 在这组跨语言问题上，Base 把正确段落排在首位的次数从 45/64 增加到 48/64，但排进前三的次数同为 61/64。中文查中文时，首位命中从 26/32 降到 24/32。Linux 测试进程的峰值内存增加约 243 MiB，单书向量归档接近翻倍。

[发布计划](reading-2.0-release.md)还需要手机内存实测。本次仅在 Linux 上离线比较，未接入应用的模型选择或同步流程，也未验证 Android 或 iOS 的耗时、内存和可用性。

## 同一批问题，换模型后找到了什么

[合成语料](../test/fixtures/embedding_bench/cases.tsv)有 32 组内容，每组各有一段中文、一段英文和两种语言的问题。涵盖自然现象、学习方法、叙事手法、经济、统计和出版等主题。每次从目标语言的 32 个候选段落中找同一行的段落，按余弦相似度排序。这里比较纯向量检索，不叠加关键词或重排。

| 问题 → 目标段落 | Small 首位 | Base 首位 | Small 前三 | Base 前三 |
|---|---:|---:|---:|---:|
| 中文 → 中文 | 26/32 | 24/32 | 30/32 | 31/32 |
| 中文 → 英文 | 23/32 | 24/32 | 29/32 | 31/32 |
| 英文 → 中文 | 22/32 | 24/32 | 32/32 | 30/32 |
| 两个跨语言方向合计 | 45/64 | 48/64 | 61/64 | 61/64 |

跨语言首位净增 3 次，其中 10 次由未命中变为命中，7 次由命中变为未命中。例如，中文问「没有下雨，清晨草地为何还是湿的？」时，Small 没把解释露水形成的英文段落排进前三，Base 排到第一。中文问「台上的倡议与背后的场景为何显得讽刺？」时，Small 首位命中，Base 没排进前三。

这些问题共用 32 个主题，两个方向存在相关性。每题只有一个标注答案，未覆盖整书长段落、无答案问题、多处证据和真实读者的提问分布。当前结果不足以判断实际书库中哪款模型更准确。下一步值得用更大的同主题候选集和多答案标注复测，再决定是否投入手机验证。

## 速度和空间

2026-12-16 在 Linux x86-64 的 KVM 虚拟机运行。宿主报告 AMD EPYC 9634，分配 8 个逻辑 CPU。使用 Flutter 3.50.2、Dart 3.14.2、ONNX Runtime 1.22.0 CPU，算子内线程 2、算子间线程 1。两个模型放在同一文件系统，按 Small、Base 的顺序交替运行三轮，每次使用独立 Flutter 测试进程。三轮命中结果一致。下表的耗时和内存取三轮中位数。

| Linux 本机测量 | E5-small | E5-base |
|---|---:|---:|
| ONNX 模型 | 112.83 MiB | 265.74 MiB |
| 模型与分词器合计 | 129.12 MiB | 282.03 MiB |
| 加载分词器、建立会话并编码首个问题 | 1,285 ms | 1,781 ms |
| 64 段入库、编码和写入向量 | 557 ms | 1,586 ms |
| 已加载时单次检索 P50 | 6.01 ms | 14.51 ms |
| 已加载时单次检索 P95 | 7.74 ms | 18.91 ms |
| 加载前进程 RSS | 128.00 MiB | 128.32 MiB |
| 测试进程峰值 RSS | 531.69 MiB | 774.47 MiB |

加载计时从读分词器开始，包含一个固定预热问题，不含 Flutter 编译和下载。未清空操作系统文件缓存。每轮统计 96 次检索，含问题编码和内存 SQLite 中的 [PassageStore.semantic](../lib/service/book_index/passage_store.dart) 查询。P50 和 P95 取排序后向上取整的对应分位。峰值由 Dart 的 `ProcessInfo.maxRss` 读取，包含 Flutter 测试运行时、分词器、ONNX 会话和数据库。应用按操作创建或关闭编码器所在的 Dart isolate，实际交互时间还会受到加载频率、磁盘和后台任务影响。

| 按当前云端格式计算 | E5-small | E5-base |
|---|---:|---:|
| 向量维度 | 384 | 768 |
| 32 段打包实测 | 50,240 字节 | 99,392 字节 |
| 10,000 段单书归档 | 15,680,064 字节 | 31,040,064 字节 |
| 64 MiB 单文件上限可容纳段数 | 42,798 | 21,620 |

模型权重量化后，归档仍按 Float32 存储。每个文件有 64 字节校验信息，每段有 32 字节定位摘要和一条向量。[VectorArchive.size](../lib/service/book_index/vector_archive.dart) 的公式为 `64 + 段数 × (32 + 4 × 维度)`。实验用真实向量调用 `packVectors` 并核对长度，万段体积和上限按公式推算。未上传文件，不含 WebDAV 服务器的版本历史、备份和文件系统开销。

## 复现

使用已完成项目依赖安装的 Linux x86-64 环境，需要 Bash、curl、sha256sum、Python 3 和 Flutter。首次显式下载约 411 MiB 的公开模型与分词器。文件保存在项目外的缓存目录，可用 `E5_CACHE` 指定位置。

```bash
test/fixtures/embedding_bench/run.sh --fetch
test/fixtures/embedding_bench/run.sh
```

[运行脚本](../test/fixtures/embedding_bench/run.sh)固定了 [Small](https://huggingface.co/Xenova/multilingual-e5-small/tree/761b726dd34fb83930e26aab4e9ac3899aa1fa78) 和 [Base](https://huggingface.co/Xenova/multilingual-e5-base/tree/1ec9243030a27d1a115d5c340572074c125b58b2) 的版本与四个文件的 SHA-256。第二条命令只读本地模型，使用 `flutter test --no-pub -j1`。输出目录包含六次独立结果和汇总 JSON。

[测试代码](../test/fixtures/embedding_bench/compare.dart)复用应用的 [LocalTokenizer](../lib/service/book_index/local_tokenizer.dart)、段落库和归档逻辑。应用的 [LocalEncoder](../lib/service/book_index/local_encoder.dart) 将 E5 维度固定为 384，因此基准中独立实现可指定维度的同一套平均池化与归一化计算。每段均在单个输入窗口内。使用内存数据库，每批写入四段。脚本没有读取用户书籍、服务设置或账户数据。

[本次结果](../test/fixtures/embedding_bench/results.json)包含每轮时间、内存和未排在首位的样例编号。`misses_at_1` 中 2 和 3 表示正确段落的名次，0 表示未进入前三。
