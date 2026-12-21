import 'dart:io';
import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/save_file_to_download.dart';
import 'package:anx_reader/utils/get_path/log_file.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  List<String> logs = [];

  @override
  void initState() {
    initData();
    super.initState();
  }

  Future<void> initData() async {
    // 日志文件可能被另一个实例独占/不可读，读取失败不应把异常抛给全局错误处理
    List<String> loaded = [];
    try {
      final File logFile = await getLogFile();
      loaded =
          (await logFile.readAsLines()).reversed.map(AnxLog.redact).toList();
    } catch (e) {
      AnxLog.info('LogPage: failed to read log file: $e');
    }
    if (!mounted) return;
    setState(() {
      logs = loaded;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).settingsAdvancedLog),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () {
              initData();
            },
          ),
          IconButton(
              onPressed: () => showMoreAction(context),
              icon: const Icon(Icons.more_vert)),
        ],
      ),
      body: ListView.builder(
        itemCount: logs.length,
        itemBuilder: (context, index) => logItem(logs[index], context),
      ),
    );
  }

  void showMoreAction(BuildContext context) {
    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
        MediaQuery.of(context).size.width,
        MediaQuery.of(context).padding.top + kToolbarHeight,
        0.0,
        0.0,
      ),
      items: [
        PopupMenuItem(
          child: ListTile(
            leading: const Icon(Icons.delete),
            title: Text(L10n.of(context).settingsAdvancedLogClearLog),
            onTap: () => clearLog(),
          ),
        ),
        PopupMenuItem(
            child: ListTile(
          leading: const Icon(Icons.file_upload_outlined),
          title: Text(L10n.of(context).settingsAdvancedLogExportLog),
          onTap: () => exportLog(),
        ))
      ],
    );
  }

  Future<void> clearLog() async {
    Navigator.pop(context);
    AnxLog.clear();
    initData();
  }

  Future<void> exportLog() async {
    Navigator.pop(context);
    final l = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.settingsAdvancedLogExportLog),
        scrollable: true,
        content: Text(l.logExportHint),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.settingsAdvancedLogExportLog),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      final logFile = await getLogFile();
      final filePath = await saveFileToDownload(
          bytes: await logExportBytes(logFile),
          fileName:
              'AnxReader-Log-${DateTime.now().millisecondsSinceEpoch}.txt',
          mimeType: 'text/plain');
      if (mounted && filePath != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${l.commonSaved} · $filePath')),
        );
      }
    } catch (e) {
      AnxLog.info('LogPage: export failed (${e.runtimeType})');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l.logExportFailed)),
        );
      }
    }
  }
}

/// Older installations may still contain entries predating redaction.
Future<Uint8List> logExportBytes(File file) async =>
    utf8.encode(AnxLog.redact(await file.readAsString()));

Widget logItem(String logStr, BuildContext context) {
  final log = AnxLog.parse(logStr);
  return SelectionArea(
      child: Container(
    padding: const EdgeInsets.all(20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(8, 1, 8, 1),
          decoration: BoxDecoration(
            color: log.color,
            borderRadius: BorderRadius.circular(100),
          ),
          child: Text(log.level.name,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.bold)),
        ),
        Text(log.time.toString()),
        const SizedBox(height: 5),
        Text(log.message),
        Row(
          children: [
            const Spacer(),
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: logStr));
              },
              child: Text(L10n.of(context).commonCopy),
            ),
          ],
        ),
        const Divider(),
      ],
    ),
  ));
}
