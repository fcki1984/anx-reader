import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

void main() {
  test('web object field order is normalized before storing a strict version',
      () {
    const raw =
        '{"find":"甲","replacement":"乙","book":null,"translation":true,"regex":false}';
    final encoded = ReadingRecord.fromWeb('replacements', 'demo', raw);
    ReadingRecord.validate('replacements', 'demo', encoded);
    expect(() => ReadingRecord.validate('replacements', 'demo', raw),
        throwsFormatException);
    for (final invalid in [
      raw.replaceFirst('{', '{"unknown":false,'),
      raw.replaceFirst('"book":null,', '')
    ]) {
      expect(() => ReadingRecord.fromWeb('replacements', 'demo', invalid),
          throwsFormatException);
    }
  });

  test('memory preserves old records, long text and all validated sources', () {
    const legacy = '{"text":"I prefer examples.","tags":[]}';
    final old = ReadingRecord.fromWeb('memories', '1', legacy);
    expect(old, legacy);
    ReadingRecord.validate('memories', '1', old);

    const sourced =
        '{"text":"I prefer examples.","tags":[],"sources":[{"sessionId":"session-1","messageId":"question-1"}]}';
    final encoded = ReadingRecord.fromWeb('memories', '2', sourced);
    ReadingRecord.validate('memories', '2', encoded);
    expect(jsonDecode(encoded), jsonDecode(sourced));

    final long = jsonEncode({
      'text': '字' * 20000,
      'tags': ['example'],
      'sources': [
        for (var i = 0; i < 50; i++)
          {'sessionId': 's' * 301, 'messageId': '${'q' * 230}-$i'}
      ],
    });
    final stored = ReadingRecord.fromWeb('memories', '3', long);
    ReadingRecord.validate('memories', '3', stored);
    expect(jsonDecode(stored), jsonDecode(long));

    for (final invalid in [
      '{"text":"x","tags":[],"sources":[{"sessionId":"","messageId":"q"}]}',
      '{"text":"x","tags":[],"sources":[{"sessionId":"s","messageId":"q","extra":true}]}',
      '{"text":"x","tags":[],"sources":null}',
      '{"text":"x","tags":[],"sources":[{"sessionId":"s","messageId":" "}]}',
      '{"text":" ","tags":[]}',
    ]) {
      expect(() => ReadingRecord.fromWeb('memories', '3', invalid),
          throwsFormatException);
    }
  });

  group('HlcClock & HlcTimestamp', () {
    test('monotonic tick and backward wall-clock protection', () {
      var now = 1000;
      final clock = HlcClock(nodeId: 'web', nowMs: () => now);
      final t1 = clock.tick();
      final t2 = clock.tick();
      now = 900; // clock jumps backwards
      final t3 = clock.tick();

      expect(t2 > t1, isTrue);
      expect(t3 > t2, isTrue);
      expect(t3.wallTimeMs, 1000);
      expect(t3.counter, 2);
      expect(HlcTimestamp.parse(t3.encode()), t3);
    });

    test('observe dominates remote future timestamp', () {
      final clock = HlcClock(nodeId: 'web', nowMs: () => 1000);
      const remote = HlcTimestamp(wallTimeMs: 5000, counter: 3, nodeId: 'ph');
      final observed = clock.observe(remote);
      expect(observed > remote, isTrue);
      expect(observed.wallTimeMs, 5000);
      expect(observed.counter, 4);
    });
  });

  group('SyncRecordMerger.mergeBook', () {
    test('merges metadata, progress, and deletion independently by HLC', () {
      final t1 = HlcTimestamp(wallTimeMs: 100, counter: 0, nodeId: 'a');
      final t2 = HlcTimestamp(wallTimeMs: 200, counter: 0, nodeId: 'b');
      final t3 = HlcTimestamp(wallTimeMs: 300, counter: 0, nodeId: 'a');

      final a = SyncBookRecord(
        bookKey: 'md5:abc',
        fileMd5: 'abc',
        title: 'Renamed Title',
        author: 'Author A',
        coverPath: 'cover/a.png',
        filePath: 'file/a.epub',
        rating: 4.5,
        groupKey: 'group:root',
        createTimeIso: '2026-01-01T00:00:00Z',
        metaHlc: t3, // a wins metadata
        lastReadPosition: 'epubcfi(/6/2)',
        readingPercentage: 0.2,
        progressUpdateTimeIso: '2026-01-01T01:00:00Z',
        progressHlc: t1,
        isDeleted: false,
        deleteHlc: t1,
      );

      final b = SyncBookRecord(
        bookKey: 'md5:abc',
        fileMd5: null,
        title: 'Old Title',
        author: 'Author A',
        coverPath: '',
        filePath: '',
        rating: 3.0,
        groupKey: 'group:root',
        createTimeIso: '2025-12-31T00:00:00Z',
        metaHlc: t1,
        lastReadPosition: 'epubcfi(/6/10)',
        readingPercentage: 0.75,
        progressUpdateTimeIso: '2026-01-02T01:00:00Z',
        progressHlc: t2, // b wins progress
        isDeleted: false,
        deleteHlc: t1,
      );

      final merged = SyncRecordMerger.mergeBook(a, b);
      expect(merged.title, 'Renamed Title');
      expect(merged.rating, 4.5);
      expect(merged.lastReadPosition, 'epubcfi(/6/10)');
      expect(merged.readingPercentage, 0.75);
      expect(merged.fileMd5, 'abc');
      expect(merged.createTimeIso, '2025-12-31T00:00:00Z');
    });
  });

  group('ThoughtVersions & SyncRecordMerger.mergeNote', () {
    test('retains concurrent offline edits as conflict heads', () {
      const baseStamp = HlcTimestamp(wallTimeMs: 100, counter: 0, nodeId: 'a');
      const editA = HlcTimestamp(wallTimeMs: 200, counter: 0, nodeId: 'a');
      const editB = HlcTimestamp(wallTimeMs: 210, counter: 0, nodeId: 'b');

      final base = ThoughtVersions.initial(baseStamp, 'initial');
      final branchA = base.write(editA, 'edited on phone');
      final branchB = base.write(editB, 'edited on web');

      final noteA = SyncNoteRecord(
        noteKey: 'note_1',
        bookKey: 'md5:abc',
        cfi: 'epubcfi(/6/4)',
        type: NoteTypeCodec.buildThoughtType(id: 'u1'),
        content: 'passage',
        chapter: 'Ch 1',
        color: '66CCFF',
        styleHlc: baseStamp,
        readerNote: branchA.visible,
        readerNoteHlc: editA,
        updateTimeIso: '2026-01-01T00:02:00Z',
        isDeleted: false,
        deleteHlc: baseStamp,
        versions: branchA,
      );

      final noteB = noteA.copyWith(
        versions: branchB,
        readerNote: branchB.visible,
        readerNoteHlc: editB,
        updateTimeIso: '2026-01-01T00:02:10Z',
      );

      final merged = SyncRecordMerger.mergeNote(noteA, noteB);
      expect(merged.versions?.pending, isTrue);
      expect(merged.versions?.heads.length, 2);
      expect(merged.versions?.visible, 'edited on web');

      // Resolving from merged history clears conflict cleanly
      const resolveStamp =
          HlcTimestamp(wallTimeMs: 300, counter: 0, nodeId: 'web');
      final resolved = merged.withHistory(
        merged.versions!.write(resolveStamp, 'merged text'),
      );
      expect(resolved.versions?.pending, isFalse);
      expect(resolved.readerNote, 'merged text');
    });

    test('auto-merges verified append-only excerpt revisions', () {
      const baseStamp = HlcTimestamp(wallTimeMs: 100, counter: 0, nodeId: 'a');
      const editA = HlcTimestamp(wallTimeMs: 200, counter: 0, nodeId: 'a');
      const editB = HlcTimestamp(wallTimeMs: 210, counter: 0, nodeId: 'b');

      final base = ThoughtVersions.initial(baseStamp, 'seed');
      final exA = NoteExcerpts.append('seed', null,
          postId: 'p1', body: 'first reply', label: '我');
      final exB = NoteExcerpts.append('seed', null,
          postId: 'p2', body: 'second reply', label: 'AI reply');

      final vA = base.write(editA, exA.text, sourcesJson: exA.sourcesJson);
      final vB = base.write(editB, exB.text, sourcesJson: exB.sourcesJson);
      final combined = vA
          .merge(vB)
          .combineAppends(HlcClock(nodeId: 'srv', nowMs: () => 300));

      expect(combined.pending, isFalse);
      expect(combined.visible, contains('first reply'));
      expect(combined.visible, contains('second reply'));
    });
  });

  group('Reading time G-Counter & cleared prefixes', () {
    test('sums monotonic per-device counters and deducts cleared prefixes once',
        () {
      final totals = SyncRecordMerger.computeReadingTotals(
        countersByDevice: {
          'phone': {'md5:abc|2026-12-25': 1200},
          'web': {'md5:abc|2026-12-25': 600},
        },
        clearedByWriter: {
          'phone': {'md5:abc|2026-12-25': 300},
        },
      );
      expect(totals['md5:abc|2026-12-25'], 1500);
    });
  });
}
