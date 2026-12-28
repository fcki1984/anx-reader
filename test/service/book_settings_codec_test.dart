import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/v2/book_settings_codec.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const epub = 'md5:abcdef0123456789abcdef0123456789';
const pdf = 'md5:11111111111111111111111111111111';
const comic = 'md5:22222222222222222222222222222222';
const other = 'md5:33333333333333333333333333333333';
const pdfKey = 'pdfBookConfigs';
final displayKey = 'localEpubTranslation.${readingDigest(epub)}';
String comicField(String field) =>
    'localReadingCache.comic$field.${readingDigest(comic)}';

Map<String, dynamic> snapshot() {
  final prefs = Prefs().prefs;
  return {for (final key in prefs.getKeys()) key: prefs.get(key)};
}

Future<void> install(Map<String, dynamic> data) async {
  SharedPreferences.setMockInitialValues(Map<String, Object>.from(data));
  await Prefs().initPrefs();
}

Future<void> receive(Map<String, dynamic> remote, Map<int, String> books) {
  final local = snapshot();
  final patch = BookSettingsCodec.decode(remote, local, books);
  expect(patch.keys.every(BookSettingsCodec.matchesKey), isTrue);
  local.addAll(patch);
  local.removeWhere((_, value) => value == null);
  return install(local);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only files of requested editions in the current library qualify',
      () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    await db.execute('CREATE TABLE tb_books (id INTEGER PRIMARY KEY, '
        'title TEXT, file_path TEXT, file_md5 TEXT, is_deleted INTEGER)');
    final dir = await Directory.systemTemp.createTemp('book-settings-');
    final original = documentPath;
    documentPath = dir.path;
    addTearDown(() async {
      documentPath = original;
      await dir.delete(recursive: true);
    });
    await Directory('${dir.path}/file').create();
    String key(int id) => 'md5:${md5.convert(utf8.encode('edition-$id'))}';
    Future<void> put(int id,
        {int? copy, String? path, bool deleted = false}) async {
      final name = path ?? 'file/$id.epub';
      if (id != 4 && path == null) {
        await File(getBasePath(name)).writeAsString('edition-$id');
      }
      await db.insert('tb_books', {
        'id': id,
        'title': 'Same title',
        'file_path': name,
        'is_deleted': deleted ? 1 : 0,
        'file_md5': id == 8 ? null : key(copy ?? id).substring(4).toUpperCase(),
      });
    }

    await put(1);
    await put(2);
    await put(3);
    await put(4); // Cloud row without original.
    await put(5, deleted: true);
    await put(6);
    await put(7, copy: 6); // Ambiguous even when one path is stale.
    await put(8);
    await put(9, path: 'file/../outside.epub');
    await File('${dir.path}/outside.epub').writeAsString('edition-9');
    await put(10); // No relevant settings on this run.
    await put(11);
    await File(getBasePath('file/11.epub')).writeAsString('changed');
    final local = {
      pdfKey: jsonEncode({'1': const PdfConfig().toJson()}),
      'localEpubTranslation.${readingDigest(key(2))}': '{"mode":"parallel"}',
    };
    Future<Map<int, String>> verify() =>
        BookSettingsCodec.verifiedBooks(db, local: local, remoteBookKeys: {
          for (var i = 3; i <= 11; i++)
            if (i != 10) key(i)
        });
    expect(await verify(), {1: key(1), 2: key(2), 3: key(3)});
    await File(getBasePath('file/1.epub')).writeAsString('new edition');
    await db.update('tb_books', {'is_deleted': 1}, where: 'id=2');
    expect(await verify(), {3: key(3)});
    expect(
        await BookSettingsCodec.verifiedBooks(db,
            local: {}, remoteBookKeys: {}),
        isEmpty);
  });

  test('EPUB display travels without either automatic or non-AI activation',
      () async {
    await install({});
    Prefs().fullTextTranslateService = TranslateService.ai;
    EpubTranslationSession(1, bookKey: epub)
      ..mode = TranslationModeEnum.parallel
      ..setStacked(true)
      ..setResume(TranslationResume.automatic);
    Prefs().setBookTranslationMode(1, TranslationModeEnum.sentence);
    final local = snapshot()
      ..['localBookGlossary.$epub.zh'] = 'private text'
      ..['localReadingCache.translations'] = 9999;
    final wire = BookSettingsCodec.encode(local, {1: epub});
    expect(wire, {
      epub: {
        'epub': {'mode': 'parallel', 'stacked': true}
      }
    });

    await install({});
    Prefs().fullTextTranslateService = TranslateService.ai;
    await receive(wire, {1: other, 17: epub});
    final book = EpubTranslationSession(17, bookKey: epub);
    expect(book.preferred, TranslationModeEnum.parallel);
    expect(book.stacked, isTrue);
    expect(book.running, isFalse);
    expect(book.canContinue, isFalse);
    expect(book.resume, TranslationResume.manual);
    expect(await book.translate('private'), isNull);
    expect(EpubTranslationSession(1, bookKey: other).preferred,
        TranslationModeEnum.bilingual);
    Prefs().fullTextTranslateService = TranslateService.deepl;
    expect(EpubTranslationSession(17, bookKey: epub).running, isFalse);
    expect(snapshot(), isNot(contains('bookTranslationModes')));
    expect(BookSettingsCodec.encode(snapshot(), {17: epub}), wire);
    await receive({epub: null}, {17: epub});
    expect(snapshot(), isNot(contains(displayKey)));
  });

  test('incoming displays and resets cannot grant or erase local consent',
      () async {
    await install({});
    Prefs().fullTextTranslateService = TranslateService.ai;
    EpubTranslationSession(20, bookKey: epub)
      ..mode = TranslationModeEnum.parallel
      ..setResume(TranslationResume.cached);
    final prior = jsonDecode(snapshot()[displayKey]);
    final wire = {
      epub: {
        'epub': {
          'mode': 'sentence',
          'stacked': true,
          'aiOn': true,
          'scope': 'hostile',
          'resume': 'automatic',
          'body': 'private',
        },
        'apiKey': 'private',
      },
    };
    expect(BookSettingsCodec.sanitize(wire), {
      epub: {
        'epub': {'mode': 'sentence', 'stacked': true}
      }
    });
    await receive(wire, {20: epub});
    final session = EpubTranslationSession(20, bookKey: epub);
    expect(session.preferred, TranslationModeEnum.sentence);
    expect(session.cachedOnly, isTrue);
    expect(session.running, isFalse);
    expect(jsonDecode(snapshot()[displayKey]),
        {...prior, 'mode': 'sentence', 'stacked': true});
    await receive({epub: null}, {20: epub});
    expect(jsonDecode(snapshot()[displayKey]),
        {...prior, 'mode': 'bilingual', 'stacked': false});
    expect(BookSettingsCodec.encode(snapshot(), {20: epub}), isEmpty);
    expect(BookSettingsCodec.decode({epub: null}, snapshot(), {20: epub}),
        isEmpty);
  });

  test('PDF overrides follow the edition across IDs and leave defaults alone',
      () async {
    await install({});
    const layout = PdfConfig(
        viewMode: PdfViewMode.facingPages,
        readingDirection: PdfReadingDirection.rtl,
        colorMode: PdfColorMode.sepia,
        marginCropMode: PdfMarginCropMode.manual,
        manualCropPercent: .12,
        rightCropPercent: .03,
        coverPageSeparate: false,
        columnOrder: PdfColumnOrder.rightFirst,
        horizontalScrollLock: true,
        reflowFontSize: 24,
        rotationQuarterTurns: 3,
        useOddEvenCrop: false);
    Prefs().savePdfConfigForBook(7, layout);
    final source = snapshot();
    final wire = BookSettingsCodec.encode(source, {7: pdf});
    expect(wire, {
      pdf: {'pdf': layout.toJson()}
    });
    await install({});
    Prefs().pdfConfig = const PdfConfig(colorMode: PdfColorMode.darkInvert);
    Prefs().savePdfConfigForBook(7, const PdfConfig(reflowFontSize: 28));
    final prior = snapshot();
    const books = {7: other, 8: pdf};
    await receive(wire, books);
    expect(Prefs().pdfConfigForBook(8).toJson(), layout.toJson());
    expect(Prefs().pdfConfigForBook(7).reflowFontSize, 28);
    expect(Prefs().pdfConfig.colorMode, PdfColorMode.darkInvert);
    expect(BookSettingsCodec.decode(wire, snapshot(), books), isEmpty);
    expect(BookSettingsCodec.encode(snapshot(), {8: pdf}), wire);

    Prefs().savePdfConfigForBook(8, layout.copyWith(reflowFontSize: 31));
    final changed = snapshot();
    final reply = BookSettingsCodec.encode(changed, {8: pdf});
    await install(source);
    await receive(reply, {7: pdf});
    expect(Prefs().pdfConfigForBook(7).reflowFontSize, 31);
    final repeated = BookSettingsCodec.encode(snapshot(), {7: pdf});
    expect(BookSettingsCodec.decode(repeated, changed, books), isEmpty);

    await install(changed);
    await receive({pdf: null}, books);
    expect(snapshot(), prior);
    expect(Prefs().hasCustomPdfConfigForBook(8), isFalse);
    expect(Prefs().pdfConfigForBook(8).colorMode, PdfColorMode.darkInvert);
  });

  test('PDF legacy crop and injected fields are normalized without leaks', () {
    final raw = {
      'manualCropPercent': .14,
      'path': '/secret',
      'token': 'secret'
    };
    final local = {
      pdfKey: jsonEncode({'7': raw})
    };
    final wire = BookSettingsCodec.encode(local, {7: pdf});
    expect(wire[pdf]['pdf']['rightCropPercent'], .14);
    expect(jsonEncode(wire), isNot(contains('secret')));
    expect(
        BookSettingsCodec.sanitize({
          pdf: {'pdf': raw}
        }),
        wire);
    expect(
        () => BookSettingsCodec.decode(wire, {pdfKey: 'secret'}, {7: pdf}),
        throwsA(isA<FormatException>().having(
            (e) => e.toString(), 'message', isNot(contains('secret')))));
    final full = {
      pdfKey: jsonEncode({for (int i = 0; i < 200; i++) '$i': raw})
    };
    expect(() => BookSettingsCodec.decode(wire, full, {201: pdf}),
        throwsStateError);
  });

  test(
      'comic overrides round-trip independently, with explicit false and reset',
      () async {
    final local = {
      comicField('Mode'): 'rtl',
      comicField('Layout'): 'pair',
      comicField('Width'): 20,
      comicField('Trim'): false,
      comicField('SecondHalf'): true,
      'comicDefaultMode': 'ltr',
    };
    final wire = BookSettingsCodec.encode(local, {1: comic});
    expect(wire, {
      comic: {
        'comic': {'mode': 'rtl', 'layout': 'pair', 'width': 20, 'trim': false}
      }
    });
    final untouched = {
      'beginDate': '2026-01-01',
      'comicDefaultTrim': true,
      'localReadingCache.comicMode.${readingDigest(other)}': 'strip',
      comicField('SecondHalf'): false,
    };
    await install(untouched);
    await receive(wire, {2: comic});
    expect(BookSettingsCodec.encode(snapshot(), {2: comic}), wire);
    expect(BookSettingsCodec.decode(wire, snapshot(), {2: comic}), isEmpty);
    await receive({
      comic: {
        'comic': {'layout': 'split'}
      }
    }, {
      2: comic
    });
    expect(snapshot(), {...untouched, comicField('Layout'): 'split'});
    await receive({comic: null}, {2: comic});
    expect(snapshot(), untouched);
    expect(BookSettingsCodec.matchesKey(comicField('SecondHalf')), isFalse);
    expect(
        BookSettingsCodec.matchesKey('localEpubTranslation./secret'), isFalse);
  });

  test('unavailable, path-based, ambiguous and unrelated objects never apply',
      () {
    final local = {
      pdfKey: jsonEncode({'1': const PdfConfig().toJson()})
    };
    final wire = BookSettingsCodec.encode(local, {1: pdf});
    for (final ids in <Map<int, String>>[
      {},
      {1: other},
      {1: 'path:title.pdf'},
      {1: 'title:other'},
      {1: pdf, 2: pdf},
      {0: pdf},
      {1: 'md5:invalid'},
    ]) {
      expect(BookSettingsCodec.decode(wire, {}, ids), isEmpty);
      expect(BookSettingsCodec.decode({pdf: null}, local, ids), isEmpty);
      if (ids[1] != other) {
        expect(BookSettingsCodec.encode(local, ids), isEmpty);
      }
    }
    expect(BookSettingsCodec.decode({}, local, {1: pdf}), isEmpty);
    expect(BookSettingsCodec.decode({other: null}, {pdfKey: '{}'}, {2: other}),
        isEmpty);
    expect(
        BookSettingsCodec.decode({pdf: null}, local, {1: pdf}), {pdfKey: null});
    expect(BookSettingsCodec.sanitize({'path:secret': null}), isEmpty);
  });

  test('malformed data cannot become defaults or change unrelated keys', () {
    for (final invalid in [
      {
        'epub': {'mode': 'off', 'aiOn': true}
      },
      {
        'epub': {'mode': 'sentence', 'stacked': 'yes'}
      },
      {
        'pdf': {'colorMode': 'bad'}
      },
      {
        'pdf': {'manualCropPercent': 5}
      },
      {
        'pdf': {
          'viewMode': {'url': 'private'}
        }
      },
      {
        'comic': {'mode': 'file:/path'}
      },
      {
        'comic': {'width': 19}
      },
      {
        'comic': {'width': 101}
      },
      {
        'comic': {'trim': 1}
      },
      {'localTavily': 'secret'},
    ]) {
      expect(() => BookSettingsCodec.decode({epub: invalid}, {}, {1: epub}),
          throwsFormatException);
      expect(
          BookSettingsCodec.decode({epub: invalid}, {}, {1: other}), isEmpty);
    }
  });
}
