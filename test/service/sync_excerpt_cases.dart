part of 'sync_v2_and_font_fix_test.dart';

typedef _ExcerptPeer = ({Database db, SyncMetaStore meta});

void _excerptCases(
    Directory Function() root, _FakeSyncV2WebdavClient Function() webdav) {
  const first = '4079f58c-30c3-493e-823b-f138912fc6b2';
  const second = 'c63f5c2c-dd73-4c75-9daa-088e2c1197fa';
  const body = '我同意';
  const draft = '手写批注 📖';
  const cfi = 'epubcfi(/6/2!/4/2:5)';
  const whereNote = "type='highlight' AND book_id IN "
      "(SELECT id FROM tb_books WHERE file_md5='original')";
  final reference = jsonEncode({
    'v': 1,
    'bookKey': 'md5:other',
    'bookTitle': '同名书',
    'chapter': '二',
    'cfi': 'epubcfi(/6/4!/4/2:2)',
    'content': '另一处原文',
  });
  late _ExcerptPeer a, b;
  late _FakeSyncV2WebdavClient server;

  Future<_ExcerptPeer> peer(String name, {Database? library}) async {
    final db = library ?? await _openTempAnxDb(p.join(root().path, '$name.db'));
    if (library == null) addTearDown(db.close);
    // SQLite seeds each default group with datetime('now'). Pin that unrelated
    // metadata so crossing a second cannot trigger a spurious state upload.
    await db.update(
        'tb_groups',
        {
          'create_time': '2026-01-01T10:00:00',
          'update_time': '2026-01-01T10:00:00',
        },
        where: 'id=0');
    final meta =
        SyncMetaStore(dbPathOverride: p.join(root().path, '$name-meta.db'));
    addTearDown(meta.close);
    return (db: db, meta: meta);
  }

  Future<SyncV2RunResult> run(_ExcerptPeer device,
      {_FakeSyncV2WebdavClient? client,
      bool bridge = false,
      bool fail = false}) async {
    final result = await SyncV2Engine(metaStore: device.meta).runMetadataSync(
      client: client ?? server,
      localDb: device.db,
      options: SyncV2Options(
          enableCalibreBridge: bridge,
          forceCalibreRead: bridge,
          computeMissingMd5: false),
    );
    expect(result.success, !fail, reason: result.errorMessage);
    return result;
  }

  Future<Map<String, Object?>> note(_ExcerptPeer device) async =>
      (await device.db.query('tb_notes', where: whereNote)).single;

  Future<void> update(_ExcerptPeer device, Map<String, Object?> values) async {
    expect(await device.db.update('tb_notes', values, where: whereNote), 1);
  }

  Future<void> append(_ExcerptPeer device, String id,
      {String label = '我'}) async {
    final row = await note(device);
    final saved = NoteExcerpts.append(
        row['reader_note'] as String, row['excerpt_sources_json'] as String?,
        postId: id, body: body, label: label);
    await update(device, {
      'reader_note': saved.text,
      'excerpt_sources_json': saved.sourcesJson,
    });
  }

  Future<String> verify(_ExcerptPeer device, List<String> ids) async {
    final row = await note(device);
    final text = row['reader_note'] as String;
    final sources = row['excerpt_sources_json'] as String?;
    expect(text, startsWith(draft));
    expect(draft.allMatches(text), hasLength(1));
    expect(body.allMatches(text), hasLength(ids.length));
    expect(jsonDecode(sources ?? '[]'), hasLength(ids.length));
    expect(NoteExcerpts.validated(text, sources), sources);
    if (sources != null) expect(sources, isNot(contains(body)));
    for (final id in [first, second]) {
      expect(NoteExcerpts.contains(sources, id, body), ids.contains(id));
    }
    expect(row['reference_json'], reference);
    expect(await ThoughtConflicts.list(device.db), isEmpty);
    final other = (await device.db.query('tb_notes',
            where: "type='highlight' AND book_id IN "
                "(SELECT id FROM tb_books WHERE file_md5='other')"))
        .single;
    expect(other['reader_note'], draft);
    expect(other['excerpt_sources_json'], isNull);
    return text;
  }

  Future<void> seed(Database db, String edition) async {
    final book = await _insertBookRow(db,
        title: '同名书', filePath: 'file/$edition.epub', md5: edition);
    for (final type in [
      'highlight',
      if (edition == 'original') ...[
        'thought:v1:user:$first',
        'thought:v1:user:$second'
      ],
    ]) {
      await db.insert('tb_notes', {
        'book_id': book,
        'content': '同一段原文',
        'cfi': cfi,
        'chapter': '一',
        'type': type,
        'color': '408675',
        'reader_note': type == 'highlight' ? draft : body,
        if (edition == 'original' && type == 'highlight')
          'reference_json': reference,
        'create_time': '2026-01-01T10:00:00',
        'update_time': '2026-01-01T10:00:00',
      });
    }
  }

  setUp(() async {
    server = webdav();
    // Open a populated 2.0.10 database through the app's in-place v7 migration.
    final dir = Directory(p.join(documentPath, 'databases'))
      ..createSync(recursive: true);
    final old = await _openTempAnxDb(p.join(dir.path, 'app_database.db'));
    try {
      await old.execute('ALTER TABLE tb_notes ADD COLUMN reference_json TEXT');
      await seed(old, 'original');
    } finally {
      await old.close();
    }
    a = await peer('a', library: await DBHelper().initDB());
    b = await peer('b');
    await seed(b.db, 'other');
    expect(await a.db.getVersion(), 7);
    expect(await note(a), contains('excerpt_sources_json'));
    // The second library already has the same title, CFI and text in another edition.
    for (final device in [a, b, a, b]) {
      await run(device);
    }
    for (final field in ['id', 'book_id']) {
      expect((await note(a))[field], isNot((await note(b))[field]));
    }
    for (final device in [a, b]) {
      expect(
          (await device.meta.loadRemoteDevices()).values.single.cachedStateJson,
          isNotNull);
      await verify(device, []);
    }
  });

  // Give each device the same pre-merge snapshots so it must compute its own
  // result, including when a later replay encounters both merged revisions.
  Future<void> copyDevice(_ExcerptPeer device, _FakeSyncV2WebdavClient from,
      _FakeSyncV2WebdavClient to) async {
    final path =
        'anx/sync_v2/devices/${await device.meta.getOrCreateDeviceId()}';
    for (final name in ['state.json', 'manifest.json']) {
      await to.writeBytes(
          '$path/$name', (await from.readBytes('$path/$name'))!);
    }
  }

  final key = SyncKeyBuilder.noteKey(
      bookKey: 'md5:original', type: 'highlight', cfi: cfi);

  Future<Map<String, dynamic>> uploadedState(_ExcerptPeer device) async {
    final id = await device.meta.getOrCreateDeviceId();
    final bytes =
        (await server.readBytes('anx/sync_v2/devices/$id/state.json'))!;
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadedNote(_ExcerptPeer device) async =>
      (await uploadedState(device))['notes'][key] as Map<String, dynamic>;

  for (final samePost in [false, true]) {
    test(samePost ? 'same post in two languages' : 'same text from two posts',
        () async {
      final split = _FakeSyncV2WebdavClient();
      await copyDevice(a, server, split);
      await append(a, first);
      await append(b, samePost ? first : second, label: samePost ? 'Me' : '我');
      await update(b, {'color': '0011FF'});
      await run(a);
      await run(b, client: split);
      await copyDevice(b, split, server);
      await copyDevice(a, server, split);
      await run(a);
      await run(b, client: split);
      final ids = [first, if (!samePost) second];
      final merged = await verify(a, ids);
      expect(await verify(b, ids), merged);
      expect((await note(a))['color'], '0011FF');
      await copyDevice(b, split, server);
      for (final device in [a, b]) {
        final wire = await uploadedNote(device);
        expect(wire['readerNote'], merged);
        expect(wire['excerptSources'], isNotNull);
        expect(SyncNoteRecord.fromJson(wire).excerptSourcesJson,
            (await note(device))['excerpt_sources_json']);
        // 2.0.10 reads heads as String? and uses the primary version as text.
        final heads = wire['thoughtVersions']['heads'] as Map;
        expect(heads.values, everyElement(isA<String?>()));
        expect(heads[wire['readerNoteHlc']], merged);
        expect(
            SyncNoteRecord.fromJson(wire..remove('excerptSources'))
                .history
                .visible,
            merged);
      }

      await b.db.close();
      await b.meta.close();
      b = await peer('b');
      final c = await peer('late');
      for (final device in [c, b, a, c]) {
        await run(device);
        expect(await verify(device, ids), merged);
      }
      for (final device in [a, b, c]) {
        expect((await run(device)).remoteStateUploaded, isFalse);
        expect(await verify(device, ids), merged);
      }
    });
  }

  test('offline retry publishes both posts, independently of the discussion',
      () async {
    await append(a, second);
    server.offline = true;
    final offline = await run(a, fail: true);
    expect(offline.errorMessage, contains('Offline'));
    server.offline = false;
    server.failNextManifestWrite = true;
    expect((await run(a, fail: true)).errorMessage,
        contains('Interrupted manifest upload'));
    await run(b);
    await verify(b, []);
    await a.meta.close();
    expect((await run(a)).remoteStateUploaded, isFalse);
    await run(b);
    await verify(b, [second]);
    await append(b, first, label: 'Me');
    await run(b);
    await run(a);
    final merged = await verify(a, [first, second]);
    expect(await a.db.delete('tb_notes', where: "type LIKE 'thought:%'"), 2);
    for (final device in [a, b, a]) {
      await run(device);
      expect(await device.db.query('tb_notes', where: "type LIKE 'thought:%'"),
          isEmpty);
      expect(await verify(device, [first, second]), merged);
    }
    await b.db.delete('tb_notes', where: whereNote);
    final c = await peer('late');
    for (final device in [b, a, c, b, a]) {
      await run(device);
      expect(await device.db.query('tb_notes', where: whereNote), isEmpty);
      expect(await ThoughtConflicts.list(device.db), isEmpty);
      expect((await uploadedNote(device))['excerptSources'], isNull);
    }
  });

  test(
      'source-only change during remote apply survives retry and cache invalidation',
      () async {
    final saved =
        NoteExcerpts.append(draft, null, postId: first, body: body, label: '我');
    await update(a, {'reader_note': saved.text});
    await run(a);
    await run(b);
    await update(b, {'color': '0000FF'});
    await run(b);
    server.afterLocalRead =
        () => update(a, {'excerpt_sources_json': saved.sourcesJson});
    final interrupted = await run(a, fail: true);
    expect(interrupted.errorMessage, contains('ThoughtChangedDuringSync'));
    expect((await note(a))['excerpt_sources_json'], saved.sourcesJson);
    expect((await run(a)).remoteStateUploaded, isTrue);
    await run(b);
    for (final device in [a, b]) {
      expect(await verify(device, [first]), saved.text);
      expect((await note(device))['color'], '0000FF');
    }
    expect((await run(a)).remoteStateUploaded, isFalse);
    expect((await run(b)).remoteStateUploaded, isFalse);
    final other = NoteExcerpts.append(draft, null,
        postId: second, body: body, label: '我');
    expect(other.text, saved.text);
    await update(b, {'excerpt_sources_json': other.sourcesJson});
    expect((await run(b)).remoteStateUploaded, isTrue);
    final state = await uploadedState(b);
    final hash = DeviceStateSnapshot.fromJson(state).computeSemanticHash();
    state['notes'][key].remove('excerptSources');
    expect(
        DeviceStateSnapshot.fromJson(state).computeSemanticHash(), isNot(hash));
    expect((await run(a)).notesMerged, 1);
    expect(await verify(a, [second]), saved.text);
  });

  test(
      'different handwritten edits need review and keep only the chosen sources',
      () async {
    await update(a, {'reader_note': '$draft A'});
    await update(b, {'reader_note': '$draft B'});
    await append(a, first);
    await append(b, second);
    final keep = (await note(a))['reader_note'] as String;
    final alternative = (await note(b))['reader_note'] as String;
    for (final device in [a, b, a]) {
      await run(device);
    }
    for (final device in [a, b]) {
      final conflict = (await ThoughtConflicts.list(device.db)).single;
      expect(
          conflict.versions.heads.values, unorderedEquals([keep, alternative]));
    }
    final conflict = (await ThoughtConflicts.list(b.db)).single;
    await ThoughtConflicts.resolve(b.db, conflict, keep);
    for (final device in [b, a, b]) {
      await run(device);
      expect(await verify(device, [first]), keep);
    }
  });

  test('keep all isolates same-text sources after manual edits', () async {
    for (final (device, id) in [(a, first), (b, second)]) {
      await append(device, id);
      final row = await note(device);
      final old = row['reader_note'] as String;
      final edited = '补写一行\n$old';
      await update(device, {
        'reader_note': edited,
        'excerpt_sources_json': NoteExcerpts.reanchor(
            old, row['excerpt_sources_json'] as String?, edited),
      });
    }
    await run(a);
    await run(b);
    final conflict = (await ThoughtConflicts.list(b.db)).single;
    final versions = conflict.versions;
    final text = versions.heads.values.toSet().single!;
    final selected = versions.ordered.singleWhere(
        (stamp) => NoteExcerpts.contains(versions.sources[stamp], first, body));
    await ThoughtConflicts.resolve(b.db, conflict, text,
        revision: selected, keepAll: true);
    final c = await peer('late');
    for (final device in [b, a, c, b]) {
      await run(device);
      expect(await ThoughtConflicts.list(device.db), isEmpty);
      final copies = await device.db
          .query('tb_notes', where: 'reader_note=?', whereArgs: [text]);
      expect(copies, hasLength(2));
      for (final row in copies) {
        final sources = row['excerpt_sources_json'] as String;
        expect(jsonDecode(sources), hasLength(1));
        expect(NoteExcerpts.contains(sources, first, body),
            row['type'] == 'highlight');
        expect(NoteExcerpts.contains(sources, second, body),
            row['type'] != 'highlight');
      }
    }
  });

  test(
      'legacy relay preserves a verified revision but cannot claim rewritten text',
      () async {
    await append(a, first);
    await append(a, second);
    await run(a);
    await run(b);
    final text = await verify(b, [first, second]);

    // Re-serialize B's known 2.0.10 fields with the optional sibling omitted.
    // Send it through the ordinary state fetch, bypassing the cached manifest.
    Future<void> legacyWrite() async {
      await run(b);
      final raw = await uploadedState(b);
      for (final record in (raw['notes'] as Map).values) {
        record.remove('excerptSources');
      }
      final path = 'anx/sync_v2/devices/${await b.meta.getOrCreateDeviceId()}';
      await server.writeBytes(
          '$path/state.json', Uint8List.fromList(utf8.encode(jsonEncode(raw))));
      await server.remove('$path/manifest.json');
      await run(a);
    }

    await update(b, {'color': 'FF0044'});
    await legacyWrite();
    expect((await note(a))['color'], 'FF0044');
    expect(await verify(a, [first, second]), text);
    await update(b, {'reader_note': '旧端重写了批注', 'excerpt_sources_json': null});
    await legacyWrite();
    final rewritten = await note(a);
    expect(rewritten['reader_note'], '旧端重写了批注');
    expect(rewritten['excerpt_sources_json'], isNull);
    expect(await ThoughtConflicts.list(a.db), isEmpty);
  });

  group('Calibre', () {
    final path = CalibreDbBridge.remoteDbPath;
    final otherReference = reference.replaceFirst('另一处原文', '新的引用');

    Future<void> mirror(Future<void> Function(Database) operation,
        {bool writeBack = true}) async {
      final file = File(p.join(root().path, 'mirror.db'));
      await file.writeAsBytes((await server.readBytes(path))!);
      final db = await _openTempAnxDb(file.path);
      try {
        await operation(db);
      } finally {
        await db.close();
      }
      if (writeBack) await server.writeBytes(path, await file.readAsBytes());
    }

    Future<Map<String, Object?>> onServer() async {
      late final Map<String, Object?> row;
      await mirror((db) async {
        row = (await db.query('tb_notes', where: whereNote)).single;
      }, writeBack: false);
      return row;
    }

    Future<void> edit(Map<String, Object?> changes) => mirror((db) async {
          expect(await db.update('tb_notes', changes, where: whereNote), 1);
        });

    setUp(() async {
      await append(a, second);
      expect((await run(a, bridge: true)).calibreBridgePushed, isTrue);
      await run(b);
      await verify(b, [second]);
      expect(path, 'anx/database7.db');
    });

    for (final legacy in [false, true]) {
      test('style-only edits preserve both sources, legacy=$legacy', () async {
        await mirror((db) async {
          if (legacy) {
            for (final column in ['reference_json', 'excerpt_sources_json']) {
              await db.execute('ALTER TABLE tb_notes DROP COLUMN $column');
            }
          }
          await db.update('tb_notes', {'color': '2288FF'}, where: whereNote);
        });
        expect((await run(a, bridge: true)).calibreBridgeImported, 1);
        await run(b);
        for (final device in [a, b]) {
          expect((await note(device))['color'], '2288FF');
          await verify(device, [second]);
        }
        final row = await onServer();
        expect(row['reference_json'], reference);
        expect(row['excerpt_sources_json'],
            (await note(b))['excerpt_sources_json']);
      });
    }

    test('a legacy projection with no local baseline keeps native sources',
        () async {
      await a.meta.setKv('calibre_bridge_base_raw_json', null);
      await mirror((db) async {
        for (final column in ['progress', 'note_details']) {
          await db.execute('ALTER TABLE anx_v2_projection DROP COLUMN $column');
        }
        for (final column in ['reference_json', 'excerpt_sources_json']) {
          await db.execute('ALTER TABLE tb_notes DROP COLUMN $column');
        }
        await db.update('tb_notes', {'color': '0033FF'}, where: whereNote);
      });
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        expect((await note(device))['color'], '0033FF');
        await verify(device, [second]);
      }
    });

    test('external additions carry both sources on import and first contact',
        () async {
      const where = "cfi='external-only'";
      final source = await onServer();
      await mirror((db) async {
        await db.insert(
            'tb_notes', {...source, 'cfi': 'external-only'}..remove('id'));
      });
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        final row = (await device.db.query('tb_notes', where: where)).single;
        expect(row['reference_json'], reference);
        expect(row['excerpt_sources_json'], source['excerpt_sources_json']);
      }
      // A standalone v7 database has no projection or device snapshots.
      final standalone = _FakeSyncV2WebdavClient();
      await mirror((db) => db.execute('DROP TABLE anx_v2_projection'));
      await standalone.writeBytes(path, (await server.readBytes(path))!);
      final meta =
          SyncMetaStore(dbPathOverride: p.join(root().path, 'initial.db'));
      addTearDown(meta.close);
      final pull = await CalibreDbBridge.pullExternalDelta(
          client: standalone, metaStore: meta, clock: await meta.loadClock());
      final fresh = pull.deltaSnapshot!.notes.values
          .singleWhere((n) => n.cfi == 'external-only');
      expect(fresh.referenceJson, reference);
      expect(fresh.excerptSourcesJson, source['excerpt_sources_json']);
    });

    test('same-text source and reference changes round-trip independently',
        () async {
      final firstSource = NoteExcerpts.append(draft, null,
          postId: first, body: body, label: '我');
      expect(firstSource.text, (await note(a))['reader_note']);
      await edit({'excerpt_sources_json': firstSource.sourcesJson});
      expect((await run(a, bridge: true)).calibreBridgeImported, 1);
      await run(b);
      await verify(b, [first]);

      await edit({'reference_json': otherReference});
      await run(a, bridge: true);
      await run(b);
      expect((await note(b))['reference_json'], otherReference);
      expect((await note(b))['excerpt_sources_json'], firstSource.sourcesJson);
      await edit({'reference_json': null, 'excerpt_sources_json': null});
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        final row = await note(device);
        expect(row['reader_note'], firstSource.text);
        expect(row['reference_json'], isNull);
        expect(row['excerpt_sources_json'], isNull);
        expect(await ThoughtConflicts.list(device.db), isEmpty);
      }

      await update(b, {'reference_json': reference});
      await run(b);
      expect((await run(a, bridge: true)).calibreBridgePushed, isTrue);
      expect((await onServer())['reference_json'], reference);
      await update(b, {'excerpt_sources_json': firstSource.sourcesJson});
      await run(b);
      expect((await run(a, bridge: true)).calibreBridgePushed, isTrue);
      expect(
          (await onServer())['excerpt_sources_json'], firstSource.sourcesJson);
      expect((await run(a, bridge: true)).calibreBridgeImported, 0);
    });

    test(
        'external rewrite, clear and deletion supersede only the mirrored revision',
        () async {
      for (final text in ['外部重写的批注', '', '再次写入']) {
        await edit({'reader_note': text});
        await run(a, bridge: true);
        await run(b);
        for (final device in [a, b]) {
          final row = await note(device);
          expect(row['reader_note'], text);
          expect(row['excerpt_sources_json'], isNull);
          expect(row['reference_json'], reference);
          expect(await ThoughtConflicts.list(device.db), isEmpty);
        }
        expect((await onServer())['excerpt_sources_json'], isNull);
      }
      await mirror((db) async {
        expect(await db.delete('tb_notes', where: whereNote), 1);
      });
      for (final device in [a, b, a, b]) {
        await run(device, bridge: device == a);
        expect(await device.db.query('tb_notes', where: whereNote), isEmpty);
        expect(await ThoughtConflicts.list(device.db), isEmpty);
      }
    });

    test('an external editor sees the other device’s newer projection',
        () async {
      final originalDir = documentPath;
      final secondDir = p.join(root().path, 'device-b');
      final bLibrary = p.join(secondDir, 'databases', 'app_database.db');
      Directory(p.dirname(bLibrary)).createSync(recursive: true);
      final cached = File(b.db.path);
      await b.db.close();
      await cached.copy(bLibrary);
      Future<void> switchTo({required bool firstDevice}) async {
        await DBHelper.close();
        documentPath = firstDevice ? originalDir : secondDir;
        testDocumentsPathOverride = documentPath;
        final db = await DBHelper().initDB();
        if (firstDevice) {
          a = (db: db, meta: a.meta);
        } else {
          b = (db: db, meta: b.meta);
        }
      }

      await switchTo(firstDevice: false);
      await run(b, bridge: true);
      await switchTo(firstDevice: true);
      await update(a, {'reader_note': '甲端新稿', 'excerpt_sources_json': null});
      await run(a, bridge: true);
      expect((await onServer())['reader_note'], '甲端新稿');
      await edit({'reader_note': '顺着甲端新稿改写'});
      for (final firstDevice in [false, true, false]) {
        await switchTo(firstDevice: firstDevice);
        final current = firstDevice ? a : b;
        await run(current, bridge: true);
        expect((await note(current))['reader_note'], '顺着甲端新稿改写');
        expect(await ThoughtConflicts.list(current.db), isEmpty);
      }
    });

    test(
        'a duplicated excerpt left by a legacy editor cannot identify the original post',
        () async {
      final original = (await onServer())['reader_note'] as String;
      final duplicated = '$original\n\n[我] $body';
      await edit({'reader_note': duplicated});
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        final row = await note(device);
        expect(row['reader_note'], duplicated);
        expect(row['excerpt_sources_json'], isNull);
        expect(row['reference_json'], reference);
        expect(await ThoughtConflicts.list(device.db), isEmpty);
      }
    });

    test(
        'deletion on a verified projection survives a reset of the bridge cache',
        () async {
      await a.meta.setKv('calibre_bridge_base_raw_json', null);
      await mirror((db) async {
        expect(await db.delete('tb_notes', where: whereNote), 1);
      });
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        expect(await device.db.query('tb_notes', where: whereNote), isEmpty);
        expect(await ThoughtConflicts.list(device.db), isEmpty);
      }
    });

    test('concurrent native and external rewrites keep both versions',
        () async {
      await update(a, {'reader_note': '本机离线改写', 'excerpt_sources_json': null});
      await edit({'reader_note': '外部改写'});
      await run(a, bridge: true);
      await run(b);
      for (final device in [a, b]) {
        final conflict = (await ThoughtConflicts.list(device.db)).single;
        expect(conflict.versions.heads.values,
            unorderedEquals(['本机离线改写', '外部改写']));
        expect(conflict.versions.sources, isEmpty);
      }
    });

    test(
        'interrupted projection retries after restart without duplicating text',
        () async {
      await edit({'reader_note': '外部批注'});
      await update(a, {'reference_json': otherReference});
      server.failWrites.add(path);
      final interrupted = await run(a, bridge: true, fail: true);
      expect(interrupted.report.failedModules, {SyncV2Module.calibre});
      expect((await onServer())['reference_json'], reference);
      server.failWrites.clear();
      await a.meta.close();
      final retried = await run(a, bridge: true);
      expect(retried.calibreBridgePushed, isTrue);
      expect(retried.remoteStateUploaded, isFalse);
      final row = await onServer();
      expect(row['reference_json'], otherReference);
      expect(row['reader_note'], '外部批注');
      expect(row['excerpt_sources_json'], isNull);
      await run(b);
      for (final device in [a, b]) {
        expect((await note(device))['reader_note'], '外部批注');
        expect(await ThoughtConflicts.list(device.db), isEmpty);
        expect((await run(device, bridge: device == a)).remoteStateUploaded,
            isFalse);
      }
    });

    test('retry cleans invalidated legacy offsets even without other changes',
        () async {
      await edit({'reader_note': '外部已覆盖'});
      server.failWrites.add(path);
      await run(a, bridge: true, fail: true);
      server.failWrites.clear();
      expect((await onServer())['excerpt_sources_json'], isNotNull);
      await a.meta.close();
      final retry = await run(a, bridge: true);
      expect(retry.remoteStateUploaded, isFalse);
      expect(retry.calibreBridgePushed, isTrue);
      expect((await onServer())['excerpt_sources_json'], isNull);
      expect((await run(a, bridge: true)).calibreBridgePushed, isFalse);
    });

    test(
        'progress uses the newer reading position and ignores replayed projections',
        () async {
      Future<void> move(Database db, int percent, int hour) async {
        await db.update(
            'tb_books',
            {
              'last_read_position': 'position-$percent',
              'reading_percentage': percent / 100,
              'update_time': DateTime(2026, 12, 9, hour).toIso8601String(),
            },
            where: "file_md5='original'");
      }

      Future<void> check(Database db, int percent) async {
        final row =
            (await db.query('tb_books', where: "file_md5='original'")).single;
        expect(row['last_read_position'], 'position-$percent');
        expect(row['reading_percentage'], percent / 100);
      }

      await move(a.db, 70, 10);
      await run(a, bridge: true);
      final stale = (await server.readBytes(path))!;
      await mirror((db) => move(db, 90, 11));
      await move(a.db, 20, 12);
      final local = await run(a, bridge: true);
      await check(a.db, 20);
      expect(local.progressNotices, isEmpty);
      await mirror((db) => check(db, 20), writeBack: false);

      await mirror((db) => move(db, 10, 14));
      await move(a.db, 80, 13);
      final external = await run(a, bridge: true);
      final notice = external.progressNotices.single;
      expect(notice.sourceDeviceName, 'anx-calibre-manager');
      expect(notice.previousPercentage, 0.8);
      expect(notice.syncedPercentage, 0.1);
      await check(a.db, 10);
      await run(b);
      await check(b.db, 10);
      await server.writeBytes(path, stale);
      final replayed = await run(a, bridge: true);
      expect(replayed.progressNotices, isEmpty);
      await check(a.db, 10);
      await mirror((db) => check(db, 10), writeBack: false);

      await move(b.db, 25, 16);
      await run(b);
      await mirror((db) => move(db, 95, 15));
      final peer = await run(a, bridge: true);
      expect(peer.progressNotices.single.syncedPercentage, 0.25);
      await check(a.db, 25);
      await mirror((db) => check(db, 25), writeBack: false);

      // A second external reading session can return to a previous position.
      for (final (percentage, hour) in [(50, 17), (25, 18)]) {
        await mirror((db) => move(db, percentage, hour));
        await run(a, bridge: true);
        await check(a.db, percentage);
      }
    });
  });

  test(
      'library ZIP restores readable excerpts and their sources on a new device',
      () async {
    await append(a, second);
    await run(a);
    final text = await verify(a, [second]);
    final zip = await createLibraryBackup(await root().createTemp('pack-'));
    final extracted = await root().createTemp('extract-');
    await extractZipSafely(zipFilePath: zip, destinationPath: extracted.path);
    final target = await root().createTemp('restore-');
    final dst = Directory(p.join(target.path, 'databases'));
    late _ExcerptPeer restored;
    await BackupRestoreService.restoreFromExtractedDir(
        extractedDir: extracted,
        documentsDir: target,
        databasesDir: dst,
        closeDatabase: () async {},
        openAndVerifyDatabase: () async {
          final db = await _openTempAnxDb(p.join(dst.path, 'app_database.db'));
          addTearDown(db.close);
          restored = await peer('restored', library: db);
          expect(await verify(restored, [second]), text);
        });
    await run(restored);
    expect(await verify(restored, [second]), text);
    await append(restored, first);
    for (final device in [restored, a, b, restored]) {
      await run(device);
      await verify(device, [first, second]);
    }
  });
}
