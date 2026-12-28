import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_sync_core/pdf_mineru.dart' as shared;
import 'package:dio/dio.dart' show CancelToken;
import 'package:http/http.dart' as http;

import 'line_geometry.dart';
import 'ocr_types.dart';

class MineruOcr {
  MineruOcr({
    String url = 'https://mineru.net',
    required String token,
    Duration pollInterval = const Duration(seconds: 2),
    http.Client Function() clientFactory = http.Client.new,
  })  : _url = url,
        _cloud = null,
        _client = shared.MineruClient(
            url: url,
            token: token,
            pollInterval: pollInterval,
            clientFactory: clientFactory);

  /// Captured before displaying the confirmation, never re-selected during a
  /// batch. The caller does not read or forward local credentials here.
  MineruOcr.cloud(CloudServiceClient client, String url)
      : _cloud = client,
        _url = url,
        _client = null {
    if (client.scope != CloudServiceProfile.scope('mineru') ||
        url != cloudUrl) {
      throw const CloudServiceException('services_changed');
    }
  }

  final String _url;
  final shared.MineruClient? _client;
  final CloudServiceClient? _cloud;
  final _cancel = CancelToken();

  // An unavailable or damaged selection must not activate local credentials.
  static String? get cloudUrl {
    try {
      final config = CloudServiceProfile.selected('mineru');
      return config == null ? null : config['baseUrl'] as String? ?? '';
    } catch (_) {
      return '';
    }
  }

  static bool get cloudReady {
    try {
      final url = cloudUrl;
      return url != null &&
          validConfig(url: url, token: '', requireToken: false) &&
          CloudServiceProfile.available('mineru');
    } catch (_) {
      return false;
    }
  }

  static bool get cloudChanged {
    try {
      return CloudServiceProfile.changed('mineru');
    } catch (_) {
      return true;
    }
  }

  void checkDestination() {
    final cloud = _cloud;
    if (cloud == null
        ? cloudUrl != null
        : !cloudReady ||
            cloud.scope != CloudServiceProfile.scope('mineru') ||
            cloudUrl != _url) {
      throw const CloudServiceException('services_changed');
    }
  }

  static bool validConfig(
          {required String url,
          required String token,
          bool requireToken = true}) =>
      shared.MineruClient.validConfig(
          url: url, token: token, requireToken: requireToken);

  Future<bool> testConnection() async {
    checkDestination();
    if (_cloud case final cloud?) {
      final result = await cloud.post('/api/pdf/mineru/test', {'baseUrl': _url},
          cancelToken: _cancel);
      return result['ok'] == true;
    }
    return _client!.testConnection();
  }

  Future<List<OcrLine>> recognize(Uint8List png) async {
    checkDestination();
    if (_cloud case final cloud?) {
      final result = await cloud.post(
          '/api/services/mineru/recognize', {'png': base64Encode(png)},
          cancelToken: _cancel);
      final lines = result['lines'];
      if (lines is! List || lines.length > 10000) throw const FormatException();
      return lines.map((row) {
        if (row
            case {'text': String text, 'box': [num l, num t, num r, num b]}) {
          final box = Rect.fromLTRB(
              l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble());
          if (text.trim().isNotEmpty &&
              box.isFinite &&
              (box == Rect.zero ||
                  (!box.isEmpty && l >= 0 && t >= 0 && r <= 1 && b <= 1))) {
            return OcrLine(text: text, box: box);
          }
        }
        throw const FormatException();
      }).toList();
    }
    return fromSharedLines(await _client!.recognize(png));
  }

  void dispose() {
    _cancel.cancel();
    _client?.dispose();
  }
}
