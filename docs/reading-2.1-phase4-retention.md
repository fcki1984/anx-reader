# 云库空间回收和恢复核对（E1）

最近删除沿用原有 30 天恢复期。到期关闭普通恢复入口，原件继续保留到管理员离线确认回收为止。没有定时清理。回收后仍保留书号、删除标记和版本、阅读进度、笔记及同步记录，旧设备回传过期书目不能让该书重新上架。明确重新导入原件仍可恢复阅读。

## 执行前的安全清单

1. 正常停止服务，暂停上传、导入、备份、同步和其他直接访问此目录的进程，直到核对完成。确认系统时间、数据目录和库标识。命令要求显式提供 `--data-dir`。不要手动删除 SQLite 的 WAL、SHM 或日志文件来绕过检查。
2. 盘点保留的 SQLite 热备。网页备份和未指定 `--to` 的命令行备份只包含数据库。保留在数据目录 `backups/` 中的所有文件都会按热备校验，包括子目录和改过名的文件。每份移到别处、仍依赖此库文件的热备，都要在预览和执行时分别传入一次 `--keep-backup`。**工具无法自动发现未申报的外置热备。** 无法确认时先保留文件。
3. 在独立的新目录制作整库备份，再还原到另一个从未使用的路径验证。整库备份自带其登记的文件和必要配置，妥善保护认证材料和密钥。不要把它放入热备目录。未登记的孤立文件不在整库备份里，仍需查明用途或单独留存。用不同目录完成灾备核对，勿覆盖原库。

下例中变量代表管理员核实的绝对路径。`CLOUD` 指向服务端命令，`LIBRARY` 是已停服的数据目录，`COLD` 和 `CHECK` 是尚不存在的两个新目录。

```sh
"$CLOUD" --data-dir "$LIBRARY" backup --to "$COLD"
"$CLOUD" --data-dir "$CHECK" restore --from "$COLD"
"$CLOUD" --data-dir "$LIBRARY" gc --keep-backup "$EXTERNAL_SNAPSHOT"
```

## 读懂预览并确认

没有外置热备时，省略示例中的 `--keep-backup "$EXTERNAL_SNAPSHOT"`。只有最后一步明确传入预览给出的 `fingerprint` 才会删除。预览和确认都会遍历文件并核对 SHA-256，需给大型书库留足停服时间。

- 对照 `libraryId`、`generation`、`latestSeq` 和 `retainedBackups` 核实书库和每份热备。即使热备中某文件只在文件登记表里，仍会保留。热备甚至可能保护所有候选文件。工具不会淘汰备份。
- `expiredBooks` 统计明确删除且有可信删除时间、已满 30 天的记录，包括此前已回收的书。未到期、缺时间、时间异常或未明确删除的书均受保护。在架书、待绑定的匹配原件、共享封面、登记在用的资源和 TXT 源件也会参与引用核对。
- `candidates` 逐一列出相对 `blobs/` 的文件名、字节数和原因。`expired` 表示只剩到期书目的引用，`unreferenced` 包括没有引用的旧资源和中断后留下的标准内容文件。遇到未知命名保留并计入 `ignoredUnknownFiles`。`candidateBytes` 为逻辑文件大小之和，硬链接、文件系统快照等会影响磁盘实际释放量。
- 核对无误后，将本次指纹填入 `REVIEWED_FINGERPRINT`，使用相同目录和全部相同热备参数执行。再做一次预览，查看剩余候选。建议将清理后的新整库备份也恢复到全新路径验证。

```sh
"$CLOUD" --data-dir "$LIBRARY" gc --keep-backup "$EXTERNAL_SNAPSHOT" --confirm "$REVIEWED_FINGERPRINT"
"$CLOUD" --data-dir "$LIBRARY" gc --keep-backup "$EXTERNAL_SNAPSHOT"
```

发现目录链接、活动日志、跨库或损坏的热备、缺登记或缺文件、内容校验错误、预览指纹失效时停止。先排查并重新预览。确认后先在事务中解除待回收文件的绑定和登记，再移除文件。若后一步被打断，剩余文件可在下次预览中重新识别为无主文件。保持停服并重新核对，勿直接沿用旧指纹。回收不处理聊天、索引、临时目录或数据库压缩，也不承诺从历史备份中擦除数据。

## 离线复核

在 `server/` 下使用合成临时书库运行 `dart test test/library_gc_test.dart test/library_backup_test.dart`。最近删除接口可用 `dart test test/server_test.dart --plain-name 'trash has one 30-day clock'` 单独核对。专项覆盖 29 天和满 30 天、缺删除时间、共享封面、未完成上传、热备独有文件、热备移出目录、错库和内容损坏、旧设备回传，以及 TXT 原件和转换文件清理前后分别恢复到空机目录。
