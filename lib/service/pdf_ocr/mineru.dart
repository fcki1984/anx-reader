import 'dart:typed_data';

import 'package:anx_sync_core/pdf_mineru.dart' as shared;
import 'package:http/http.dart' as http;

import 'line_geometry.dart';
import 'ocr_types.dart';

class MineruOcr {
  MineruOcr({
    String url = 'https://mineru.net',
    required String token,
    Duration pollInterval = const Duration(seconds: 2),
    http.Client Function() clientFactory = http.Client.new,
  }) : _client = shared.MineruClient(
            url: url,
            token: token,
            pollInterval: pollInterval,
            clientFactory: clientFactory);
  final shared.MineruClient _client;
  static bool validConfig(
          {required String url,
          required String token,
          bool requireToken = true}) =>
      shared.MineruClient.validConfig(
          url: url, token: token, requireToken: requireToken);
  Future<bool> testConnection() => _client.testConnection();
  Future<List<OcrLine>> recognize(Uint8List png) async =>
      fromSharedLines(await _client.recognize(png));
  void dispose() => _client.dispose();
}
