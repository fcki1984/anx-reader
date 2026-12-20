import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ReadingCache cache;
  late String path;
  const audio = ReadingCacheKind.audio;
  const translations = ReadingCacheKind.translations;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final dir = await Directory.systemTemp.createTemp('reader-cache-');
    path = '${dir.path}/cache.db';
    cache = ReadingCache(path: path);
    addTearDown(() async {
      await cache.close();
      await dir.delete(recursive: true);
    });
  });
  Future<void> put(String book, String text) =>
      cache.write(book, text, 'translated $text', revision: cache.revision);

  test('upgrading a v1 cache preserves aligned entries and order', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) => db.execute('''
             CREATE TABLE translations (
               id INTEGER PRIMARY KEY AUTOINCREMENT, book TEXT NOT NULL,
               digest TEXT NOT NULL, value TEXT NOT NULL, UNIQUE(book,digest)
             )'''),
        ));
    await db.insert('translations', {
      'book': 'a',
      'digest': 'x',
      'value': jsonEncode(['one', 'two'])
    });
    await db.close();
    expect(await cache.read('a', 'x', 2), ['one', 'two']);
    expect(await cache.read('a', 'x', 3), isNull);
    await put('a', 'y');
    expect((await cache.usage())['a']?.translations, 2);
    await cache.setLimit(translations, 1);
    expect(await cache.read('a', 'x', 2), isNull);
    expect(await cache.read('a', 'y', null), 'translated y');
  });

  test(
      'LRU limits, per-book / kind clearing, disabling and local-only settings',
      () async {
    await cache.setLimit(translations, 2);
    await cache.setLimit(audio, 5);
    await put('a', '1');
    await put('b', '2');
    expect(await cache.read('a', '1', null), 'translated 1');
    await put('a', '3');
    expect(await cache.read('b', '2', null), isNull);
    var calls = 0;
    Future<Uint8List> fetch(String book, String id, int bytes) =>
        cache.audio(book, id, () async {
          calls++;
          return Uint8List(bytes);
        });
    await fetch('a', '1', 2);
    await fetch('b', '1', 3);
    await fetch('a', '1', 2);
    await fetch('b', '2', 2);
    expect(calls, 3);
    expect(await cache.usage(), {
      'a': (audioBytes: 2, translations: 2),
      'b': (audioBytes: 2, translations: 0),
    });
    await cache.close();
    await fetch('a', '1', 2);
    expect(calls, 3);
    await fetch('a', 'huge', 6);
    await fetch('a', 'empty', 0);
    expect((await cache.usage())['a']?.audioBytes, 2);
    await cache.clear(book: 'a', kind: translations);
    expect((await cache.usage())['a'], (audioBytes: 2, translations: 0));
    await cache.clear(book: 'a');
    expect((await cache.usage()).keys, ['b']);
    await put('a', '4');
    await cache.setLimit(audio, 0);
    await fetch('b', '2', 2);
    await fetch('b', '2', 2);
    expect(calls, 7);
    expect((await cache.usage()).keys, ['a']);
    await cache.setLimit(translations, 0);
    await put('b', '5');
    expect(await cache.usage(), isEmpty);
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .any((s) => s.startsWith('localReadingCache.')),
        isFalse);
  });

  test(
      'coalesces audio requests, reads long audio, excludes failed responses and honors clear in flight',
      () async {
    final long = Uint8List(ReadingCache.mb * 2 + 11)..last = 123;
    var calls = 0;
    Future<Uint8List> fetch() => cache.audio('book', 'clip', () async {
          calls++;
          return long;
        });
    await Future.wait([fetch(), fetch(), fetch()]);
    await cache.close();
    final audio = await fetch();
    expect(audio.last, 123);
    expect(audio.length, long.length);
    expect(calls, 1);
    await expectLater(
        cache.audio('book', 'bad', () async => throw const FormatException()),
        throwsFormatException);
    expect((await cache.usage())['book']?.audioBytes, long.length);
    final oldSize = await File(path).length();
    final started = Completer<void>();
    final waiting = Completer<Uint8List>();
    final pending = cache.audio('book', 'pending', () {
      started.complete();
      return waiting.future;
    });
    final revision = cache.revision;
    await started.future;
    await cache.clear();
    waiting.complete(Uint8List(4));
    await pending;
    await cache.write('book', 'late', 'stale', revision: revision);
    expect(await cache.usage(), isEmpty);
    expect(await File(path).length(), lessThan(oldSize));
  });

  test(
      'reopening a sentence bypasses the old in-flight synthesis but shares saved audio',
      () async {
    final old = Completer<Uint8List>();
    final started = Completer<void>();
    final playing = cache.audio('book', 'same', () {
      started.complete();
      return old.future;
    }, playback: Object());
    await started.future;
    final run = Object();
    var issued = 0;
    Future<Uint8List> fresh() => cache.audio('book', 'same', () async {
          issued++;
          return Uint8List.fromList([7]);
        }, playback: run);
    final clips = await Future.wait([fresh(), fresh()])
        .timeout(const Duration(seconds: 3));
    expect(issued, 1);
    expect(clips.map((clip) => clip.single), [7, 7]);
    old.complete(Uint8List(0));
    await playing;
    final fromDisk = await cache.audio(
        'book', 'same', () async => fail('cache miss'),
        playback: Object());
    expect(fromDisk.single, 7);
  });

  test(
      'speech key respects model, voice, pitch, speed and instructions without storing keys or source',
      () async {
    final provider = OpenAiTtsProvider();
    final config = {
      'url': 'https://example.invalid/v1',
      'key': 'secret-credential',
      'model': 'a',
      'voice': 'nora',
      'instructions': 'speak softly',
    };
    await Prefs().saveOnlineTtsConfig('openai', config);
    const text = 'private book excerpt';
    String key() => provider.voiceDigest(text, 1, 1);
    final first = key();
    expect(first, isNot(provider.voiceDigest(text, 0.8, 1)));
    expect(first, isNot(provider.voiceDigest(text, 1, 0.9)));
    expect(first, isNot(provider.voiceDigest('other', 1, 1)));
    for (final field in ['url', 'model', 'voice', 'instructions', 'key']) {
      await Prefs()
          .saveOnlineTtsConfig('openai', {...config, field: 'changed'});
      expect(key(), field == 'key' ? first : isNot(first));
    }
    await cache.audio('b', first, () async => Uint8List(5));
    await cache.close();
    final db = latin1.decode(await File(path).readAsBytes());
    expect(db, isNot(contains('secret-credential')));
    expect(db, isNot(contains('speak softly')));
    expect(db, isNot(contains(text)));
  });

  test(
      'API sentence, parallel and reopened reading share translations with no extra network calls',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <List<String>>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      final lines = (body['text'] as List).cast<String>();
      requests.add(lines);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'translations': [
          for (final s in lines) {'text': '<$s>'}
        ]
      }));
      await request.response.close();
    });
    final prefs = Prefs();
    prefs.saveTranslateServiceConfig(TranslateService.deepl, {
      'api_url': 'http://127.0.0.1:${server.port}/translate',
      'api_key': 'fake',
    });
    prefs.fullTextTranslateService = TranslateService.deepl;
    prefs.fullTextTranslateTo = LangListEnum.simplifiedChinese;
    final session = EpubTranslationSession(1, cache: cache)
      ..mode = TranslationModeEnum.sentence;
    expect(await session.translate('A. B.', sentences: ['A.', 'B.']),
        ['<A.>', '<B.>']);
    session.mode = TranslationModeEnum.parallel;
    expect(await session.translateParallel(['B.', 'C.']), ['<B.>', '<C.>']);
    await cache.close();
    final reopened = EpubTranslationSession(1, cache: cache);
    expect(await reopened.translateParallel(['B.', 'A.']), ['<B.>', '<A.>']);
    expect(requests, [
      ['A.', 'B.'],
      ['C.']
    ]);
    await reopened.clearCache();
    expect(await cache.usage(), isEmpty);
  });
}
