import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// A certificate observed during a TLS handshake. Creating a preview sends no
/// HTTP request and therefore cannot send application credentials.
class CertificatePreview {
  const CertificatePreview({
    required this.url,
    required this.host,
    required this.port,
    required this.sha256,
  });

  final String url;
  final String host;
  final int port;
  final String sha256;
}

/// Local, service-scoped exceptions for explicitly confirmed HTTPS
/// certificates. Entries are stored in a preference excluded from backup.
class CertificateTrustService {
  static const preferenceKey = 'localTrustedCertificate.v1';
  static final Map<String, Set<WeakReference<HttpClient>>> _serviceClients = {};

  /// Creates an isolated client and retains it so a revocation can close any
  /// keep-alive connection that was authenticated before the change.
  static HttpClient createClient(String serviceId) {
    _validateServiceId(serviceId);
    final client = HttpClient()..badCertificateCallback = callback(serviceId);
    final clients =
        _serviceClients[serviceId] ??= <WeakReference<HttpClient>>{};
    clients.removeWhere((reference) => reference.target == null);
    clients.add(WeakReference(client));
    return client;
  }

  /// Uses an injected package:http client when present. Its regular IOClient
  /// default is replaced with a service-scoped TLS client.
  static http.Client client(String serviceId) {
    _validateServiceId(serviceId);
    final injected = http.Client();
    if (injected is! IOClient) return injected;
    injected.close();
    return IOClient(createClient(serviceId));
  }

  static void closeClients(String serviceId) {
    for (final reference in _serviceClients.remove(serviceId) ?? const {}) {
      reference.target?.close(force: true);
    }
  }

  static Uri _httpsUri(String url) {
    final uri = Uri.parse(url.trim());
    if (uri.scheme.toLowerCase() != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const FormatException('A valid HTTPS URL is required');
    }
    return uri;
  }

  static String _hostKey(String host, int port) =>
      '${host.toLowerCase()}:$port';

  /// Performs a TLS handshake only. No HTTP method, headers, or body are sent.
  static Future<CertificatePreview> preview(String httpsUrl) async {
    final uri = _httpsUri(httpsUrl);
    final port = uri.port;
    final socket = await SecureSocket.connect(
      uri.host,
      port,
      onBadCertificate: (_) => true,
      timeout: const Duration(seconds: 10),
    );
    try {
      final certificate = socket.peerCertificate;
      if (certificate == null) {
        throw const HandshakeException('Server did not provide a certificate');
      }
      return CertificatePreview(
        url: uri.toString(),
        host: uri.host.toLowerCase(),
        port: port,
        sha256: sha256.convert(certificate.der).toString(),
      );
    } finally {
      await socket.close();
    }
  }

  /// Stores the exact preview for one named service after the user confirms it.
  static Future<void> confirm({
    required String serviceId,
    required CertificatePreview preview,
  }) async {
    _validateServiceId(serviceId);
    final uri = _httpsUri(preview.url);
    if (uri.host.toLowerCase() != preview.host.toLowerCase() ||
        uri.port != preview.port ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(preview.sha256)) {
      throw const FormatException('Certificate preview is invalid');
    }
    final all = _read();
    final services = (all[serviceId] as Map?)?.cast<String, dynamic>() ?? {};
    services[_hostKey(preview.host, preview.port)] = preview.sha256;
    all[serviceId] = services;
    if (!await Prefs().prefs.setString(preferenceKey, jsonEncode(all))) {
      throw StateError('Could not save local certificate trust');
    }
  }

  /// Revokes the exception for a service and HTTPS host/port.
  static Future<void> revoke({
    required String serviceId,
    required String httpsUrl,
  }) async {
    _validateServiceId(serviceId);
    final uri = _httpsUri(httpsUrl);
    final all = _read();
    final services = (all[serviceId] as Map?)?.cast<String, dynamic>();
    services?.remove(_hostKey(uri.host, uri.port));
    if (services != null && services.isEmpty) all.remove(serviceId);
    if (!await Prefs().prefs.setString(preferenceKey, jsonEncode(all))) {
      throw StateError('Could not revoke local certificate trust');
    }
    closeClients(serviceId);
  }

  /// Current local exceptions, suitable for a settings screen to display and
  /// revoke. The stored entries contain no credentials.
  static List<({String serviceId, String httpsUrl, String sha256})>
      get entries {
    final result = <({String serviceId, String httpsUrl, String sha256})>[];
    for (final service in _read().entries) {
      if (service.value is! Map) continue;
      for (final entry in (service.value as Map).entries) {
        final key = entry.key.toString();
        final split = key.lastIndexOf(':');
        if (split <= 0 || entry.value is! String) continue;
        final host = key.substring(0, split);
        final port = int.tryParse(key.substring(split + 1));
        final fingerprint = entry.value as String;
        if (port == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(fingerprint)) {
          continue;
        }
        result.add((
          serviceId: service.key,
          httpsUrl: Uri(scheme: 'https', host: host, port: port).toString(),
          sha256: fingerprint,
        ));
      }
    }
    return List.unmodifiable(result);
  }

  /// Callback for a dedicated client. The service ID must be unique to the
  /// application service, so an exception cannot authorize another client.
  static bool allows(
    String serviceId,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    final services = (_read()[serviceId] as Map?)?.cast<String, dynamic>();
    return services?[_hostKey(host, port)] ==
        sha256.convert(certificate.der).toString();
  }

  static bool Function(X509Certificate, String, int) callback(
      String serviceId) {
    _validateServiceId(serviceId);
    return (certificate, host, port) =>
        allows(serviceId, certificate, host, port);
  }

  static Map<String, dynamic> _read() {
    try {
      final raw = Prefs().prefs.getString(preferenceKey);
      if (raw == null) return <String, dynamic>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, dynamic>{};
      final clean = <String, dynamic>{};
      for (final service in decoded.entries) {
        if (service.key is! String || service.value is! Map) continue;
        final endpoints = <String, String>{};
        for (final endpoint in (service.value as Map).entries) {
          final key = endpoint.key;
          final fingerprint = endpoint.value;
          if (key is String &&
              RegExp(r'^.+:\d+$').hasMatch(key) &&
              fingerprint is String &&
              RegExp(r'^[a-f0-9]{64}$').hasMatch(fingerprint)) {
            endpoints[key] = fingerprint;
          }
        }
        if (endpoints.isNotEmpty) clean[service.key as String] = endpoints;
      }
      return clean;
    } on FormatException {
      // Discard malformed local state; never broaden trust on parse failure.
    } on TypeError {
      // Bad local types likewise never broaden trust.
    }
    return <String, dynamic>{};
  }

  static void _validateServiceId(String serviceId) {
    if (serviceId.trim().isEmpty) {
      throw ArgumentError.value(serviceId, 'serviceId', 'Must not be empty');
    }
  }
}
