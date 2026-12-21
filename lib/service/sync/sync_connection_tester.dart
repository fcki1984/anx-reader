import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:dio/dio.dart';

/// Utility class for testing sync connections
class SyncConnectionTester {
  static Future<SyncTestResult> testConnection({
    required SyncProtocol protocol,
    required Map<String, dynamic> config,
  }) =>
      _test(protocol, config, full: false);

  static Future<SyncTestResult> testFullConnection({
    required SyncProtocol protocol,
    required Map<String, dynamic> config,
  }) =>
      _test(protocol, config, full: true);

  static Future<SyncTestResult> _test(
    SyncProtocol protocol,
    Map<String, dynamic> config, {
    required bool full,
  }) async {
    final t = L10n.of(navigatorKey.currentContext!);
    SyncClientBase? client;
    try {
      // The form may point at a different server than the active library.
      client = SyncClientFactory.createClient(protocol, config);
      if (!client.isConfigured) {
        return SyncTestResult.failure(t.configurationInformationIsIncomplete);
      }
      if (full) {
        await client.testFullCapabilities();
      } else {
        await client.ping();
      }
      AnxLog.info('${protocol.displayName} connection test successful');
      return SyncTestResult.success(t.connectionSuccessful);
    } catch (e) {
      final message = getErrorMessage(e);
      AnxLog.severe('${protocol.displayName} connection test failed: $message');
      return SyncTestResult.failure(message);
    } finally {
      if (client is WebdavClient) client.close();
    }
  }

  /// Get user-friendly error message
  static String getErrorMessage(dynamic error) {
    final context = navigatorKey.currentContext!;
    if (error is DioException) {
      switch (error.response?.statusCode) {
        case 401:
          return L10n.of(context).testUnauthorized;
        case 403:
          return L10n.of(context).testForbidden;
        case 404:
          return L10n.of(context).testNotFound;
      }
    }

    final errorStr = error.toString().toLowerCase();

    if (errorStr.contains('timeout') ||
        errorStr.contains('connection timeout')) {
      return L10n.of(context).connectionTimeout;
    }

    if (errorStr.contains('unauthorized') || errorStr.contains('401')) {
      return L10n.of(context).testUnauthorized;
    }

    if (errorStr.contains('forbidden') || errorStr.contains('403')) {
      return L10n.of(context).testForbidden;
    }

    if (errorStr.contains('not found') || errorStr.contains('404')) {
      return L10n.of(context).testNotFound;
    }

    if (errorStr.contains('connection refused') ||
        errorStr.contains('connection failed')) {
      return L10n.of(context).testRefused;
    }

    if (errorStr.contains('certificate') ||
        errorStr.contains('ssl') ||
        errorStr.contains('tls')) {
      return L10n.of(context).testSsl;
    }

    if (errorStr.contains('dns') || errorStr.contains('resolve')) {
      return L10n.of(context).testDnd;
    }

    // Transport errors can include the server address and private response data.
    return L10n.of(context).testOther;
  }
}

/// Test result class
class SyncTestResult {
  final bool isSuccess;
  final String message;

  const SyncTestResult._({
    required this.isSuccess,
    required this.message,
  });

  /// Create success result
  factory SyncTestResult.success(String message) {
    return SyncTestResult._(isSuccess: true, message: message);
  }

  /// Create failure result
  factory SyncTestResult.failure(String message) {
    return SyncTestResult._(isSuccess: false, message: message);
  }
}
