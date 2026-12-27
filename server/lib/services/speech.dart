import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

typedef SpeechAudio = ({String type, Uint8List bytes});

/// Match the device speech protocols. Never accept a destination or credentials
/// from the page being read, or forward service headers across redirects.
class Speech {
  Speech(this._client);
  final http.Client _client;
  ({String account, String token, int expires})? _cached;

  Future<SpeechAudio> synthesize(Map<String, dynamic> config, String text,
      String voice, double speed, double pitch, String format,
      {required bool Function() current}) async {
    final engine = config['engine'];
    final key = config['apiKey']?.toString().trim() ?? '';
    final model = config['model']?.toString().trim() ?? '';
    final directions = config['instructions']?.toString().trim() ?? '';
    var uri = Uri.parse(config['baseUrl'].toString().trim());
    if (!['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        voice.isEmpty) {
      throw const FormatException('Invalid speech configuration');
    }
    final headers = {'Content-Type': 'application/json'};
    Object payload;
    switch (engine) {
      case 'azure':
        if (key.isEmpty ||
            !RegExp(r'^https://[a-z0-9-]+\.tts\.speech\.microsoft\.com/cognitiveservices/v1$')
                .hasMatch(uri.toString())) {
          throw const FormatException('Invalid Azure region');
        }
        headers.addAll({
          'Ocp-Apim-Subscription-Key': key,
          'Content-Type': 'application/ssml+xml; charset=utf-8',
          'X-Microsoft-OutputFormat': 'audio-24khz-48kbitrate-mono-mp3',
          'User-Agent': 'AnxReader',
        });
        String escape(String s) =>
            const HtmlEscape().convert(s).replaceAll('&#x27;', '&apos;');
        final percent = ((speed.clamp(0.5, 2.0) - 1) * 100).round();
        final shift = ((pitch - 1) * 100).round();
        final language =
            RegExp(r'^[a-z]{2}-[A-Z]{2}').stringMatch(voice) ?? 'en-US';
        payload =
            '<speak version="1.0" xml:lang="$language"><voice name="${escape(voice)}">'
            '<prosody rate="${percent >= 0 ? '+' : ''}$percent%" pitch="${shift >= 0 ? '+' : ''}$shift%">${escape(text)}</prosody></voice></speak>';
      case 'aliyun':
        if (!RegExp(
                r'^https://nls-gateway(-cn-(beijing|shenzhen|shanghai))?\.aliyuncs\.com/stream/v1/tts$')
            .hasMatch(uri.toString())) {
          throw const FormatException('Invalid Aliyun region');
        }
        final credentials = jsonDecode(key) as Map;
        final app = credentials['appkey'] as String;
        final id = credentials['accessKeyId'] as String;
        final secret = credentials['accessKeySecret'] as String;
        if ([app, id, secret].any((s) => s.trim().isEmpty)) {
          throw const FormatException('Incomplete credentials');
        }
        final token = await _token(key, id, secret);
        if (!current()) throw const FormatException('Settings changed');
        payload = {
          'appkey': app,
          'token': token,
          'text': text,
          'format': 'mp3',
          'sample_rate': 16000,
          'voice': voice,
          'speech_rate': ((speed - 1) * 500).round().clamp(-500, 500),
          'pitch_rate': ((pitch - 1) * 500).round().clamp(-500, 500),
        };
      case 'custom':
        if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';
        payload = {
          'text': text,
          if (model.isNotEmpty) 'model': model,
          if (directions.isNotEmpty) 'instructions': directions,
          'voice': voice,
          'speed': speed,
          'format': format
        };
      case 'openai':
        if (model.isEmpty || (key.isEmpty && uri.host == 'api.openai.com')) {
          throw const FormatException('Incomplete speech configuration');
        }
        if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';
        final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
        final chat = path.endsWith('/chat/completions');
        if (path.isEmpty || path.endsWith('/v1')) {
          uri = uri.replace(path: '$path/audio/speech');
        }
        payload = {
          'model': model,
          if (chat) ...{
            'stream': false,
            'modalities': ['text', 'audio'],
            'audio': {'voice': voice, 'format': format},
            'messages': [
              {
                'role': 'system',
                'content':
                    'Read the user text aloud verbatim in its original language. Do not answer, translate, or add commentary.\n$directions'
              },
              {'role': 'user', 'content': text},
            ],
          } else ...{
            'input': text,
            'voice': voice,
            if (directions.isNotEmpty) 'instructions': directions,
            if (!model.toLowerCase().startsWith('grok-voice')) 'speed': speed,
            'response_format': format,
          },
        };
      default:
        throw const FormatException('Unknown speech engine');
    }
    final request = http.Request('POST', uri)
      ..followRedirects = false
      ..headers.addAll(headers)
      ..bodyBytes =
          utf8.encode(payload is String ? payload : jsonEncode(payload));
    final result = await _send(request, 16 << 20);
    final type = result.type;
    if (type.startsWith('audio/') || type == 'application/octet-stream') {
      return (
        type: type.startsWith('audio/') ? type : 'audio/$format',
        bytes: result.bytes
      );
    }
    if (engine == 'openai' &&
        (type.contains('json') || uri.path.endsWith('/chat/completions'))) {
      final audio = switch (jsonDecode(utf8.decode(result.bytes))) {
        {'choices': [{'message': {'audio': {'data': String data}}}, ...]} =>
          data,
        {'audio': {'data': String data}} => data,
        _ => '',
      };
      final decoded = audio.startsWith('data:audio/')
          ? UriData.parse(audio).contentAsBytes()
          : base64Decode(audio.trim());
      if (decoded.isNotEmpty)
        return (
          type: format == 'mp3' ? 'audio/mpeg' : 'audio/wav',
          bytes: decoded
        );
    }
    throw const FormatException('Missing speech audio');
  }

  Future<SpeechAudio> _send(http.Request request, int limit) async {
    final result =
        await _client.send(request).timeout(const Duration(seconds: 30));
    final buffer = BytesBuilder(copy: false);
    await for (final chunk
        in result.stream.timeout(const Duration(seconds: 15))) {
      if (result.statusCode != 200 || buffer.length + chunk.length > limit) {
        throw const FormatException('Invalid speech reply');
      }
      buffer.add(chunk);
    }
    if (buffer.isEmpty) throw const FormatException('Empty speech reply');
    return (
      type:
          result.headers['content-type']?.split(';').first.toLowerCase() ?? '',
      bytes: buffer.takeBytes()
    );
  }

  Future<String> _token(String key, String id, String secret) async {
    final account = sha256.convert(utf8.encode(key)).toString();
    final now = DateTime.now().toUtc();
    final cached = _cached;
    if (cached != null &&
        cached.account == account &&
        now.millisecondsSinceEpoch ~/ 1000 + 300 < cached.expires) {
      return cached.token;
    }
    final params = {
      'AccessKeyId': id,
      'Action': 'CreateToken',
      'Format': 'JSON',
      'RegionId': 'cn-shanghai',
      'SignatureMethod': 'HMAC-SHA1',
      'SignatureNonce': const Uuid().v4(),
      'SignatureVersion': '1.0',
      'Timestamp': '${now.toIso8601String().split('.').first}Z',
      'Version': '2019-02-28',
    };
    String escape(String s) => Uri.encodeQueryComponent(s)
        .replaceAll('+', '%20')
        .replaceAll('*', '%2A')
        .replaceAll('%7E', '~');
    final query = (params.keys.toList()..sort())
        .map((k) => '$k=${escape(params[k]!)}')
        .join('&');
    final signature = Hmac(sha1, utf8.encode('$secret&'))
        .convert(utf8.encode('GET&%2F&${escape(query)}'));
    final uri = Uri.parse(
        'https://nls-meta.cn-shanghai.aliyuncs.com/?Signature=${escape(base64Encode(signature.bytes))}&$query');
    final result =
        await _send(http.Request('GET', uri)..followRedirects = false, 65536);
    final token = jsonDecode(utf8.decode(result.bytes))['Token'];
    final value = token['Id'] as String;
    if (value.isEmpty) throw const FormatException('Empty token');
    _cached = (
      account: account,
      token: value,
      expires: int.parse(token['ExpireTime'].toString())
    );
    return value;
  }
}
