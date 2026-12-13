import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/epub_translation_cache.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const sentence = TranslationModeEnum.sentence;
  const paragraph = TranslationModeEnum.bilingual;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('paused books remember layout without enabling translation', () async {
    final book = EpubTranslationSession(1);
    book.choose(sentence);
    expect(book.active, isFalse);
    book.toggle();
    expect(EpubTranslationSession(1).mode, sentence);
    book.toggle();
    final reopened = EpubTranslationSession(1);
    expect(reopened.active, isFalse);
    expect(reopened.preferred, sentence);
    expect(EpubTranslationSession(2).preferred, paragraph);
    reopened.toggle();
    expect(reopened.mode, sentence);
    await reopened.reset();
    expect(EpubTranslationSession(1).preferred, paragraph);
    expect(EpubTranslationSession(1).active, isFalse);
  });

  test('independent per-book consent, offline cache, pause, and route changes',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(
          {'status': 'completed', 'output_text': '[[1,"甲"],[2,"乙"]]'}));
      await request.response.close();
    });
    final prefs = Prefs();
    prefs.saveAiProviders([
      AiProvider(
          id: 'fake',
          title: 'Fake',
          url: 'http://127.0.0.1:${server.port}/v1',
          protocol: AiProtocol.responses,
          model: 'one',
          models: const ['one', 'two'],
          apiKeys: const [AiApiKey(id: 'k', key: 'dummy')])
    ]);
    await setAiRoute(
        AiScenario.translate, const AiRoute(providerId: 'fake', model: 'one'));
    prefs.fullTextTranslateService = TranslateService.ai;
    prefs.fullTextTranslateTo = LangListEnum.simplifiedChinese;
    final temp = await Directory.systemTemp.createTemp('reader-translations-');
    addTearDown(() => temp.delete(recursive: true));
    final cache = EpubTranslationCache(path: '${temp.path}/test.db');
    addTearDown(cache.close);
    EpubTranslationSession open([String key = 'book']) =>
        EpubTranslationSession(1, bookKey: key, cache: cache);
    Future<Object?> read(EpubTranslationSession s, [String text = 'A. B.']) =>
        s.translate(text, sentences: const ['A.', 'B.']);
    final book = open();
    book.mode = sentence;
    expect(await read(book), ['甲', '乙']);
    expect(calls, 1);
    await cache.close();
    final manual = open();
    expect(manual.active, isFalse);
    expect(manual.canContinue, isTrue);
    expect(manual.preferred, sentence);
    expect(await read(manual), isNull);
    manual.setResume(TranslationResume.cached);
    final offline = open();
    expect(offline.cachedOnly, isTrue);
    expect(await read(offline), ['甲', '乙']);
    expect(await read(offline, 'not cached'), isNull);
    offline.choose(paragraph);
    expect(await read(offline), isNull);
    expect(calls, 1);
    offline.choose(sentence);
    offline.toggle();
    expect(await read(offline), ['甲', '乙']);
    expect(calls, 1);
    offline.setResume(TranslationResume.automatic);
    final auto = open();
    expect(auto.running, isTrue);
    expect(open('other').active, isFalse);
    expect(auto.preferred, sentence);
    expect(
        (await prefs.buildPrefsBackupMap())
            .keys
            .any((k) => k.startsWith('localEpubTranslation.')),
        isFalse);
    expect(await read(auto, 'another'), ['甲', '乙']);
    expect(calls, 2);
    auto.toggle();
    expect(open().active, isFalse);
    auto.toggle();
    expect(open().running, isTrue);
    await setAiRoute(
        AiScenario.translate, const AiRoute(providerId: 'fake', model: 'two'));
    expect(await read(auto, 'different'), isNull);
    expect(open().resume, TranslationResume.manual);
    expect(open().active, isFalse);
    expect(calls, 2);
    await setAiRoute(
        AiScenario.translate, const AiRoute(providerId: 'fake', model: 'one'));
    await auto.clearCache();
    auto.setResume(TranslationResume.cached);
    auto.toggle();
    expect(await read(open()), isNull);
    expect(calls, 2);
    const parallel = TranslationModeEnum.parallel;
    final pair = open('paired');
    pair.choose(parallel);
    expect(await pair.translateParallel(['A.']), isNull);
    pair.toggle();
    expect(await pair.translate('stale inline request'), isNull);
    expect(await pair.translateParallel(['A.', 'B.', 'A.']), ['甲', '乙', '甲']);
    expect(calls, 3);
    expect(await pair.translateParallel(['B.']), ['乙']);
    expect(open('paired').active, isFalse);
    pair.setResume(TranslationResume.cached);
    await cache.close();
    final restored = open('paired');
    expect(restored.cachedOnly, isTrue);
    expect(restored.mode, parallel);
    expect(
        await restored.translateParallel(['B.', 'C.', 'A.']), ['乙', null, '甲']);
    restored.choose(sentence);
    expect(await restored.translateParallel(['A.']), isNull);
    restored.choose(parallel);
    await restored.clearCache();
    expect(
        await pair.translateParallel(['A.', 'B.', 'C.']), [null, null, null]);
    expect(calls, 4);
    pair.close();
    expect(await pair.translateParallel(['A.']), isNull);
    await auto.reset();
    expect(open().active, isFalse);
    expect(open().preferred, paragraph);
  });
}
