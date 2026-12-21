import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _paragraph = 'One. Two!';
const _sentences = ['One.', 'Two!'];
const _from = LangListEnum.english;
const _to = LangListEnum.simplifiedChinese;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('sentence is saved independently and keeps old book modes', () async {
    await Prefs().prefs.setString('bookTranslationModes',
        '{"1":"bilingual","2":"translation-only","3":"original-only"}');
    EpubTranslationSession(4).mode = TranslationModeEnum.sentence;
    expect(jsonDecode(Prefs().prefs.getString('bookTranslationModes')!), {
      '1': 'bilingual',
      '2': 'translation-only',
      '3': 'original-only',
      '4': 'sentence',
    });
    expect(EpubTranslationSession(4).mode, TranslationModeEnum.sentence);
    expect(Prefs().getBookTranslationMode(5), TranslationModeEnum.off);
    Prefs().setBookTranslationMode(4, TranslationModeEnum.off);
    expect(Prefs().bookTranslationModes.containsKey('4'), isFalse);
  });

  test('DeepL rejects unsafe targets and never follows redirects with its key',
      () async {
    final provider = TranslateService.deepl.provider as ApiTranslateProvider;
    final requests = <RequestOptions>[];
    provider.client.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        requests.add(options);
        handler.resolve(Response(requestOptions: options, data: {
          'translations': [
            {'text': '一。'}
          ]
        }));
      },
    ));
    for (final address in [
      'file:///tmp',
      'https://other.example?key=secret',
      'https://user:pass@other.example'
    ]) {
      provider.saveConfig({'api_key': 'demo', 'api_url': address});
      await expectLater(provider.translateSentences(['one'], _from, _to),
          throwsFormatException);
    }
    expect(requests, isEmpty);
    provider.saveConfig(
        {'api_key': 'new-key', 'api_url': 'https://other.example/translate'});
    await provider.translateSentences(['one'], _from, _to);
    expect(requests.single.uri.host, 'other.example');
    expect(requests.single.followRedirects, isFalse);
    expect(requests.single.headers['Authorization'], 'DeepL-Auth-Key new-key');
  });

  for (final service in [
    TranslateService.microsoftApi,
    TranslateService.googleApi,
    TranslateService.deepl,
  ]) {
    test('${service.name} batches a paragraph and keeps single-text requests',
        () async {
      final provider = service.provider as ApiTranslateProvider;
      provider.saveConfig({'api_key': 'dummy'});
      final requests = <RequestOptions>[];
      provider.client.interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          requests.add(options);
          final text = requests.length == 1 ? ['一。', '二！'] : ['整段'];
          final data = switch (service) {
            TranslateService.microsoftApi => [
                for (final s in text)
                  {
                    'translations': [
                      {'text': s}
                    ]
                  }
              ],
            TranslateService.googleApi => {
                'data': {
                  'translations': [
                    for (final s in text) {'translatedText': s}
                  ]
                }
              },
            _ => {
                'translations': [
                  for (final s in text) {'text': s}
                ]
              },
          };
          handler.resolve(Response(requestOptions: options, data: data));
        },
      ));
      expect(
          await provider.translateParagraph(_paragraph, _from, _to,
              sentences: _sentences),
          ['一。', '二！']);
      final batch = requests.single;
      switch (service) {
        case TranslateService.microsoftApi:
          expect(batch.data, [
            {'Text': 'One.'},
            {'Text': 'Two!'}
          ]);
          expect(batch.queryParameters['to'], 'zh-CN');
        case TranslateService.googleApi:
          expect(batch.data['q'], _sentences);
          expect(batch.data['target'], 'zh-CN');
        case TranslateService.deepl:
          expect(batch.data['text'], _sentences);
          expect(batch.data['context'], _paragraph);
          expect(batch.data['target_lang'], 'ZH');
        default:
          fail('Unexpected service');
      }
      expect(await provider.translateParagraph(_paragraph, _from, _to), '整段');
      expect(
          await provider
              .translateParagraph('One.', _from, _to, sentences: ['One.']),
          '整段');
      expect(requests, hasLength(3));
    });
  }

  test(
      'empty rows fall back once, oversized batches skip directly to paragraph and network errors propagate',
      () async {
    final provider = TranslateService.deepl.provider as ApiTranslateProvider;
    provider.saveConfig({'api_key': 'dummy'});
    final requests = <RequestOptions>[];
    provider.client.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        requests.add(options);
        if (requests.length >= 4) {
          handler.reject(DioException(requestOptions: options));
          return;
        }
        handler.resolve(Response(requestOptions: options, data: {
          'translations': [
            {'text': '整段'},
            if (requests.length == 1) {'text': '  '},
          ]
        }));
      },
    ));
    for (final source in [_sentences, List.filled(51, 'One.')]) {
      final paragraph = source.join(' ');
      expect(
          await provider.translateParagraph(paragraph, _from, _to,
              sentences: source),
          '整段');
      expect(requests.last.data['text'], [paragraph]);
      expect(requests.last.data.containsKey('context'), isFalse);
    }
    await expectLater(
        provider.translateParagraph(_paragraph, _from, _to,
            sentences: _sentences),
        throwsA(isA<DioException>()));
    expect(requests, hasLength(4));
  });

  test('glossary is local, scoped to a book and target, and edits pause AI',
      () async {
    final prefs = Prefs();
    prefs.fullTextTranslateService = TranslateService.ai;
    prefs.fullTextTranslateTo = _to;
    final book = Book.mock().copyWith(md5: 'a1');
    final key = glossaryBookKey(book);
    final session = EpubTranslationSession(book.id, bookKey: key);
    session.mode = TranslationModeEnum.sentence;
    await prefs.saveBookGlossary(key, _to, {'One': '壹'});
    expect(session.refreshSettings(), isTrue);
    expect(session.mode, TranslationModeEnum.off);
    expect(await session.translate(_paragraph), isNull);
    expect(
        (await prefs.buildPrefsBackupMap()).toString(), isNot(contains('壹')));
    await prefs.prefs.reload();
    expect(decodeBookGlossary(prefs.bookGlossary(key, _to)), {'One': '壹'});
    expect(prefs.bookGlossary(glossaryBookKey(book.copyWith(md5: 'b2')), _to),
        isNull);
    expect(prefs.bookGlossary(key, _from), isNull);
    session.mode = TranslationModeEnum.bilingual;
    await prefs.saveBookGlossary(key, _from, {'One': 'English'});
    expect(session.refreshSettings(), isFalse);
    expect(session.mode, TranslationModeEnum.bilingual);
    prefs.fullTextTranslateTo = _from;
    expect(session.refreshSettings(), isTrue);
    expect(session.mode, TranslationModeEnum.off);
    prefs.fullTextTranslateService = TranslateService.deepl;
    session.refreshSettings();
    session.mode = TranslationModeEnum.bilingual;
    await prefs.saveBookGlossary(key, _from, {});
    expect(session.refreshSettings(), isFalse);
    expect(session.mode, TranslationModeEnum.bilingual);
  });

  test(
      'AI uses the translation route, validates IDs and falls back only for the affected paragraph',
      () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    Prefs().saveAiProviders([
      AiProvider(
        id: 'local',
        title: 'Local',
        url: 'http://127.0.0.1:${server.port}/v1',
        protocol: AiProtocol.responses,
        model: 'chat',
        models: const ['chat', 'translator'],
        apiKeys: const [AiApiKey(id: 'k', key: 'dummy')],
      ),
    ]);
    await setAiRoute(AiScenario.translate,
        const AiRoute(providerId: 'local', model: 'translator'));
    await setScenarioEffort(AiScenario.translate, AiReasoningEffort.low);
    await Prefs().prefs.setString('aiPrompt_fullTextTranslate',
        'Custom {from_locale} to {to_locale} {text}');
    final requests = <Map<String, dynamic>>[];
    const valid = '<think>ignore</think>\n```json\n[[1,"一。"],[2,"二！"]]\n```';
    final answers = [
      valid,
      '[[2,"二！"],[1,"一。"]]',
      '一。二！',
      '[[1,"一。"]]',
      '一。二！',
      'invalid',
      '一。二！',
      valid
    ];
    Future<void> Function()? beforeReply;
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      await beforeReply?.call();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': answers.removeAt(0),
      }));
      await request.response.close();
    });
    Prefs().fullTextTranslateFrom = _from;
    Prefs().fullTextTranslateTo = _to;
    final session = EpubTranslationSession(7);
    session.mode = TranslationModeEnum.bilingual;
    Prefs().fullTextTranslateService = TranslateService.ai;
    await Prefs().saveBookGlossary(session.bookKey, _to, {
      'One': '壹',
      'Two': '贰',
      '1': 'private batch ID',
      'On': 'private partial match',
      'unseen': 'private unrelated',
    });
    await Prefs()
        .saveBookGlossary(session.bookKey, _from, {'One': 'private language'});
    await Prefs().saveBookGlossary('8:', _to, {'One': 'private book'});
    session.refreshSettings();
    Future<Object?> translate() =>
        session.translate(_paragraph, sentences: _sentences);
    expect(session.mode, TranslationModeEnum.off);
    expect(await translate(), isNull);
    expect(requests, isEmpty);
    session.mode = TranslationModeEnum.sentence;
    expect(await translate(), ['一。', '二！']);
    final input = requests.single['input'].toString();
    expect(input, contains('Custom English to 简体中文'));
    expect(input, contains('[[1,"One."],[2,"Two!"]]'));
    for (var i = 0; i < 3; i++) {
      expect(await translate(), '一。二！');
      expect(requests.last['input'].toString(), contains(_paragraph));
    }
    expect(await translate(), ['一。', '二！']);
    final reopened = EpubTranslationSession(7);
    expect(reopened.mode, TranslationModeEnum.off);
    expect(await reopened.translate(_paragraph, sentences: _sentences), isNull);
    expect(Prefs().getBookTranslationMode(7), TranslationModeEnum.bilingual);
    session.mode = TranslationModeEnum.off;
    expect(await translate(), isNull);
    expect(requests, hasLength(8));
    for (final request in requests) {
      final prompt = request['input'].toString();
      expect(prompt, contains('{"One":"壹","Two":"贰"}'));
      expect(prompt, isNot(contains('private')));
    }
    await Prefs().saveBookGlossary(session.bookKey, _to, {'One': '一'});
    expect(session.refreshSettings(), isTrue);
    expect(await translate(), isNull);
    expect(requests, hasLength(8));
    answers.add('一。二！');
    session.mode = TranslationModeEnum.bilingual;
    expect(await translate(), '一。二！');
    expect(requests.last['input'].toString(), contains('{"One":"一"}'));
    expect(requests.last['input'].toString(), isNot(contains('壹')));
    session.mode = TranslationModeEnum.sentence;
    answers.addAll(['invalid', 'obsolete paragraph fallback']);
    beforeReply = () async {
      await Prefs().saveBookGlossary(session.bookKey, _to, {});
      session.refreshSettings();
    };
    expect(await translate(), isNull);
    expect(answers, ['obsolete paragraph fallback']);
    expect(requests.map((r) => r['model']), everyElement('translator'));
    expect(requests.map((r) => r['reasoning']['effort']), everyElement('low'));
  });
}
