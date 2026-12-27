import 'package:anx_cloud_server/services/shared_preferences.dart';
import 'package:anx_cloud_server/import/legacy_archive.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/import/anx_dir_importer.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late CloudDatabase db;
  late AnxDirImporter importer;
  late Map<String, dynamic> frozen;
  File file(String name) => File(p.join(root.path, 'source', name));
  const device = 'anx/sync_v2/devices/A';
  const key = 'md5:cb81497a4290b9132b5689432655242f';
  void write(String name, dynamic doc) {
    final f = file(name)..parent.createSync(recursive: true);
    if (doc is List<int>) {
      f.writeAsBytesSync(doc);
    } else {
      f.writeAsStringSync(jsonEncode(doc));
    }
  }

  Map<String, String> snapshot() => {
        for (final f
            in file('.').parent.listSync(recursive: true).whereType<File>())
          f.path: sha256.convert(f.readAsBytesSync()).toString()
      };
  Future<ImportReport> run(
          {bool dry = false, String? expected, String source = 'anx'}) =>
      importer.importDirectory(file(source).path,
          dryRun: dry, expectedFingerprint: expected);
  setUp(() {
    root = Directory.systemTemp.createTempSync('anx-migrate-test-');
    final target = p.join(root.path, 'target');
    db = CloudDatabase.open(target);
    importer = AnxDirImporter(db: db, blobStore: BlobStore(target));
    frozen =
        jsonDecode(File('test/fixtures/frozen/export.json').readAsStringSync());
    for (final e in frozen.entries) {
      write(e.key, e.value is String ? base64Decode(e.value) : e.value);
    }
  });
  tearDown(() {
    db.close();
    root.deleteSync(recursive: true);
  });
  test('an explicit translation reset wins over both older prompt keys',
      () async {
    write('anx/anx_shared_prefs.json', {
      'translationRequirements': {'type': 'string', 'value': ''},
      'aiPrompt_fullTextTranslate': {'type': 'string', 'value': 'old'},
      'aiPrompt_translate': {'type': 'string', 'value': 'older'},
      'customCSSEnabled': {'type': 'bool', 'value': true},
    });
    expect((await run()).applied, true);
    expect(
        SharedPreferences(db, 'translation').read()['values']
            ['translationRequirements'],
        '');
    expect(jsonEncode(db.getAllPreferences()), isNot(contains('old')));
  });
  test(
      '2.0.17 portable defaults reach native and web, never device permissions',
      () async {
    final reset = ThoughtVersions.initial(
        const HlcTimestamp(wallTimeMs: 42, counter: 0, nodeId: 'A'), null);
    write('$device/preferences-reading.json', {
      'version': 1,
      'device': 'A',
      'generation': '',
      'entries': {'annotationColor': reset.toJson()}
    });
    final fields = <String, dynamic>{
      'themeMode': 'dark',
      'bookshelfListView': true,
      'ttsRate': .85,
      'translateTo': 'fr',
      'translationRequirements': '保留专名',
      'notesLayout': 'journal',
      'comicDefaultWidth': 82,
      'annotationColor': 'abcdef',
      'readStyle': '{"fontSize":1.65,"fontWeight":500}',
      'font': jsonEncode({
        'name': 'test',
        'label': 'privateFolder',
        'path': r'C:\privateFolder\书体.otf'
      }),
      'bgimg': jsonEncode({
        'type': 'localFile',
        'path': 'privateFolder/纸.jpg',
        'alignment': 'center'
      }),
      'readingRules': '{"convertChineseMode":"s2t","bionicReading":false}',
      'codeHighlightTheme': 'github',
      'customCSS': 'p {color:green}',
      'customCSSEnabled': true,
      'autoTranslateSelection': true,
      'enableJsForEpub': true,
      'translateService': 'ai',
      'ttsService': 'openai',
      'syncComicFiles': true,
      'syncAiApiKeys': true,
      'apiKey': 'privateKey',
    };
    write('anx/anx_shared_prefs.json', {
      for (final entry in fields.entries)
        entry.key: {
          'type': entry.value.runtimeType.toString().toLowerCase(),
          'value': entry.value
        },
    });
    final preview = await run(dry: true);
    expect(preview.errors, isEmpty);
    expect(db.latestSeq, 0);
    expect((await run(expected: preview.fingerprint)).applied, isTrue);
    Map entries(String group) =>
        db.getPreferenceGroup('group_$group')?['payload']['entries'] ?? {};
    final reading = entries('reading');
    expect(
        reading.keys,
        containsAll([
          'readStyle',
          'font',
          'bgimg',
          'readingRules',
          'codeHighlightTheme',
          'customCSS'
        ]));
    expect(
        ThoughtVersions.fromJson(reading['annotationColor']).deleted, isTrue);
    dynamic value(String group, String key) =>
        jsonDecode(ThoughtVersions.fromJson(entries(group)[key]).visible!);
    expect(jsonDecode(value('reading', 'font')), {
      'name':
          'anxFont_${sha1.convert(utf8.encode('书体.otf')).toString().substring(0, 12)}'
    });
    expect(jsonDecode(value('reading', 'bgimg'))['path'],
        sha256.convert(utf8.encode('纸.jpg')).toString());
    expect(value('shelf', 'bookshelfListView'), true);
    expect(value('notes', 'notesLayout'), 'journal');
    expect(value('comicPdf', 'comicDefaultWidth'), 82);
    expect(value('narration', 'ttsRate'), .85);
    expect(value('translation', 'translateTo'), 'fr');
    expect(value('translation', 'translationRequirements'), '保留专名');
    expect(entries('translation'), isNot(contains('translateService')));
    expect(entries('narration'), isNot(contains('ttsService')));
    final all = jsonEncode(db.getAllPreferences());
    for (final key in [
      'privateFolder',
      'privateKey',
      'customCSSEnabled',
      'autoTranslateSelection',
      'enableJsForEpub',
      'syncComicFiles',
      'syncAiApiKeys'
    ]) {
      expect(all, isNot(contains(key)));
    }
    final web = SharedPreferences(db, 'reading');
    expect(web.read()['values']['font'], value('reading', 'font'));
    expect(web.read()['values']['annotationColor'], isNull);
    await db.writeTxn(() =>
        web.write({'pageTurnStyle': 'slide', 'pageCurlEnabled': true}, 'web'));
    expect((await run()).alreadyApplied, true);
    expect(value('reading', 'pageCurlEnabled'), true);
  });
  test(
      'frozen Android serializers: preview, six kinds, pinned chat, atomic replay',
      () async {
    final before = snapshot();
    final preview = await run(dry: true);
    expect(preview.errors, isEmpty);
    expect(preview.aiSessionsImported, 1);
    expect(preview.readingDataImported, 6);
    expect(db.latestSeq, 0);
    expect(Directory(importer.blobStore.blobsRoot).listSync(), isEmpty);
    final result = await run(expected: preview.fingerprint);
    expect(result.applied, isTrue, reason: result.errors.toString());
    expect(snapshot(), before);
    final chat = db.getAiHistoryBundle()['conversations'].single;
    expect(chat['bookKey'], key);
    expect(chat['messages'][1]['content'], '合成回答');
    expect(chat['pinned'], isTrue);
    // 2.0.17 stored glossaries only in device preferences.
    for (final kind in ReadingRecord.kinds.difference({'glossaries'})) {
      expect(
          db.getReadingDataRecords(kind), frozen['$device/reading-$kind.json']);
    }
    expect(db.getBook(key)!.totalReadingSeconds, 123);
    final n = db.latestSeq;
    for (final table in ['reading_data_items', 'ai_sessions']) {
      expect(
          db.db.select(
              'SELECT * FROM $table t LEFT JOIN change_log c ON c.seq=t.server_seq WHERE c.seq IS NULL OR t.server_seq>?',
              [n]),
          isEmpty);
    }
    expect((await run()).alreadyApplied, isTrue);
    expect(db.latestSeq, n);
  });
  test(
      '2.0.17 ZIP carries notes, chapters, rule IDs and time but no device chat',
      () async {
    const zip = 'AnxReader-Backup.zip';
    final preview = await run(dry: true, source: zip);
    expect(preview.errors, isEmpty);
    expect(preview.legacyDbFound, isTrue);
    expect(preview.totalBooks, 1);
    expect(preview.totalNotes, 1);
    expect(preview.totalReadingSeconds, 123);
    expect(preview.warnings.join(), contains('omits chats'));
    final result = await run(source: zip, expected: preview.fingerprint);
    expect(result.applied, isTrue, reason: result.errors.toString());
    expect(db.listNotes().single.record.content, '合成选文');
    expect(db.listBooks().single.record.bookKey, key);
    for (final kind in ['chapters', 'replacements']) {
      final old = frozen['$device/reading-$kind.json']['records'] as Map;
      final now = db.getReadingDataRecords(kind)['records'] as Map;
      expect(now.keys.single, old.keys.single);
      expect(ThoughtVersions.fromJson(now.values.single).visible,
          ThoughtVersions.fromJson(old.values.single).visible);
    }
    expect(db.getAiHistoryBundle()['conversations'], isEmpty);
    expect((await run()).errors.join(), contains('Destination'));
  });
  test(
      'local database and loose transcript attach by book ID, image content verified',
      () async {
    for (final part in ZipDecoder()
        .decodeBytes(file('AnxReader-Backup.zip').readAsBytesSync())) {
      if (part.isFile) write('docs/${part.name}', part.content);
    }
    final row = frozen['docs/ai_history.json'].single;
    final bytes = utf8.encode('synthetic image');
    final img = 'img_${sha256.convert(bytes).toString().substring(0, 16)}.jpg';
    row['messages'].add({
      'type': 'human',
      'content': {'type': 'image', 'data': 'anx-img-cache://$img'}
    });
    write('docs/ai_history.json', [row]);
    write('docs/ai_history_images/$img', utf8.encode('wrong'));
    expect((await run(source: 'docs')).errors, contains('ai_history.json'));
    expect(db.latestSeq, 0);
    write('docs/ai_history_images/$img', bytes);
    final result = await run(source: 'docs');
    expect(result.embeddedImages, 1);
    final restored = db.getAiHistoryBundle()['conversations'].single;
    expect(restored['bookKey'], key);
    expect(restored.containsKey('bookId'), false);
    expect(restored['messages'].last['content']['data'], base64Encode(bytes));
  });
  test(
      'two peers retain concurrent branches, clear exact versions, preserve retired records as read only',
      () async {
    final chat = frozen['$device/ai_history.json']['conversations'].single;
    final clear = <String, dynamic>{...chat, 'id': 'clear', 'pinned': false};
    final gone = {...chat, 'id': 'gone'};
    file('$device/manifest.json').deleteSync();
    write('$device/ai_history.json', {
      'conversations': [chat, clear, gone],
      'deletedMessages': {
        'gone': ['seenA']
      }
    });
    const b = 'anx/sync_v2/devices/B';
    const c = 'anx/sync_v2/devices/C';
    for (final peer in [b, c]) {
      final last = peer.substring(peer.length - 1);
      write('$peer/ai_history.json', {
        'conversations': [
          {
            ...chat,
            'messages': [
              ...chat['messages'],
              {'type': 'ai', 'content': last}
            ],
            'evidence': {
              '2': {'source': last}
            }
          }
        ],
        'tombstones': {'gone': 10},
        'deletedMessages': {
          'gone': ['seenB']
        },
        'ordinaryClears': {
          'clear': [ConversationCodec.cleanupVersion(clear)]
        }
      });
      final id =
          (frozen['$device/reading-roles.json']['records'] as Map).keys.single;
      final rev = ThoughtVersions.initial(
          HlcTimestamp(wallTimeMs: 100, counter: 1, nodeId: last),
          jsonEncode({'name': 'test', 'body': last})).toJson();
      for (final kind in ['roles', 'book_methods', 'topics', 'book_memories']) {
        write('$peer/reading-$kind.json', {
          'version': 1,
          'kind': kind,
          'records': {id: rev}
        });
      }
      write('$peer/preferences-reading.json', {
        'version': 1,
        'device': last,
        'name': last,
        'generation': '',
        'entries': {'useBookStyles': rev, 'apiKey': rev}
      });
      write('$peer/preferences-credentials.json', {'secret': 'never-send'});
    }
    final result = await run();
    expect(result.applied, isTrue, reason: result.errors.toString());
    final doc = db.getAiHistoryBundle();
    expect(doc['tombstones'], {'gone': 10});
    expect(doc['deletedMessages']['gone'], ['seenA', 'seenB']);
    final row = doc['conversations'].single;
    expect(row['messages'], hasLength(4));
    expect(row['messageParents']['3'], 1);
    for (final i in [2, 3]) {
      expect(row['evidence']['$i']['source'], row['messages'][i]['content']);
    }
    expect(result.clearedChats, 1);
    for (final kind in ['roles', 'book_methods', 'book_memories', 'topics']) {
      final data = db.getReadingDataRecords(kind)['records'] as Map;
      expect(data.keys.single, isNot('records'));
      expect(ThoughtVersions.fromJson(data.values.single).heads,
          hasLength(kind == 'roles' ? 3 : 2));
    }
    expect(db.getPreferenceGroup('group_credentials'), isNull);
    final entries =
        db.getPreferenceGroup('group_reading')!['payload']['entries'] as Map;
    expect(entries.keys, ['useBookStyles']);
    expect(ThoughtVersions.fromJson(entries.values.single).heads, hasLength(2));
  });
  test(
      'bad optional row or missing archive blocks the write, interrupted SQL is retryable',
      () async {
    write('$device/reading-skills.json', {
      'version': 1,
      'kind': 'skills',
      'records': {'bad': {}}
    });
    write('anx/sync_v2/devices/retired.json', {
      'version': 1,
      'devices': {'A': frozen['$device/manifest.json']}
    });
    expect((await run()).errors.join(), contains('retired.json'));
    file('anx/sync_v2/devices/retired.json').deleteSync();
    expect((await run()).errors.join(), contains('skills.json / bad'));
    expect(db.latestSeq, 0);
    write('$device/reading-skills.json', frozen['$device/reading-skills.json']);
    db.db.execute(
        "CREATE TRIGGER interrupt BEFORE INSERT ON ai_sessions BEGIN SELECT RAISE(ABORT,'interrupted'); END");
    await expectLater(run(), throwsA(isA<SqliteException>()));
    expect(db.latestSeq, 0);
    expect(db.listBooks(), isEmpty);
    db.db.execute('DROP TRIGGER interrupt');
    expect((await run()).applied, true);
  });
  test(
      'changed preview, wrong file, and damaged manifest never attach stale data',
      () async {
    final preview = await run(dry: true);
    write('$device/ai_history.json', {'conversations': []});
    expect((await run()).errors, contains('A/ai_history.json'));
    write('$device/ai_history.json', frozen['$device/ai_history.json']);
    write('anx/data/file/test.epub', utf8.encode('different edition'));
    expect((await run()).errors.join(), contains('Original does not match'));
    write('anx/data/file/test.epub',
        base64Decode(frozen['anx/data/file/test.epub']));
    write('anx/data/font/added.ttf', [1, 2]);
    expect((await run(expected: preview.fingerprint)).errors.join(),
        contains('Preview again'));
    expect(db.latestSeq, 0);
  });

  test('unsafe ZIP and unflushed databases cannot introduce partial records',
      () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string('../escape.txt', 'blocked'));
    write('invalid.zip', ZipEncoder().encode(archive));
    await expectLater(run(source: 'invalid.zip'), throwsFormatException);
    final backup = ZipDecoder()
        .decodeBytes(file('AnxReader-Backup.zip').readAsBytesSync());
    write('local/app_database.db',
        backup.findFile('databases/app_database.db')!.content);
    write('local/app_database.db-wal', [1, 2]);
    final before = snapshot();
    final report = await run(source: 'local');
    expect(report.errors.join(), contains('pending writes'));
    expect(snapshot(), before);
    expect(db.latestSeq, 0);
  });
  test('a busy writer and damaged leftover file do not poison a retry',
      () async {
    final other = sqlite3.open(db.dbPath);
    db.db.execute('PRAGMA busy_timeout=1');
    other.execute('BEGIN IMMEDIATE');
    try {
      await expectLater(run().timeout(const Duration(seconds: 5)),
          throwsA(isA<SqliteException>()));
    } finally {
      other.execute('ROLLBACK');
      other.dispose();
    }
    expect(db.latestSeq, 0);
    final orphan = Directory(importer.blobStore.blobsRoot)
        .listSync(recursive: true)
        .whereType<File>()
        .single;
    orphan.writeAsStringSync('bad');
    final retry = await run().timeout(const Duration(seconds: 5));
    expect(retry.applied, isTrue);
    expect(sha256.convert(orphan.readAsBytesSync()).toString(),
        db.getBook(key)!.fileSha256);
  });
  test(
      'TXT-only legacy edition keeps its original and readable copy through recovery',
      () async {
    final path = file('text/database7.db')..parent.createSync(recursive: true);
    final old = sqlite3.open(path.path);
    old.execute(
        'CREATE TABLE tb_books (id INTEGER, file_path TEXT, title TEXT, author TEXT, description TEXT, cover_path TEXT)');
    old.execute('INSERT INTO tb_books VALUES (1, ?, ?, ?, NULL, ?)',
        [r'C:\old\File\卷.TXT', '卷', '甲', 'missing.jpg']);
    old.dispose();
    write('text/file/卷.TXT', utf8.encode('   '));
    expect((await run(source: 'text', dry: true)).errors.join(),
        contains('Unreadable TXT'));
    final bytes = utf8.encode('第一章 测试\nCloud original');
    final digest = md5.convert(bytes).toString();
    write('text/file/卷.TXT', bytes);
    final before = snapshot();
    final preview = await run(source: 'text', dry: true);
    expect(preview.errors, isEmpty);
    expect(preview.missingCoverFiles, hasLength(1));
    expect(preview.warnings.join(), contains('TXT'));
    expect(db.listBooks(), isEmpty);
    final applied = await run(source: 'text', expected: preview.fingerprint);
    expect(applied.applied, isTrue, reason: applied.errors.toString());
    expect(snapshot(), before);
    final backup = p.join(root.path, 'backup');
    final dest = p.join(root.path, 'restored');
    await LibraryBackup.create(db, backup);
    await LibraryBackup.restore(backup, dest);
    final restored = CloudDatabase.open(dest);
    try {
      final item = restored.listBooks().single;
      expect(item.record.bookKey, 'md5:$digest');
      expect(item.record.filePath, endsWith('.epub'));
      final source = restored.db.select('SELECT * FROM book_sources').single;
      expect(source['book_key'], item.record.bookKey);
      expect(source['filename'], '卷.TXT');
      expect(source['sha256'], sha256.convert(bytes).toString());
      final copy = File(BlobStore(dest).absolutePath(
          restored.getBlobBySha256(item.fileSha256!)!['rel_path'] as String));
      expect(matchesTextSource(copy, digest), isTrue);
    } finally {
      restored.close();
    }
  });

  test(
      'reused path keeps the tombstone detached but still rejects mismatched live books',
      () async {
    final raw = frozen['$device/state.json'] as Map;
    const previous = '00000000000000000000000000000000';
    raw['books']['md5:$previous'] = {
      ...raw['books'][key] as Map,
      'bookKey': 'md5:$previous',
      'fileMd5': previous,
      'isDeleted': true
    };
    write('$device/state.json', raw);
    // Mismatched manifests must not be accepted, even when the data decodes.
    expect((await run(dry: true)).errors, contains('A/state.json'));
    final manifest = frozen['$device/manifest.json'];
    manifest['stateHash'] =
        DeviceStateSnapshot.fromJson(raw.cast<String, dynamic>())
            .computeSemanticHash();
    write('$device/manifest.json', manifest);
    final result = await run();
    expect(result.errors, isEmpty);
    expect(result.warnings.join(), contains('reused original'));
    expect(db.getBook('md5:$previous')!.record.isDeleted, true);
    expect(db.getBook('md5:$previous')!.fileSha256, isNull);
    expect(db.getBook(key)!.fileSha256, isNotEmpty);
    expect(result.bookBlobsIngested, 1);
  });

  test('missing chat image keeps the text and emits an attachment notice',
      () async {
    final chat = frozen['$device/ai_history.json'];
    chat['conversations'][0]['messages'][0]['content'] = {
      'type': 'multi_modal',
      'parts': [
        {'type': 'text', 'content': 'still there'},
        {'type': 'image', 'data': 'anx-img-cache://img_abcdef0123456789.jpg'}
      ]
    };
    file('$device/manifest.json').deleteSync();
    write('$device/ai_history.json', chat);
    final result = await run();
    expect(result.errors, isEmpty);
    expect(result.warnings.join(), contains('Missing chat images: 1'));
    final row = db.getAiHistoryBundle()['conversations'].single;
    final web = ConversationCodec.web(row, 1);
    expect(web['messages'][0]['content'], 'still there');
    expect(web['messages'][0]['missingImage'], isTrue);
  });

  test(
      'the cloud preserves metadata-only CBZ entries in verified backups, never silent missing originals',
      () async {
    final state = frozen['$device/state.json'] as Map;
    final bytes = ZipEncoder()
        .encode(Archive()..addFile(ArchiveFile.string('01.jpg', 'data')));
    final digest = md5.convert(bytes).toString();
    final comic = 'md5:$digest';
    state['books'][comic] = {
      ...state['books'][key] as Map,
      'bookKey': comic,
      'fileMd5': digest,
      'filePath': 'file/test.cbz',
      'lastReadPosition': 'page:4'
    };
    file('$device/manifest.json').deleteSync();
    write('$device/state.json', state);
    final result = await run();
    expect(result.errors, isEmpty);
    expect(result.missingBookFiles, hasLength(1));
    expect(db.getBook(comic)!.fileSha256, isNull);
    final backup = p.join(root.path, 'backup');
    final restored = p.join(root.path, 'restored');
    await LibraryBackup.create(db, backup);
    await LibraryBackup.restore(backup, restored);
    final restore = CloudDatabase.open(restored);
    try {
      expect(restore.getBook(comic)!.record.lastReadPosition, 'page:4');
      expect(restore.getBook(comic)!.fileSha256, isNull);
      final blob = await BlobStore(restored).putBytes(Uint8List.fromList(bytes),
          kind: 'book', originalFileName: 'a.cbz');
      await restore.writeTxn(() {
        restore.registerBlob(blob);
        restore.bindBookBlobInTxn(
            bookKey: comic, kind: 'book', blob: blob, sourceDevice: 'a');
      });
      expect(restore.getBook(comic)!.fileSha256, blob.sha256);
      expect(restore.getMeta('catalogue_only'), '{}');
      restore.db.execute(
          'UPDATE books SET file_sha256 = NULL WHERE book_key=?', [comic]);
      await expectLater(
          LibraryBackup.create(restore, p.join(root.path, 'broken')),
          throwsFormatException);
    } finally {
      restore.close();
    }
    final manifest = File(p.join(backup, 'manifest.json'));
    final data = jsonDecode(manifest.readAsStringSync());
    expect(data['catalogueOnly'], {comic: digest});
    data.remove('catalogueOnly');
    manifest.writeAsStringSync(jsonEncode(data));
    await expectLater(
        LibraryBackup.restore(backup, p.join(root.path, 'tampered')),
        throwsFormatException);
  });
}
