import 'dart:convert';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

/// Explicitly selected by the reader. Chat model names are not embedding models.
class EmbeddingClient {
  EmbeddingClient(this.provider, this.model, {Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
                connectTimeout: const Duration(seconds: 15),
                receiveTimeout: const Duration(seconds: 60)));

  final AiProvider provider;
  final String model;
  final Dio _dio;
  final _cancel = CancelToken();

  Uri get endpoint {
    final url = Uri.parse(provider.url.trim());
    if (!['http', 'https'].contains(url.scheme) ||
        url.host.isEmpty ||
        !{AiProtocol.openai, AiProtocol.responses}.contains(provider.protocol)) {
      throw const FormatException('OpenAI endpoint required');
    }
    final base = url.path
        .replaceFirst(
            RegExp(r'/(chat/completions|responses|embeddings)/?$'), '')
        .replaceFirst(RegExp(r'/$'), '');
    return url.replace(path: '$base/embeddings');
  }

  String get key => sha256
      .convert(utf8.encode(jsonEncode([endpoint.toString(), model])))
      .toString();

  void cancel() {
    _cancel.cancel();
    _dio.close(force: true);
  }

  Future<List<List<double>>> embed(List<String> texts) async {
    final response = await _dio.postUri<Map<String, dynamic>>(
      endpoint,
      data: {'model': model, 'input': texts, 'encoding_format': 'float'},
      options: Options(followRedirects: false, headers: {
        if (provider.hasValidKey)
          'Authorization': 'Bearer ${provider.currentApiKey}',
      }),
      cancelToken: _cancel,
    );
    final rows = (response.data?['data'] as List)
        .cast<Map<String, dynamic>>()
        .toList()
      ..sort((a, b) => (a['index'] as int).compareTo(b['index'] as int));
    if (rows.length != texts.length)
      throw const FormatException('Missing embeddings');
    final vectors = <List<double>>[];
    for (final (i, row) in rows.indexed) {
      final vector = (row['embedding'] as List)
          .cast<num>()
          .map((v) => v.toDouble())
          .toList();
      if (row['index'] != i ||
          vector.isEmpty ||
          vector.any((n) => !n.isFinite) ||
          (i > 0 && vector.length != vectors.first.length)) {
        throw const FormatException('Invalid embedding');
      }
      vectors.add(vector);
    }
    return vectors;
  }
}
