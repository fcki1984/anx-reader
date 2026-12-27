import 'dart:convert';
import 'dart:io';
import 'package:anx_sync_core/anx_sync_core.dart';

typedef Json = Map<String, dynamic>;

Json decodeHandoff(String input) =>
    jsonDecode(utf8.decode(gzip.decode(base64Decode(input)))) as Json;

/// The CI jobs exchange serialized records only. The HTTP transport is
/// exercised separately by cloud_sync_test against a disposable server.
class SyncHandoff {
  static const _created = '2026-01-02T00:00:00.000Z';
  static const _key = 'md5:0123456789abcdef0123456789abcdef';

  HlcTimestamp _at(int tick, String device) =>
      HlcTimestamp(wallTimeMs: tick, counter: 0, nodeId: device);

  Json run(String step, {Json? cloud, Json? local}) {
    if (step == 'send') {
      final first = _at(1, 'phone');
      final book = SyncBookRecord(
          bookKey: _key,
          title: '短篇集',
          author: 'Fixture',
          filePath: 'file/sample.epub',
          coverPath: '',
          groupKey: 'group:root',
          rating: 0,
          createTimeIso: _created,
          metaHlc: first,
          lastReadPosition: 'epubcfi(/6/2)',
          readingPercentage: 0.1,
          progressUpdateTimeIso: _created,
          progressHlc: first,
          isDeleted: false,
          deleteHlc: HlcTimestamp.zero);
      final note = SyncNoteRecord(
          noteKey: 'thought:1',
          bookKey: _key,
          cfi: 'epubcfi(/6/2)',
          type: NoteTypeCodec.buildThoughtType(id: '1'),
          content: 'rain',
          chapter: '第一章',
          color: 'ff112233',
          styleHlc: first,
          readerNote: '晴天',
          readerNoteHlc: first,
          updateTimeIso: _created,
          isDeleted: false,
          deleteHlc: HlcTimestamp.zero,
          versions: ThoughtVersions.initial(first, '晴天'));
      return {
        'cloud': {'book': book.toJson(), 'note': note.toJson()},
        'local': {
          'book':
              book.copyWith(title: '离线改名', metaHlc: _at(3, 'phone')).toJson(),
          'note': note
              .withHistory(note.history.write(_at(3, 'phone'), '手机离线修改'))
              .toJson()
        }
      };
    }
    final book = SyncBookRecord.fromJson(cloud!['book'] as Json);
    final note = SyncNoteRecord.fromJson(cloud['note'] as Json);
    if (book.bookKey != _key || note.bookKey != _key || !note.isThought) {
      throw StateError('Wrong library records');
    }
    if (step == 'windows') {
      if (book.readingPercentage != 0.1 || note.readerNote != '晴天') {
        throw StateError('Lost initial data');
      }
      final at = _at(2, 'windows');
      return {
        'cloud': {
          'book': book
              .copyWith(
                  progressHlc: at,
                  lastReadPosition: 'epubcfi(/6/8)',
                  readingPercentage: 0.7)
              .toJson(),
          'note': note.withHistory(note.history.write(at, '电脑离线修改')).toJson()
        }
      };
    }
    if (step != 'receive') throw ArgumentError.value(step);
    final deviceBook = SyncBookRecord.fromJson(local!['book'] as Json);
    final deviceNote = SyncNoteRecord.fromJson(local['note'] as Json);
    for (final flip in [false, true]) {
      final merged = flip
          ? SyncRecordMerger.mergeBook(book, deviceBook)
          : SyncRecordMerger.mergeBook(deviceBook, book);
      final history = (flip
              ? SyncRecordMerger.mergeNote(note, deviceNote)
              : SyncRecordMerger.mergeNote(deviceNote, note))
          .history;
      if (merged.title != '离线改名' ||
          merged.readingPercentage != 0.7 ||
          merged.lastReadPosition != 'epubcfi(/6/8)' ||
          !history.pending ||
          !history.heads.values.toSet().containsAll(['电脑离线修改', '手机离线修改'])) {
        throw StateError('Lost a progress update, rename or conflicting reply');
      }
    }
    return {'verified': true};
  }
}
