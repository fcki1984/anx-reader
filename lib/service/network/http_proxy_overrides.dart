import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';

class AnxHttpProxyOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = proxyFor;
    return client;
  }

  static String? normalizedHost(String input) {
    final value = input
        .trim()
        .replaceFirst(RegExp(r'^http://', caseSensitive: false), '');
    if (RegExp(r'[;\s]').hasMatch(value)) return null;
    final at = value.lastIndexOf('@');
    final auth = value.substring(0, at + 1);
    // Keep authenticated Dart proxies usable without exposing the password
    // in the settings summary. The port is always entered separately.
    if (auth.isNotEmpty && !RegExp(r'^[^:/]+:.+@$').hasMatch(auth)) return null;
    final host = value.substring(at + 1);
    if (host.startsWith('[') && host.endsWith(']')) {
      return InternetAddress.tryParse(host.substring(1, host.length - 1))
                  ?.type ==
              InternetAddressType.IPv6
          ? value
          : null;
    }
    if (InternetAddress.tryParse(host)?.type == InternetAddressType.IPv6) {
      return '$auth[$host]';
    }
    return RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(host) ? value : null;
  }

  static String proxyFor(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        InternetAddress.tryParse(host)?.isLoopback == true) {
      return 'DIRECT';
    }

    if (!Prefs().httpProxyEnabled) {
      return 'DIRECT';
    }

    final proxyHost = normalizedHost(Prefs().httpProxyHost);
    final proxyPort = Prefs().httpProxyPort;
    if (proxyHost == null || proxyPort <= 0 || proxyPort > 65535) {
      return 'DIRECT';
    }

    return 'PROXY $proxyHost:$proxyPort; DIRECT';
  }

  static Future<bool> testProxy(String host, int port, String testUrl) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse(testUrl);
      client.findProxy = (_) => 'PROXY $host:$port';
      client.connectionTimeout = const Duration(seconds: 8);

      final request = await client.getUrl(uri).timeout(
            const Duration(seconds: 8),
          );
      final response = await request.close().timeout(
            const Duration(seconds: 8),
          );
      await response.drain<void>().timeout(const Duration(seconds: 8));
      return response.statusCode >= 200 && response.statusCode < 400;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}
