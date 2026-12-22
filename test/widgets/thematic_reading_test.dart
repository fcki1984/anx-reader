import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/page/settings_page/subpage/ai_chat_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _MarkdownPicker extends FilePicker {
  _MarkdownPicker(this.path);
  final String path;
  String? requestedName;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    requestedName = fileName;
    return path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book a, b;

  Future<Book> add(String title, String content) async {
    final book =
        Book.mock().copyWith(id: -1, title: title, filePath: '$title.epub');
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><head><title>Chapter</title></head><body><p>$content</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    book.id = await bookDao.save(book);
    return book;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-topic-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    a = await add('Liberty', 'Freedom means personal choice!!!');
    b = await add('Citizens', 'Freedom requires a fair hearing.');
  });
  tearDown(() async {
    for (final book in [a, b]) {
      await BookIndex.instance.remove(book.id);
    }
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<TopicRecord> legacyRecord() async {
    Future<Map<String, Object>> selection(Book book, String term) async {
      final key = await BookIndex.instance.ensure(book);
      final hit = (await BookIndex.instance.search(book, term)).single;
      return {
        'term': term,
        'title': book.title,
        'fingerprint': key.split(':').last,
        'anchors': [
          {'locator': hit.locator, 'digest': BookCitation.hash(hit)}
        ],
      };
    }

    const id = '12345678-bbbb-cccc-dddd-123456abcdef';
    final data = {
      'version': 1,
      'time': 10000000,
      'id': id,
      'question': 'Why?',
      'thoughts': 'First',
      'a': await selection(a, 'personal'),
      'b': await selection(b, 'hearing'),
    };
    final file = File('${root.path}/databases/topic_readings/$id.json');
    await file.parent.create();
    await file.writeAsString(jsonEncode(data));
    return TopicRecord.fromJson(data);
  }

  test(
      'resolve equal locations from the correct copy, reject replacements and isolate broken records',
      () async {
    expect(await TopicRecordStore.hasRecords(), isFalse);
    final round = await legacyRecord();
    expect(await TopicRecordStore.hasRecords(), isTrue);
    expect(round.a.anchors.single.locator, round.b.anchors.single.locator);
    final file = File('${root.path}/databases/topic_readings/bad.json');
    await file.writeAsString('{invalid');
    final records = await TopicRecordStore.load();
    expect(records.unreadable, isTrue);
    expect(records.items.single.id, round.id);
    expect((await round.a.restore())!.single.text, contains('personal choice'));
    expect((await round.b.restore())!.single.text, contains('fair hearing'));
    final broken = TopicSelection(round.a.book, '',
        [(locator: round.a.anchors.single.locator, digest: '0' * 64)]);
    expect((await broken.restore())!, isEmpty);
    await File(a.fileFullPath).copy(b.fileFullPath);
    expect(await round.b.restore(), isNull);
    expect((await TopicRecordStore.load()).items.single.thoughts, 'First');
    await TopicRecordStore.delete(round);
    expect((await TopicRecordStore.load()).items, isEmpty);
    expect(await TopicRecordStore.hasRecords(), isFalse);
    expect(await File(a.fileFullPath).exists(), isTrue);
    expect(await File(b.fileFullPath).exists(), isTrue);
  });

  testWidgets(
      'saved local thoughts and excerpts open read-only without generation',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> wait([int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await t.pump(const Duration(milliseconds: 110));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 14)));
      }
    }

    Future<void> openMenu() async {
      await t.pumpWidget(ProviderScope(
          key: UniqueKey(),
          child: const MaterialApp(
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              locale: Locale('en'),
              home: AiChatPage())));
      await wait(12);
      await t.tap(find.byTooltip('Show menu').first);
      await wait();
    }

    await openMenu();
    expect(find.text('Saved readings'), findsNothing);
    expect(find.text('Saved summary'), findsNothing);
    final oldCache = File('${root.path}/databases/book_memory.db');
    final original = await t.runAsync(() async {
      final record = await legacyRecord();
      final db = await databaseFactoryFfi.openDatabase(oldCache.path);
      await db.execute('CREATE TABLE entries (revision INTEGER PRIMARY KEY, '
          'bookKey TEXT, entryKey TEXT, updatedAt INTEGER, value TEXT)');
      await db.insert('entries', {
        'bookKey': record.a.book.fingerprint,
        'entryKey': 'summary:v1:aaa',
        'value': 'Cached chapter.',
        'updatedAt': 1,
      });
      await db.close();
      return oldCache.readAsBytes();
    });
    await openMenu();
    expect(find.text('Saved summary'), findsNothing);
    expect(await t.runAsync(oldCache.readAsBytes), original);
    await t.tap(find.text('Saved readings'));
    await wait();
    for (var i = 0; i < 15 && find.text('Why?').evaluate().isEmpty; i++) {
      await wait();
    }
    await t.tap(find.text('Why?'));
    await wait();
    for (var i = 0;
        i < 20 && find.byType(SelectableText).evaluate().length < 3;
        i++) {
      await wait();
    }
    expect(find.text('First'), findsWidgets);
    expect(find.textContaining('personal choice'), findsOneWidget);
    expect(find.textContaining('fair hearing'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        findsNothing);
    expect(find.text('Compare with AI'), findsNothing);
    expect(find.text('Save this round'), findsNothing);
    String? clipboard;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.tap(find.byTooltip('Copy as Markdown'));
    await wait();
    expect(clipboard, contains('# Why?'));
    expect(clipboard, contains('First'));
    expect(clipboard, contains('## Liberty'));
    expect(clipboard, contains('## Citizens'));
    expect(clipboard, contains('> Freedom means personal choice'));
    expect(clipboard, contains('> Freedom requires a fair hearing.'));
    final file = File('${root.path}/export.md');
    final picker = _MarkdownPicker(file.path);
    FilePicker.platform = picker;
    await t.tap(find.byTooltip('Save as Markdown'));
    await wait();
    expect(picker.requestedName, endsWith('.md'));
    expect(await t.runAsync(file.readAsString), clipboard);
    expect((await t.runAsync(TopicRecordStore.load))!.items, hasLength(1));
    expect(t.takeException(), isNull);
  });
}
