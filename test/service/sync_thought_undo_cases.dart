part of 'sync_v2_and_font_fix_test.dart';

void _thoughtUndoCases(
    Directory Function() root, _FakeSyncV2WebdavClient Function() webdav) {
  for (final scenario in ['edit', 'delete', 'conflict']) {
    test('H10 H11 undo with cached devices and an offline reply · $scenario',
        () async {
      Directory(p.join(documentPath, 'databases')).createSync(recursive: true);
      final a = await DBHelper().initDB();
      final b = await _openTempAnxDb(p.join(root().path, 'b.db'));
      final ma = SyncMetaStore(dbPathOverride: p.join(root().path, 'ma.db'));
      final mb = SyncMetaStore(dbPathOverride: p.join(root().path, 'mb.db'));
      addTearDown(b.close);
      addTearDown(ma.close);
      addTearDown(mb.close);
      final server = webdav();
      Future<void> run(Database db, {bool fail = false}) async {
        final result = await SyncV2Engine(metaStore: db == a ? ma : mb)
            .runMetadataSync(
                client: server,
                localDb: db,
                options: const SyncV2Options(
                    enableCalibreBridge: false, computeMissingMd5: false));
        expect(result.success, !fail, reason: result.errorMessage);
      }

      Future<List<BookNote>> rows(Database db) async =>
          (await db.query('tb_notes')).map(BookNote.fromDb).toList();
      const cfi = 'epubcfi(/6/2!/4/2:5)';
      final id = await _insertBookRow(a,
          title: 'Thoughts', filePath: 'file/thought.epub');
      Future<BookNote> post(String text, {BookNote? parent, bool ai = false}) =>
          bookNoteDao.addThought(
              bookId: id,
              cfi: cfi,
              content: 'Selection',
              chapter: 'One',
              text: text,
              replyTo: parent?.thoughtId,
              ai: ai);
      final first = await post('@AI check this');
      final reply = await post('original AI reply', parent: first, ai: true);
      final child = await post('follow-up', parent: reply);
      await post('other branch');
      final excerpt = NoteExcerpts.append('', null,
          postId: first.thoughtId!, body: first.readerNote!, label: 'Me');
      await a.insert('tb_notes', {
        ...first.toMap(),
        'id': null,
        'type': 'underline',
        'reader_note': excerpt.text,
        'excerpt_sources_json': excerpt.sourcesJson
      });
      for (final db in [a, b, a, b]) {
        await run(db);
      }
      final original = (await rows(a)).singleWhere((n) => n.type == first.type);
      final branch = (await rows(a))
          .where((n) => n.type == reply.type || n.type == child.type)
          .toList();
      final edit = scenario == 'edit';
      final change = await bookNoteDao.changeThought(
          original, edit ? 'edited' : null,
          removeReplies: branch);
      await run(a);
      final cached = (await rows(b)).singleWhere((n) => n.type == first.type);
      await b.insert('tb_notes', {
        ...cached.toMap(),
        'id': null,
        'type': 'thought:v1:user:offline:${first.thoughtId}',
        'reader_note': 'offline reply'
      });
      if (scenario == 'conflict') {
        await b.update('tb_notes', {'reader_note': 'other device edit'},
            where: 'type = ?', whereArgs: [first.type]);
      }
      server.offline = true;
      await run(b, fail: true);
      server.offline = false;
      for (final db in [b, a, b]) {
        await run(db);
        final notes = await rows(db);
        final thread = ThoughtThread(notes);
        if (scenario == 'conflict') {
          final review = (await ThoughtConflicts.list(db)).single;
          expect(review.versions.heads.values,
              unorderedEquals([null, 'other device edit']));
          continue;
        }
        expect(
            notes.map((n) => n.readerNote),
            unorderedEquals([
              if (edit) 'edited',
              'other branch',
              'offline reply',
              excerpt.text
            ]));
        final offline = notes.singleWhere((n) => n.thoughtId == 'offline');
        expect(offline.replyTo, first.thoughtId);
        expect(thread.ancestors(offline).map((n) => n.thoughtId),
            [if (edit) first.thoughtId, 'offline']);
        expect(notes.singleWhere((n) => !n.isThought).excerptSourcesJson,
            excerpt.sourcesJson);
        expect(await ThoughtConflicts.list(db), isEmpty);
      }
      if (scenario == 'conflict') {
        await expectLater(bookNoteDao.undoThought(change),
            throwsA(isA<PendingThoughtReview>()));
        expect(
            (await rows(a)).map((n) => n.readerNote),
            unorderedEquals([
              'other device edit',
              'offline reply',
              'other branch',
              excerpt.text
            ]));
        expect(await ThoughtConflicts.list(a), hasLength(1));
        return;
      }
      await bookNoteDao.undoThought(change);
      server.failNextManifestWrite = true;
      await run(a, fail: true);
      for (final db in [a, b, a, b]) {
        await run(db);
        final notes = await rows(db);
        expect(
            notes.map((n) => n.readerNote),
            unorderedEquals([
              first.readerNote,
              reply.readerNote,
              child.readerNote,
              'other branch',
              'offline reply',
              excerpt.text
            ]));
        final thread = ThoughtThread(notes);
        List<String?> chain(String id) => thread
            .ancestors(notes.singleWhere((n) => n.thoughtId == id))
            .map((n) => n.thoughtId)
            .toList();
        expect(chain('offline'), [first.thoughtId, 'offline']);
        expect(chain(child.thoughtId!),
            [first.thoughtId, reply.thoughtId, child.thoughtId]);
        expect(notes.singleWhere((n) => !n.isThought).excerptSourcesJson,
            excerpt.sourcesJson);
        expect(await ThoughtConflicts.list(db), isEmpty);
      }
    });
  }
}
