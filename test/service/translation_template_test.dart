import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/translate/translation_template.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _from = LangListEnum.english;
const _to = LangListEnum.simplifiedChinese;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('legacy requirements migrate without deleting either original',
      () async {
    final prefs = Prefs();
    await prefs.prefs.setString('aiPrompt_translate', 'Selection {{text}}');
    expect(prefs.translationRequirements, 'Selection {{text}}');
    const body = 'Body {from_locale} {{to_locale}} {text} {contextText} {x}';
    await prefs.prefs.setString('aiPrompt_fullTextTranslate', body);
    expect(prefs.translationRequirements, body);
    const raw = 'Anna\n{contextText} and {{text}}';
    final rendered = TranslationTemplate.current().render(raw, _from, _to);
    expect(rendered, contains('Body English 简体中文 the source below  {x}'));
    expect(rendered, endsWith(jsonEncode(raw)));
    prefs.translationRequirements = '  ';
    await prefs.prefs.reload();
    expect(prefs.translationRequirements, isEmpty);
    expect(prefs.prefs.getString('aiPrompt_fullTextTranslate'), body);
    expect(prefs.prefs.getString('aiPrompt_translate'), 'Selection {{text}}');
  });

  test('only AI translation scope changes on template edits', () {
    final prefs = Prefs();
    String key(TranslateService service) =>
        translationProfile(service, _from, _to);
    final ai = key(TranslateService.ai);
    final deepl = key(TranslateService.deepl);
    prefs.fullTextTranslateService = TranslateService.ai;
    final session = EpubTranslationSession(2)
      ..mode = TranslationModeEnum.parallel
      ..setResume(TranslationResume.automatic);
    expect(EpubTranslationSession(2).running, isTrue);
    prefs.aiCustomSystemPrompt = 'confidential chat only';
    expect(session.refreshSettings(), isFalse);
    prefs.translationRequirements = 'Keep names unchanged.';
    expect(key(TranslateService.ai), isNot(ai));
    expect(key(TranslateService.deepl), deepl);
    expect(EpubTranslationSession(2).running, isFalse);
    expect(session.refreshSettings(), isTrue);
    expect(session.resume, TranslationResume.manual);
    expect(session.running, isFalse);
    prefs.translationRequirements = '';
    expect(key(TranslateService.ai), ai);
    expect(session.refreshSettings(), isTrue);
    expect(EpubTranslationSession(2).running, isFalse);
  });

  test(
      'selection, body and aligned requests share the same translation rules, '
      'independent of explanations, chat instructions and previews', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    server.listen((request) async {
      final result = jsonDecode(await utf8.decoder.bind(request).join());
      requests.add(result['input'].toString());
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': requests.length == 3
            ? '[[1,"甲"],[2,"乙"]]'
            : '<think>ignore</think>译文',
      }));
      await request.response.close();
    });
    final prefs = Prefs();
    prefs.saveAiProviders([
      AiProvider(
        id: 'local',
        title: 'Local',
        url: 'http://127.0.0.1:${server.port}/v1',
        protocol: AiProtocol.responses,
        model: 'translator',
        apiKeys: const [AiApiKey(id: 'k', key: 'dummy')],
      ),
    ]);
    prefs.aiCustomSystemPrompt = 'private-chat-only';
    prefs.translationRequirements = 'Use an informal tone.';
    String selection(SelectionMode mode) => selectionPrompt(mode, 'One.',
        language: 'zh-CN',
        from: _from,
        to: _to,
        contextText: 'private-context');
    final normal = selection(SelectionMode.translate);
    expect(normal, TranslationTemplate.current().render('One.', _from, _to));
    expect(normal, isNot(contains('private-context')));
    final explain = selection(SelectionMode.explain);
    expect(explain, contains('private-context'));
    expect(explain, isNot(contains(prefs.translationRequirements)));
    final provider = AiTranslateProvider();
    for (final full in [false, true]) {
      final response = await provider
          .translateStream('One.', _from, _to,
              contextText: 'private-context', isFullText: full)
          .last;
      expect(response.trim(), '译文');
    }
    expect(await provider.translateSentences(['One.', 'Two!'], _from, _to),
        ['甲', '乙']);
    expect(requests, hasLength(3));
    expect(requests.first, contains(normal));
    expect(requests[1], contains(normal));
    expect(requests.last, contains('[[1,"One."],[2,"Two!"]]'));
    for (final request in requests) {
      expect(request, contains('ONLY the translated text'));
      expect(request, contains('paragraph breaks, formatting, symbols'));
      expect(request, contains('names and terminology'));
      expect(request, contains(prefs.translationRequirements));
      expect(request, isNot(contains('private-')));
    }
    final preview = AiTranslateProvider(
        template: const TranslationTemplate('Draft preference'));
    await preview.translateStream('Sample.', _from, _to, isFullText: true).last;
    expect(requests.last, contains('Draft preference'));
    expect(requests.last, isNot(contains(prefs.translationRequirements)));
    expect(prefs.translationRequirements, 'Use an informal tone.');
  });
}
