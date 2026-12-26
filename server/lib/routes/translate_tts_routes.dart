import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../services/cloud_services_config.dart';
import 'api_helpers.dart';

/// Server-side Translation proxy (with persistent SQLite cache + per-book
/// glossary support) and Online TTS audio synthesis proxy.
class TranslateAndTtsRoutes {
  TranslateAndTtsRoutes({
    required this.db,
    required this.configStore,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final CloudDatabase db;
  final CloudServicesConfigStore configStore;
  final http.Client _http;

  Router get router {
    final r = Router();
    r.post('/api/translate', _translate);
    r.delete('/api/translate/cache', _clearCache);
    r.post('/api/tts/synthesize', _synthesizeTts);
    return r;
  }

  Future<Response> _translate(Request req) async {
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }

    final rawTexts = body['texts'] is List
        ? (body['texts'] as List).map((e) => e.toString()).toList()
        : (body['text'] != null ? [body['text'].toString()] : <String>[]);
    if (rawTexts.isEmpty) {
      return jsonError(400, 'empty_texts', 'Provide text or texts array.');
    }
    if (rawTexts.length > 32) {
      return jsonError(400, 'too_many_texts', 'Max 32 segments per request.');
    }

    final config = configStore.loadRawConfig();
    final trConf = (config['translate'] as Map).cast<String, dynamic>();
    final provider = (body['provider']?.toString().trim().isNotEmpty == true
            ? body['provider'].toString().trim()
            : (trConf['provider'] ?? 'ai').toString().trim())
        .toLowerCase();
    final sourceLang = (body['sourceLang']?.toString().trim().isNotEmpty == true
            ? body['sourceLang'].toString().trim()
            : (trConf['sourceLang'] ?? 'auto').toString().trim());
    final targetLang = (body['targetLang']?.toString().trim().isNotEmpty == true
            ? body['targetLang'].toString().trim()
            : (trConf['targetLang'] ?? 'zh-CN').toString().trim());
    final bookKey = body['bookKey']?.toString().trim() ?? '';

    // Merge stored per-book glossary + request glossary
    final glossary = <String, String>{};
    if (bookKey.isNotEmpty) {
      glossary.addAll(_loadBookGlossary(bookKey));
    }
    if (body['glossary'] is Map) {
      for (final e in (body['glossary'] as Map).entries) {
        final k = e.key.toString().trim();
        final v = e.value.toString().trim();
        if (k.isNotEmpty && v.isNotEmpty) glossary[k] = v;
      }
    }
    final glossarySig = glossary.isEmpty
        ? ''
        : sha256
            .convert(utf8.encode(
              (glossary.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
                  .map((e) => '${e.key}=${e.value}')
                  .join(';'),
            ))
            .toString()
            .substring(0, 12);

    final results = List<String?>.filled(rawTexts.length, null);
    final missIndices = <int>[];
    final missTexts = <String>[];
    var cachedCount = 0;

    for (var i = 0; i < rawTexts.length; i++) {
      final t = rawTexts[i].trim();
      if (t.isEmpty) {
        results[i] = '';
        continue;
      }
      final key = _cacheKey(provider, sourceLang, targetLang, glossarySig, t);
      final hit = db.db.select(
        'SELECT translated_text FROM translation_cache WHERE cache_key = ?',
        [key],
      );
      if (hit.isNotEmpty) {
        results[i] = hit.first['translated_text'] as String;
        cachedCount++;
      } else {
        missIndices.add(i);
        missTexts.add(t);
      }
    }

    if (missTexts.isNotEmpty) {
      final List<String> translated;
      try {
        translated = await _translateBatch(
          provider: provider,
          trConf: trConf,
          texts: missTexts,
          sourceLang: sourceLang,
          targetLang: targetLang,
          glossary: glossary,
        );
      } catch (e) {
        return jsonError(502, 'translate_upstream_error', e.toString());
      }

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await db.writeTxn(() {
        final stmt = db.db.prepare('''
          INSERT OR REPLACE INTO translation_cache
            (cache_key, provider, source_lang, target_lang, source_text, translated_text, created_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?)
        ''');
        try {
          for (var j = 0; j < missTexts.length; j++) {
            final idx = missIndices[j];
            final outText =
                j < translated.length ? translated[j] : missTexts[j];
            results[idx] = outText;
            final key = _cacheKey(
              provider,
              sourceLang,
              targetLang,
              glossarySig,
              missTexts[j],
            );
            stmt.execute([
              key,
              provider,
              sourceLang,
              targetLang,
              missTexts[j],
              outText,
              nowMs,
            ]);
          }
        } finally {
          stmt.dispose();
        }
      });
    }

    final finalList = results.map((e) => e ?? '').toList();
    return jsonOk({
      'provider': provider,
      'sourceLang': sourceLang,
      'targetLang': targetLang,
      'cachedCount': cachedCount,
      'translatedCount': missTexts.length,
      'translation': finalList.first,
      'translations': finalList,
    });
  }

  Future<Response> _clearCache(Request req) async {
    await db.writeTxn(() {
      db.db.execute('DELETE FROM translation_cache');
    });
    return jsonOk({'ok': true});
  }

  Future<Response> _synthesizeTts(Request req) async {
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final text = (body['text'] ?? '').toString().trim();
    if (text.isEmpty) {
      return jsonError(400, 'empty_text', 'text is required.');
    }

    final config = configStore.loadRawConfig();
    final tts = (config['tts'] as Map).cast<String, dynamic>();
    final engine = (tts['engine'] ?? 'browser').toString().toLowerCase().trim();
    final baseUrl = (tts['baseUrl'] ?? '').toString().trim().replaceAll(RegExp(r'/+$'), '');
    final apiKey = (tts['apiKey'] ?? '').toString().trim();
    final model = (tts['model'] ?? 'tts-1').toString().trim();
    final voice = (body['voice']?.toString().trim().isNotEmpty == true
            ? body['voice'].toString().trim()
            : (tts['voice'] ?? 'alloy').toString().trim());
    final speed =
        ((body['speed'] as num?)?.toDouble() ?? (tts['speed'] as num?)?.toDouble() ?? 1.0)
            .clamp(0.25, 4.0);
    final format = (body['format'] ?? 'mp3').toString().trim();

    if (engine == 'browser' || baseUrl.isEmpty) {
      return jsonError(
        501,
        'browser_tts_only',
        'Online TTS not enabled; use browser SpeechSynthesis.',
      );
    }

    try {
      final Uri uri;
      final Map<String, dynamic> payload;
      if (engine == 'custom') {
        uri = Uri.parse(baseUrl);
        payload = {
          'text': text,
          'voice': voice,
          'speed': speed,
          'format': format,
        };
      } else {
        uri = Uri.parse(
          baseUrl.endsWith('/audio/speech') ? baseUrl : '$baseUrl/audio/speech',
        );
        payload = {
          'model': model,
          'input': text,
          'voice': voice,
          'speed': speed,
          'response_format': format,
        };
      }

      final resp = await _http
          .post(
            uri,
            headers: {
              'content-type': 'application/json',
              if (apiKey.isNotEmpty) 'authorization': 'Bearer $apiKey',
            },
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 45));

      if (resp.statusCode >= 400) {
        return jsonError(
          502,
          'tts_upstream_error',
          'TTS HTTP ${resp.statusCode}: ${resp.body}',
        );
      }

      final contentType = resp.headers['content-type'] ??
          (format == 'wav' ? 'audio/wav' : 'audio/mpeg');
      return Response.ok(
        resp.bodyBytes,
        headers: {
          'content-type': contentType,
          'content-length': '${resp.bodyBytes.length}',
          'cache-control': 'private, max-age=3600',
        },
      );
    } catch (e) {
      return jsonError(502, 'tts_upstream_error', e.toString());
    }
  }

  Map<String, String> _loadBookGlossary(String bookKey) {
    final rows = db.db.select(
      "SELECT payload_json FROM reading_data_items WHERE kind = 'glossaries' AND item_key = ?",
      [bookKey],
    );
    if (rows.isEmpty) return const {};
    try {
      final tv = ThoughtVersions.fromJson(
        jsonDecode(rows.first['payload_json'] as String) as Map,
      );
      if (tv.deleted || tv.visible == null) return const {};
      final decoded = jsonDecode(tv.visible!);
      if (decoded is Map) {
        final rawTerms = decoded['terms'] is Map ? decoded['terms'] as Map : decoded;
        return {
          for (final e in rawTerms.entries)
            if (e.key.toString().trim().isNotEmpty &&
                e.value.toString().trim().isNotEmpty)
              e.key.toString().trim(): e.value.toString().trim(),
        };
      }
    } catch (_) {}
    return const {};
  }

  static String _cacheKey(
    String provider,
    String sourceLang,
    String targetLang,
    String glossarySig,
    String text,
  ) {
    return sha256
        .convert(utf8.encode('$provider|$sourceLang|$targetLang|$glossarySig|$text'))
        .toString();
  }

  Future<List<String>> _translateBatch({
    required String provider,
    required Map<String, dynamic> trConf,
    required List<String> texts,
    required String sourceLang,
    required String targetLang,
    required Map<String, String> glossary,
  }) async {
    final baseUrl =
        (trConf['baseUrl'] ?? '').toString().trim().replaceAll(RegExp(r'/+$'), '');
    final apiKey = (trConf['apiKey'] ?? '').toString().trim();

    if (provider == 'custom') {
      if (baseUrl.isEmpty) {
        throw Exception('Custom translate baseUrl is not configured.');
      }
      final resp = await _http
          .post(
            Uri.parse(baseUrl),
            headers: {
              'content-type': 'application/json',
              if (apiKey.isNotEmpty) 'authorization': 'Bearer $apiKey',
            },
            body: jsonEncode({
              'texts': texts,
              'sourceLang': sourceLang,
              'targetLang': targetLang,
              if (glossary.isNotEmpty) 'glossary': glossary,
            }),
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode >= 400) {
        throw Exception('Custom translate HTTP ${resp.statusCode}: ${resp.body}');
      }
      final obj = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = obj['translations'] as List?;
      if (list == null) {
        throw Exception('Custom translate response missing translations array.');
      }
      return list.map((e) => e.toString()).toList();
    }

    if (provider == 'deepl') {
      final url = baseUrl.isNotEmpty
          ? baseUrl
          : (apiKey.endsWith(':fx')
              ? 'https://api-free.deepl.com/v2/translate'
              : 'https://api.deepl.com/v2/translate');
      final resp = await _http
          .post(
            Uri.parse(url),
            headers: {
              'content-type': 'application/json',
              if (apiKey.isNotEmpty) 'authorization': 'DeepL-Auth-Key $apiKey',
            },
            body: jsonEncode({
              'text': texts,
              'target_lang': targetLang.toUpperCase().replaceAll('ZH-CN', 'ZH-HANS'),
              if (sourceLang != 'auto') 'source_lang': sourceLang.toUpperCase(),
            }),
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode >= 400) {
        throw Exception('DeepL HTTP ${resp.statusCode}: ${resp.body}');
      }
      final obj = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = obj['translations'] as List? ?? const [];
      return list.map((e) => ((e as Map)['text'] ?? '').toString()).toList();
    }

    if (provider == 'microsoft') {
      final region = (trConf['region'] ?? '').toString().trim();
      final endpoint = baseUrl.isNotEmpty
          ? baseUrl
          : 'https://api.cognitive.microsofttranslator.com/translate?api-version=3.0&to=${Uri.encodeQueryComponent(targetLang)}';
      final resp = await _http
          .post(
            Uri.parse(endpoint),
            headers: {
              'content-type': 'application/json',
              if (apiKey.isNotEmpty) 'Ocp-Apim-Subscription-Key': apiKey,
              if (region.isNotEmpty) 'Ocp-Apim-Subscription-Region': region,
            },
            body: jsonEncode(texts.map((t) => {'Text': t}).toList()),
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode >= 400) {
        throw Exception('Microsoft HTTP ${resp.statusCode}: ${resp.body}');
      }
      final list = jsonDecode(resp.body) as List;
      return list
          .map((item) =>
              (((item as Map)['translations'] as List?)?.firstOrNull as Map?)?['text']
                  ?.toString() ??
              '')
          .toList();
    }

    if (provider == 'google') {
      final endpoint = baseUrl.isNotEmpty
          ? baseUrl
          : 'https://translation.googleapis.com/language/translate/v2?key=${Uri.encodeQueryComponent(apiKey)}';
      final resp = await _http
          .post(
            Uri.parse(endpoint),
            headers: {'content-type': 'application/json'},
            body: jsonEncode({
              'q': texts,
              'target': targetLang,
              if (sourceLang != 'auto') 'source': sourceLang,
              'format': 'text',
            }),
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode >= 400) {
        throw Exception('Google Translate HTTP ${resp.statusCode}: ${resp.body}');
      }
      final obj = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = ((obj['data'] as Map?)?['translations'] as List?) ?? const [];
      return list
          .map((e) => ((e as Map)['translatedText'] ?? '').toString())
          .toList();
    }

    // Default: AI-powered translation via active AI provider (supports glossary!)
    final aiProvider = configStore.resolveAiProvider();
    if (aiProvider == null ||
        (aiProvider['baseUrl'] ?? '').toString().trim().isEmpty) {
      throw Exception('请先在设置中配置翻译服务或 AI 模型接口。');
    }
    final aiBase = (aiProvider['baseUrl'] ?? '')
        .toString()
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final aiKey = (aiProvider['apiKey'] ?? '').toString().trim();
    final aiModel = (aiProvider['model'] ?? 'gpt-4o-mini').toString().trim();
    final glossaryHint = glossary.isEmpty
        ? ''
        : '\n请严格遵守以下译名表：\n${glossary.entries.map((e) => '- ${e.key} => ${e.value}').join('\n')}';

    final prompt = '将以下 JSON 数组中的每一项准确翻译为 $targetLang，'
        '保持相同长度并仅输出一个 JSON 字符串数组（不要输出 Markdown 代码块或任何解释）。$glossaryHint\n\n'
        '${jsonEncode(texts)}';

    final url = aiBase.endsWith('/chat/completions')
        ? aiBase
        : '$aiBase/chat/completions';
    final resp = await _http
        .post(
          Uri.parse(url),
          headers: {
            'content-type': 'application/json',
            if (aiKey.isNotEmpty) 'authorization': 'Bearer $aiKey',
          },
          body: jsonEncode({
            'model': aiModel,
            'stream': false,
            'temperature': 0.1,
            'messages': [
              {
                'role': 'system',
                'content':
                    'You are a literary translator. Output ONLY a valid JSON array of translated strings matching the input array length.',
              },
              {'role': 'user', 'content': prompt},
            ],
          }),
        )
        .timeout(const Duration(seconds: 45));
    if (resp.statusCode >= 400) {
      throw Exception('AI Translate HTTP ${resp.statusCode}: ${resp.body}');
    }
    final obj = jsonDecode(resp.body) as Map<String, dynamic>;
    var content = (((obj['choices'] as List?)?.firstOrNull as Map?)?['message']
            as Map?)?['content']
        ?.toString()
        .trim() ??
        '';
    // Strip optional ```json ... ``` fences
    content = content
        .replaceFirst(RegExp(r'^```(?:json)?\s*'), '')
        .replaceFirst(RegExp(r'\s*```$'), '')
        .trim();
    try {
      final parsed = jsonDecode(content);
      if (parsed is List && parsed.length == texts.length) {
        return parsed.map((e) => e.toString()).toList();
      }
    } catch (_) {}
    if (texts.length == 1 && content.isNotEmpty) {
      return [content];
    }
    final lines = content
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    return List.generate(
      texts.length,
      (i) => i < lines.length ? lines[i] : texts[i],
    );
  }
}
