import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/sync_connection_tester.dart';
import 'package:flutter/material.dart';

class SyncTestHelper {
  static Future<void> handleTestConnection(
    BuildContext context, {
    required SyncProtocol protocol,
    required Map<String, dynamic> config,
    VoidCallback? onTestStart,
    void Function(bool success, String message)? onTestComplete,
  }) =>
      _run(
        context,
        () => SyncConnectionTester.testConnection(
            protocol: protocol, config: config),
        onTestStart,
        onTestComplete,
      );

  static Future<void> handleFullTestConnection(
    BuildContext context, {
    required SyncProtocol protocol,
    required Map<String, dynamic> config,
    VoidCallback? onTestStart,
    void Function(bool success, String message)? onTestComplete,
  }) =>
      _run(
        context,
        () => SyncConnectionTester.testFullConnection(
            protocol: protocol, config: config),
        onTestStart,
        onTestComplete,
      );

  static Future<void> _run(
    BuildContext context,
    Future<SyncTestResult> Function() test,
    VoidCallback? onTestStart,
    void Function(bool success, String message)? onTestComplete,
  ) async {
    final t = L10n.of(context);
    final navigator = Navigator.of(context, rootNavigator: true);
    final progress = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 20),
            Expanded(child: Text(t.testingConnection)),
          ],
        ),
      ),
    );
    navigator.push(progress);
    SyncTestResult result;
    try {
      onTestStart?.call();
      result = await test();
    } catch (_) {
      result = SyncTestResult.failure(t.testOther);
    }

    // Back may already have dismissed our progress dialog. Never pop the
    // settings form or present a late result over another screen.
    if (!navigator.mounted || !progress.isActive) return;
    final visible = progress.isCurrent;
    navigator.removeRoute(progress);
    if (!visible || !context.mounted) return;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            result.isSuccess
                ? const Icon(Icons.check_circle, color: Colors.green)
                : const Icon(Icons.error, color: Colors.red),
            const SizedBox(width: 8),
            Expanded(
                child:
                    Text(result.isSuccess ? t.commonSuccess : t.commonFailed)),
          ],
        ),
        content: Text(result.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(t.commonOk),
          ),
        ],
      ),
    );
    onTestComplete?.call(result.isSuccess, result.message);
  }
}
