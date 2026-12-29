import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const double _tagSentinel = 1.0;
const double _relationSentinel = 2.0;

class LibraryChangedDuringSync implements Exception {
  const LibraryChangedDuringSync();
}

/// Unstamped snapshot of the local library or a staged recovery copy.
class RawSqliteSnapshot {
  const RawSqliteSnapshot({
    required this.books,
    required this.notes,
    required this.groups,
    required this.tags,
    required this.bookTags,
    required this.themes,
    required this.readingTotals,
    this.pendingTimeDeletes = const {},
  });

  final Map<String, RawBookRow> books;
  final Map<String, RawNoteRow> notes;
  final Map<String, RawGroupRow> groups;
  final Map<String, RawTagRow> tags;
  final Map<String, RawBookTagRow> bookTags;
  final Map<String, RawThemeRow> themes;

  /// Summed seconds per `'bookKey|date'`.
  final Map<String, int> readingTotals;

  // Local outbox only. Never accept operations from a mirror or backup.
  final Map<String, String> pendingTimeDeletes;

  Map<String, dynamic> toJson() => {
        'books': {for (final e in books.entries) e.key: e.value.toJson()},
        'notes': {for (final e in notes.entries) e.key: e.value.toJson()},
        'groups': {for (final e in groups.entries) e.key: e.value.toJson()},
        'tags': {for (final e in tags.entries) e.key: e.value.toJson()},
        'bookTags': {for (final e in bookTags.entries) e.key: e.value.toJson()},
        'themes': {for (final e in themes.entries) e.key: e.value.toJson()},
        'readingTotals': readingTotals,
      };

  factory RawSqliteSnapshot.fromJson(Map<String, dynamic> json) {
    Map<String, T> decodeMap<T>(
      dynamic raw,
      T Function(Map<String, dynamic>) mapper,
    ) {
      final out = <String, T>{};
      if (raw is Map) {
        for (final entry in raw.entries) {
          if (entry.value is Map) {
            out[entry.key.toString()] = mapper(
              (entry.value as Map).map((k, v) => MapEntry(k.toString(), v)),
            );
          }
        }
      }
      return out;
    }

    final rt = <String, int>{};
    final rawRt = json['readingTotals'];
    if (rawRt is Map) {
      for (final e in rawRt.entries) {
        if (e.value is num) {
          rt[e.key.toString()] = (e.value as num).toInt();
        }
      }
    }

    return RawSqliteSnapshot(
      books: decodeMap(json['books'], RawBookRow.fromJson),
      notes: decodeMap(json['notes'], RawNoteRow.fromJson),
      groups: decodeMap(json['groups'], RawGroupRow.fromJson),
      tags: decodeMap(json['tags'], RawTagRow.fromJson),
      bookTags: decodeMap(json['bookTags'], RawBookTagRow.fromJson),
      themes: decodeMap(json['themes'], RawThemeRow.fromJson),
      readingTotals: rt,
    );
  }
}

class RawBookRow {
  const RawBookRow({
    required this.localId,
    required this.bookKey,
    this.fileMd5,
    required this.title,
    required this.author,
    this.description,
    required this.coverPath,
    required this.filePath,
    required this.rating,
    required this.groupKey,
    required this.lastReadPosition,
    required this.readingPercentage,
    this.lastReadAtIso,
    required this.isDeleted,
    this.deletedAtMs,
    required this.createTimeIso,
    required this.updateTimeIso,
  });

  final int localId;
  final String bookKey;
  final String? fileMd5;
  final String title;
  final String author;
  final String? description;
  final String coverPath;
  final String filePath;
  final double rating;
  final String groupKey;
  final String lastReadPosition;
  final double readingPercentage;
  final String? lastReadAtIso;
  final bool isDeleted;
  final int? deletedAtMs;
  final String createTimeIso;
  final String updateTimeIso;

  bool metaEquals(RawBookRow other) =>
      fileMd5 == other.fileMd5 &&
      title == other.title &&
      author == other.author &&
      description == other.description &&
      coverPath == other.coverPath &&
      filePath == other.filePath &&
      (rating - other.rating).abs() < 1e-6 &&
      groupKey == other.groupKey;

  bool progressEquals(RawBookRow other) =>
      lastReadPosition == other.lastReadPosition &&
      (readingPercentage - other.readingPercentage).abs() < 1e-6;

  Map<String, dynamic> toJson() => {
        'localId': localId,
        'bookKey': bookKey,
        if (fileMd5 != null) 'fileMd5': fileMd5,
        'title': title,
        'author': author,
        if (description != null) 'description': description,
        'coverPath': coverPath,
        'filePath': filePath,
        'rating': rating,
        'groupKey': groupKey,
        'lastReadPosition': lastReadPosition,
        'readingPercentage': readingPercentage,
        if (lastReadAtIso != null) 'lastReadAtIso': lastReadAtIso,
        'isDeleted': isDeleted,
        if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
        'createTimeIso': createTimeIso,
        'updateTimeIso': updateTimeIso,
      };

  factory RawBookRow.fromJson(Map<String, dynamic> json) => RawBookRow(
        localId: (json['localId'] as num?)?.toInt() ?? 0,
        bookKey: json['bookKey']?.toString() ?? '',
        fileMd5: json['fileMd5']?.toString(),
        title: json['title']?.toString() ?? '',
        author: json['author']?.toString() ?? '',
        description: json['description']?.toString(),
        coverPath: json['coverPath']?.toString() ?? '',
        filePath: json['filePath']?.toString() ?? '',
        rating: (json['rating'] as num?)?.toDouble() ?? 0.0,
        groupKey: json['groupKey']?.toString() ?? 'group:root',
        lastReadPosition: json['lastReadPosition']?.toString() ?? '',
        lastReadAtIso: json['lastReadAtIso']?.toString(),
        readingPercentage:
            (json['readingPercentage'] as num?)?.toDouble() ?? 0.0,
        isDeleted: json['isDeleted'] == true,
        deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
        createTimeIso: json['createTimeIso']?.toString() ?? '',
        updateTimeIso: json['updateTimeIso']?.toString() ?? '',
      );
}

class RawNoteRow {
  const RawNoteRow({
    this.conflict,
    this.excerptSourcesJson,
    this.referenceJson,
    required this.noteKey,
    required this.bookKey,
    required this.cfi,
    required this.type,
    required this.content,
    required this.chapter,
    required this.color,
    this.readerNote,
    this.createTimeIso,
    required this.updateTimeIso,
  });

  // Keep the local conflict display separate from the synced note body.
  final String? conflict;
  final String? excerptSourcesJson;
  final String? referenceJson;
  final String noteKey;
  final String bookKey;
  final String cfi;
  final String type;
  final String content;
  final String chapter;
  final String color;
  final String? readerNote;
  final String? createTimeIso;
  final String updateTimeIso;

  bool styleEquals(RawNoteRow other) =>
      content == other.content &&
      referenceJson == other.referenceJson &&
      chapter == other.chapter &&
      color == other.color &&
      type == other.type;

  bool readerNoteEquals(RawNoteRow other) =>
      (readerNote ?? '') == (other.readerNote ?? '');

  Map<String, dynamic> toJson() => {
        'noteKey': noteKey,
        'bookKey': bookKey,
        'cfi': cfi,
        'type': type,
        'content': content,
        'chapter': chapter,
        'color': color,
        if (referenceJson != null) 'referenceJson': referenceJson,
        if (excerptSourcesJson != null)
          'excerptSourcesJson': excerptSourcesJson,
        if (readerNote != null) 'readerNote': readerNote,
        if (createTimeIso != null) 'createTimeIso': createTimeIso,
        'updateTimeIso': updateTimeIso,
      };

  factory RawNoteRow.fromJson(Map<String, dynamic> json) => RawNoteRow(
        noteKey: json['noteKey']?.toString() ?? '',
        bookKey: json['bookKey']?.toString() ?? '',
        cfi: json['cfi']?.toString() ?? '',
        type: json['type']?.toString() ?? 'highlight',
        content: json['content']?.toString() ?? '',
        chapter: json['chapter']?.toString() ?? '',
        color: json['color']?.toString() ?? '',
        referenceJson: json['referenceJson'] as String?,
        excerptSourcesJson: json['excerptSourcesJson'] as String?,
        readerNote: json['readerNote']?.toString(),
        createTimeIso: json['createTimeIso']?.toString(),
        updateTimeIso: json['updateTimeIso']?.toString() ?? '',
      );
}

class RawGroupRow {
  const RawGroupRow({
    required this.localId,
    required this.groupKey,
    required this.name,
    this.parentKey,
    this.manualOrder,
    this.shelf,
    this.shelfOrders,
    required this.isDeleted,
    this.createTimeIso,
    this.updateTimeIso,
  });

  final int localId;
  final String groupKey;
  final String name;
  final String? parentKey;
  // null denotes a legacy group. An explicit [] restores shelf order.
  final String? manualOrder;
  final String? shelf;
  final String? shelfOrders;
  final bool isDeleted;
  final String? createTimeIso;
  final String? updateTimeIso;

  bool contentEquals(RawGroupRow other) =>
      name == other.name &&
      parentKey == other.parentKey &&
      manualOrder == other.manualOrder &&
      shelf == other.shelf &&
      shelfOrders == other.shelfOrders &&
      isDeleted == other.isDeleted;

  Map<String, dynamic> toJson() => {
        'localId': localId,
        'groupKey': groupKey,
        'name': name,
        if (parentKey != null) 'parentKey': parentKey,
        if (manualOrder != null) 'manualOrder': manualOrder,
        if (shelf != null) 'shelf': shelf,
        if (shelfOrders != null) 'shelfOrders': shelfOrders,
        'isDeleted': isDeleted,
        if (createTimeIso != null) 'createTimeIso': createTimeIso,
        if (updateTimeIso != null) 'updateTimeIso': updateTimeIso,
      };

  factory RawGroupRow.fromJson(Map<String, dynamic> json) => RawGroupRow(
        localId: (json['localId'] as num?)?.toInt() ?? 0,
        groupKey: json['groupKey']?.toString() ?? 'group:root',
        name: json['name']?.toString() ?? '',
        parentKey: json['parentKey']?.toString(),
        manualOrder: json['manualOrder']?.toString(),
        shelf: const ['book', 'comic', 'mixed'].contains(json['shelf'])
            ? json['shelf'] as String
            : null,
        shelfOrders: json['shelfOrders']?.toString(),
        isDeleted: json['isDeleted'] == true,
        createTimeIso: json['createTimeIso']?.toString(),
        updateTimeIso: json['updateTimeIso']?.toString(),
      );
}

class RawTagRow {
  const RawTagRow({
    required this.localId,
    required this.tagKey,
    required this.name,
    this.colorValue,
  });

  final int localId;
  final String tagKey;
  final String name;
  final int? colorValue;

  bool contentEquals(RawTagRow other) =>
      name == other.name && colorValue == other.colorValue;

  Map<String, dynamic> toJson() => {
        'localId': localId,
        'tagKey': tagKey,
        'name': name,
        if (colorValue != null) 'colorValue': colorValue,
      };

  factory RawTagRow.fromJson(Map<String, dynamic> json) => RawTagRow(
        localId: (json['localId'] as num?)?.toInt() ?? 0,
        tagKey: json['tagKey']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        colorValue: (json['colorValue'] as num?)?.toInt(),
      );
}

class RawBookTagRow {
  const RawBookTagRow({
    required this.key,
    required this.bookKey,
    required this.tagKey,
  });

  final String key;
  final String bookKey;
  final String tagKey;

  Map<String, dynamic> toJson() => {
        'key': key,
        'bookKey': bookKey,
        'tagKey': tagKey,
      };

  factory RawBookTagRow.fromJson(Map<String, dynamic> json) => RawBookTagRow(
        key: json['key']?.toString() ?? '',
        bookKey: json['bookKey']?.toString() ?? '',
        tagKey: json['tagKey']?.toString() ?? '',
      );
}

class RawThemeRow {
  const RawThemeRow({
    required this.themeKey,
    required this.backgroundColor,
    required this.textColor,
    required this.backgroundImagePath,
  });

  final String themeKey;
  final String backgroundColor;
  final String textColor;
  final String backgroundImagePath;

  Map<String, dynamic> toJson() => {
        'themeKey': themeKey,
        'backgroundColor': backgroundColor,
        'textColor': textColor,
        'backgroundImagePath': backgroundImagePath,
      };

  factory RawThemeRow.fromJson(Map<String, dynamic> json) => RawThemeRow(
        themeKey: json['themeKey']?.toString() ?? '',
        backgroundColor: json['backgroundColor']?.toString() ?? '',
        textColor: json['textColor']?.toString() ?? '',
        backgroundImagePath: json['backgroundImagePath']?.toString() ?? '',
      );
}

/// Converts between local/remote schema-v7 SQLite databases and Sync v2
/// normalized models.
class SqliteSnapshotCodec {
  /// Extracts a canonical [RawSqliteSnapshot] from any open schema-v7 SQLite DB.
  static Future<RawSqliteSnapshot> extractRawSnapshot(
    Database db, {
    bool computeMissingLocalMd5 = false,
    Future<String?> Function(String path)? resolveMissingMd5,
  }) async {
    // 1. Groups
    final groupRows = await _safeQuery(db, 'tb_groups');
    final groupById = <int, Map<String, Object?>>{};
    for (final row in groupRows) {
      final id = (row['id'] as num?)?.toInt();
      if (id != null) groupById[id] = row;
    }

    final groupIdToKey = <int, String>{0: 'group:root'};
    String resolveGroupKey(int id, Set<int> visiting) {
      final cached = groupIdToKey[id];
      if (cached != null) return cached;
      final row = groupById[id];
      if (row == null || visiting.contains(id)) {
        return 'group:root';
      }
      visiting.add(id);
      final parentId = (row['parent_id'] as num?)?.toInt();
      final parentKey =
          parentId == null ? 'group:root' : resolveGroupKey(parentId, visiting);
      final key = SyncKeyBuilder.groupKey(
        id: id,
        name: row['name']?.toString() ?? '',
        parentKey: parentKey,
      );
      groupIdToKey[id] = key;
      return key;
    }

    final groups = <String, RawGroupRow>{};
    for (final entry in groupById.entries) {
      final id = entry.key;
      final row = entry.value;
      final key = resolveGroupKey(id, <int>{});
      final parentId = (row['parent_id'] as num?)?.toInt();
      final parentKey = id == 0
          ? null
          : (parentId == null
              ? 'group:root'
              : resolveGroupKey(parentId, <int>{}));
      final duplicate = groups[key];
      if (duplicate != null) {
        if (row['is_deleted'] == 1) continue;
        if (!duplicate.isDeleted) {
          throw StateError('Duplicate folder name: ${row['name']}');
        }
      }
      groups[key] = RawGroupRow(
        manualOrder: row['manual_order'] as String?,
        shelf: row['shelf'] as String?,
        shelfOrders: row['shelf_orders'] as String?,
        localId: id,
        groupKey: key,
        name: row['name']?.toString() ?? (id == 0 ? 'Root' : ''),
        parentKey: parentKey,
        isDeleted: ((row['is_deleted'] as num?)?.toInt() ?? 0) == 1,
        createTimeIso: row['create_time']?.toString(),
        updateTimeIso: row['update_time']?.toString(),
      );
    }

    // 2. Books
    final bookRows = await _safeQuery(db, 'tb_books');
    final bookIdToKey = <int, String>{};
    final books = <String, RawBookRow>{};
    for (final row in bookRows) {
      final id = (row['id'] as num?)?.toInt();
      if (id == null) continue;
      final filePath = row['file_path']?.toString() ?? '';
      var fileMd5 = row['file_md5']?.toString().trim();
      if ((fileMd5 == null || fileMd5.isEmpty) &&
          row['is_deleted'] != 1 &&
          (computeMissingLocalMd5 || resolveMissingMd5 != null) &&
          filePath.isNotEmpty) {
        fileMd5 = resolveMissingMd5 != null
            ? await resolveMissingMd5(filePath)
            : await _tryBackfillLocalBookMd5(db, id, filePath);
      }
      final title = row['title']?.toString() ?? '';
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: fileMd5,
        filePath: filePath,
        title: title,
      );
      bookIdToKey[id] = bookKey;
      final groupId = (row['group_id'] as num?)?.toInt() ?? 0;
      final groupKey = groupIdToKey[groupId] ?? 'group:root';

      final candidate = RawBookRow(
        deletedAtMs: row['is_deleted'] == 1
            ? (row['deleted_at_ms'] as num?)?.toInt()
            : null,
        localId: id,
        bookKey: bookKey,
        fileMd5: (fileMd5 == null || fileMd5.isEmpty) ? null : fileMd5,
        title: title,
        author: row['author']?.toString() ?? '',
        description: row['description']?.toString(),
        coverPath: row['cover_path']?.toString() ?? '',
        filePath: filePath,
        rating: (row['rating'] as num?)?.toDouble() ?? 0.0,
        groupKey: groupKey,
        lastReadPosition: row['last_read_position']?.toString() ?? '',
        lastReadAtIso: row['last_read_at']?.toString(),
        readingPercentage:
            (row['reading_percentage'] as num?)?.toDouble() ?? 0.0,
        isDeleted: ((row['is_deleted'] as num?)?.toInt() ?? 0) == 1,
        createTimeIso:
            row['create_time']?.toString() ?? DateTime.now().toIso8601String(),
        updateTimeIso:
            row['update_time']?.toString() ?? DateTime.now().toIso8601String(),
      );

      // If duplicate rows share the same bookKey, keep non-deleted or newer one.
      final existing = books[bookKey];
      if (existing == null ||
          (existing.isDeleted && !candidate.isDeleted) ||
          (existing.isDeleted == candidate.isDeleted &&
              candidate.updateTimeIso.compareTo(existing.updateTimeIso) >= 0)) {
        books[bookKey] = candidate;
      }
    }

    // 3. Notes
    final noteRows = await db.transaction((txn) async {
      if (!await ThoughtConflicts.exists(txn)) {
        return _safeQuery(txn, 'tb_notes');
      }
      return txn.rawQuery('''SELECT n.*, c.versions AS conflict FROM tb_notes n
        LEFT JOIN ${ThoughtConflicts.table} c ON c.note_id=n.id AND c.book_id=n.book_id AND c.type=n.type''');
    });
    final notes = <String, RawNoteRow>{};
    for (final row in noteRows) {
      final bookId = (row['book_id'] as num?)?.toInt();
      if (bookId == null) continue;
      final bookKey = bookIdToKey[bookId];
      if (bookKey == null) continue;
      final type = row['type']?.toString() ?? 'highlight';
      final cfi = row['cfi']?.toString() ?? '';
      final content = row['content']?.toString() ?? '';
      final createTimeIso = row['create_time']?.toString();
      final updateTimeIso =
          row['update_time']?.toString() ?? DateTime.now().toIso8601String();
      final noteKey = SyncKeyBuilder.noteKey(
        bookKey: bookKey,
        type: type,
        cfi: cfi,
        createTimeIso: createTimeIso,
        content: content,
      );
      notes[noteKey] = RawNoteRow(
        conflict: row['conflict'] as String?,
        excerptSourcesJson: NoteExcerpts.validated(
            row['reader_note']?.toString(),
            row['excerpt_sources_json'] as String?),
        referenceJson: row['reference_json'] as String?,
        noteKey: noteKey,
        bookKey: bookKey,
        cfi: cfi,
        type: type,
        content: content,
        chapter: row['chapter']?.toString() ?? '',
        color: row['color']?.toString() ?? '',
        readerNote: row['reader_note']?.toString(),
        createTimeIso: createTimeIso,
        updateTimeIso: updateTimeIso,
      );
    }

    // 4. Tags & Book-Tag relations (stored in tb_styles via sentinel values)
    final styleRows = await _safeQuery(db, 'tb_styles');
    final tagIdToKey = <int, String>{};
    final tags = <String, RawTagRow>{};
    final rawRelations = <(int bookId, int tagId)>[];

    for (final row in styleRows) {
      final fontSize = (row['font_size'] as num?)?.toDouble();
      if (fontSize == null) continue;
      if ((fontSize - _tagSentinel).abs() < 0.0001) {
        final id = (row['id'] as num?)?.toInt();
        final name = row['font_family']?.toString().trim() ?? '';
        if (id == null || name.isEmpty) continue;
        final colorVal = (row['line_height'] as num?)?.toInt();
        final key = SyncKeyBuilder.tagKey(name);
        tagIdToKey[id] = key;
        tags[key] = RawTagRow(
          localId: id,
          tagKey: key,
          name: name,
          colorValue: colorVal,
        );
      } else if ((fontSize - _relationSentinel).abs() < 0.0001) {
        final bookId = (row['line_height'] as num?)?.toInt();
        final tagId = (row['letter_spacing'] as num?)?.toInt();
        if (bookId != null && tagId != null) {
          rawRelations.add((bookId, tagId));
        }
      }
    }

    final bookTags = <String, RawBookTagRow>{};
    for (final rel in rawRelations) {
      final bookKey = bookIdToKey[rel.$1];
      final tagKey = tagIdToKey[rel.$2];
      if (bookKey == null || tagKey == null) continue;
      final key = SyncKeyBuilder.bookTagKey(bookKey, tagKey);
      bookTags[key] = RawBookTagRow(
        key: key,
        bookKey: bookKey,
        tagKey: tagKey,
      );
    }

    // 5. Themes
    final themeRows = await _safeQuery(db, 'tb_themes');
    final themes = <String, RawThemeRow>{};
    for (final row in themeRows) {
      final bg = row['background_color']?.toString() ?? '';
      final fg = row['text_color']?.toString() ?? '';
      final bgImg = row['background_image_path']?.toString() ?? '';
      if (bg.isEmpty && fg.isEmpty) continue;
      final key = SyncKeyBuilder.themeKey(
        backgroundColor: bg,
        textColor: fg,
        backgroundImagePath: bgImg,
      );
      themes[key] = RawThemeRow(
        themeKey: key,
        backgroundColor: bg,
        textColor: fg,
        backgroundImagePath: bgImg,
      );
    }

    // 6. Reading Time (summed per bookKey|date)
    final pending = <String, String>{};
    // The deletion and the remaining time belong to one point in time.
    // A concurrent swipe must be visible to both queries or to neither.
    final rtRows = await db.transaction((txn) async {
      if (await _hasTimeDeletes(txn)) {
        for (final row in await txn.query('anx_pending_time_delete')) {
          final key = bookIdToKey[row['book_id']];
          if (key == null) continue;
          pending[row['token'] as String] =
              SyncKeyBuilder.readingTimeKey(key, row['date'] as String);
        }
      }
      return _safeQuery(txn, 'tb_reading_time');
    });
    final readingTotals = <String, int>{};
    for (final row in rtRows) {
      final bookId = (row['book_id'] as num?)?.toInt();
      final date = row['date']?.toString().trim() ?? '';
      final seconds = (row['reading_time'] as num?)?.toInt() ?? 0;
      if (bookId == null || date.isEmpty || seconds <= 0) continue;
      final bookKey = bookIdToKey[bookId];
      if (bookKey == null) continue;
      final key = SyncKeyBuilder.readingTimeKey(bookKey, date);
      readingTotals[key] = (readingTotals[key] ?? 0) + seconds;
    }

    return RawSqliteSnapshot(
      pendingTimeDeletes: pending,
      books: books,
      notes: notes,
      groups: groups,
      tags: tags,
      bookTags: bookTags,
      themes: themes,
      readingTotals: readingTotals,
    );
  }

  /// Reconciles the current local [RawSqliteSnapshot] with previously recorded
  /// HLC entity metadata in [metaStore] so unchanged entities keep their exact
  /// old HLCs while changed fields and hard-deletes receive fresh HLCs.
  static Future<DeviceStateSnapshot> buildLocalDeviceSnapshot({
    required String deviceId,
    required String deviceName,
    required RawSqliteSnapshot raw,
    required SyncMetaStore metaStore,
    required HlcClock clock,
  }) async {
    final prevBooksRaw = await metaStore.loadEntityMeta('book');
    final prevNotesRaw = await metaStore.loadEntityMeta('note');
    final prevGroupsRaw = await metaStore.loadEntityMeta('group');
    final prevTagsRaw = await metaStore.loadEntityMeta('tag');
    final prevBookTagsRaw = await metaStore.loadEntityMeta('book_tag');
    final prevThemesRaw = await metaStore.loadEntityMeta('theme');

    final restored = await metaStore.getKv('library_restored') == '1';
    final isFirstBootstrap =
        prevBooksRaw.isEmpty && prevNotesRaw.isEmpty && prevGroupsRaw.isEmpty;

    HlcTimestamp initialStamp(String? iso) {
      if (isFirstBootstrap) {
        return clock.seedFromDateTime(
          iso == null ? null : DateTime.tryParse(iso),
        );
      }
      return clock.tick();
    }

    // 1. Books
    final prevBooks = {
      for (final e in prevBooksRaw.entries)
        e.key: SyncBookRecord.fromJson(e.value),
    };
    final books = <String, SyncBookRecord>{};
    for (final entry in raw.books.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevBooks[key];
      if (prev == null) {
        final stamp = initialStamp(cur.updateTimeIso);
        books[key] = SyncBookRecord(
          bookKey: key,
          fileMd5: cur.fileMd5,
          title: cur.title,
          author: cur.author,
          description: cur.description,
          coverPath: cur.coverPath,
          filePath: cur.filePath,
          rating: cur.rating,
          groupKey: cur.groupKey,
          createTimeIso: cur.createTimeIso,
          metaHlc: stamp,
          lastReadPosition: cur.lastReadPosition,
          readingPercentage: cur.readingPercentage,
          lastReadAtIso: cur.lastReadAtIso,
          progressUpdateTimeIso: cur.updateTimeIso,
          progressHlc: stamp,
          isDeleted: cur.isDeleted,
          deletedAtMs: cur.deletedAtMs,
          explicitDelete: cur.isDeleted && cur.deletedAtMs != null && !restored,
          deleteHlc:
              cur.deletedAtMs != null && !restored ? clock.tick() : stamp,
        );
      } else {
        final metaChanged = prev.fileMd5 != cur.fileMd5 ||
            prev.title != cur.title ||
            prev.author != cur.author ||
            prev.description != cur.description ||
            prev.coverPath != cur.coverPath ||
            prev.filePath != cur.filePath ||
            (prev.rating - cur.rating).abs() >= 1e-6 ||
            prev.groupKey != cur.groupKey;
        final progressChanged = prev.lastReadPosition != cur.lastReadPosition ||
            (prev.readingPercentage - cur.readingPercentage).abs() >= 1e-6;
        final deleteChanged = prev.isDeleted != cur.isDeleted ||
            (cur.isDeleted &&
                cur.deletedAtMs != null &&
                cur.deletedAtMs != prev.deletedAtMs);

        books[key] = SyncBookRecord(
          bookKey: key,
          fileMd5: cur.fileMd5,
          title: cur.title,
          author: cur.author,
          description: cur.description,
          coverPath: cur.coverPath,
          filePath: cur.filePath,
          rating: cur.rating,
          groupKey: cur.groupKey,
          createTimeIso: cur.createTimeIso,
          metaHlc: metaChanged ? clock.tick() : prev.metaHlc,
          lastReadPosition: cur.lastReadPosition,
          readingPercentage: cur.readingPercentage,
          lastReadAtIso:
              SyncBookRecord.latestReadAt(prev.lastReadAtIso, cur.lastReadAtIso),
          progressUpdateTimeIso:
              progressChanged ? cur.updateTimeIso : prev.progressUpdateTimeIso,
          progressHlc: progressChanged ? clock.tick() : prev.progressHlc,
          isDeleted: restored && cur.isDeleted ? prev.isDeleted : cur.isDeleted,
          deleteHlc: deleteChanged && !(restored && cur.isDeleted)
              ? clock.tick()
              : prev.deleteHlc,
          deletedAtMs: restored && cur.isDeleted
              ? prev.deletedAtMs
              : cur.isDeleted
                  ? cur.deletedAtMs ?? prev.deletedAtMs
                  : null,
          explicitDelete: cur.isDeleted &&
              (!restored && deleteChanged || prev.explicitDelete),
        );
      }
    }
    // A user deletion sets is_deleted. A missing row can be an older
    // restore or a newly backfilled MD5, never infer a deletion from it.
    final paths = books.values.map((b) => b.filePath).toSet();
    for (final entry in prevBooks.entries) {
      if (books.containsKey(entry.key)) continue;
      final prev = entry.value;
      if (!paths.contains(prev.filePath)) books[entry.key] = prev;
    }

    // 2. Notes
    final prevNotes = {
      for (final e in prevNotesRaw.entries)
        e.key: SyncNoteRecord.fromJson(e.value),
    };
    final notes = <String, SyncNoteRecord>{};
    for (final entry in raw.notes.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevNotes[key];
      if (prev == null) {
        final stamp = initialStamp(cur.updateTimeIso);
        notes[key] = SyncNoteRecord(
          noteKey: key,
          bookKey: cur.bookKey,
          cfi: cur.cfi,
          type: cur.type,
          content: cur.content,
          chapter: cur.chapter,
          color: cur.color,
          styleHlc: stamp,
          referenceJson: cur.referenceJson,
          referenceHlc: cur.referenceJson == null ? HlcTimestamp.zero : stamp,
          readerNote: cur.readerNote,
          readerNoteHlc: (cur.readerNote != null && cur.readerNote!.isNotEmpty)
              ? stamp
              : HlcTimestamp.zero,
          createTimeIso: cur.createTimeIso,
          updateTimeIso: cur.updateTimeIso,
          isDeleted: false,
          deleteHlc: stamp,
        );
      } else {
        final styleChanged = prev.content != cur.content ||
            prev.chapter != cur.chapter ||
            prev.color != cur.color ||
            prev.type != cur.type;
        final readerNoteChanged =
            prev.excerptSourcesJson != cur.excerptSourcesJson ||
                (prev.readerNote ?? '') != (cur.readerNote ?? '');
        final resurrected = prev.isDeleted;

        notes[key] = SyncNoteRecord(
          noteKey: key,
          bookKey: cur.bookKey,
          cfi: cur.cfi,
          type: cur.type,
          content: cur.content,
          chapter: cur.chapter,
          color: cur.color,
          styleHlc: styleChanged ? clock.tick() : prev.styleHlc,
          referenceJson: cur.referenceJson,
          referenceHlc: prev.referenceJson == cur.referenceJson
              ? prev.referenceHlc
              : clock.tick(),
          readerNote: cur.readerNote,
          readerNoteHlc: readerNoteChanged ? clock.tick() : prev.readerNoteHlc,
          createTimeIso: cur.createTimeIso ?? prev.createTimeIso,
          updateTimeIso: (styleChanged ||
                  readerNoteChanged ||
                  prev.referenceJson != cur.referenceJson ||
                  resurrected)
              ? cur.updateTimeIso
              : prev.updateTimeIso,
          isDeleted: false,
          deleteHlc: resurrected ? clock.tick() : prev.deleteHlc,
        );
      }
      if (notes[key]!.tracksText) {
        final next = notes[key]!;
        if (cur.conflict != null) {
          // A crash between applying SQLite and saving sync metadata must
          // not convert a pending choice into an ordinary edit.
          final versions = ThoughtVersions.fromJson(jsonDecode(cur.conflict!));
          notes[key] = next.withHistory(versions);
        } else if (prev != null) {
          final changed = prev.isDeleted ||
              prev.excerptSourcesJson != cur.excerptSourcesJson ||
              (prev.readerNote ?? '') != (cur.readerNote ?? '') ||
              prev.versions?.pending == true;
          notes[key] = next.withHistory(changed
              ? prev.history.write(clock.tick(), cur.readerNote ?? '',
                  sourcesJson: cur.excerptSourcesJson)
              : prev.history);
        } else if (cur.excerptSourcesJson != null) {
          notes[key] = next.withHistory(
              ThoughtVersions.initial(next.readerNoteHlc, cur.readerNote)
                  .withSources(cur.excerptSourcesJson));
        }
      }
    }
    for (final entry in prevNotes.entries) {
      if (notes.containsKey(entry.key)) continue;
      final prev = entry.value;
      if (!books.containsKey(prev.bookKey)) continue;
      if (restored || prev.isDeleted || !raw.books.containsKey(prev.bookKey)) {
        notes[entry.key] = prev;
      } else if (prev.tracksText) {
        notes[entry.key] =
            prev.withHistory(prev.history.write(clock.tick(), null));
      } else {
        notes[entry.key] =
            prev.copyWith(isDeleted: true, deleteHlc: clock.tick());
      }
    }

    // 3. Groups
    final prevGroups = {
      for (final e in prevGroupsRaw.entries)
        e.key: SyncGroupRecord.fromJson(e.value),
    };
    final groups = <String, SyncGroupRecord>{};
    for (final entry in raw.groups.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevGroups[key];
      if (prev == null ||
          (!cur.isDeleted &&
              (prev.isDeleted || prev.differentCreation(cur.createTimeIso)))) {
        // A newly created folder can reuse a deleted name. Its old ownership
        // and order belong to the deleted folder.
        final stamp =
            prev == null ? initialStamp(cur.updateTimeIso) : clock.tick();
        groups[key] = SyncGroupRecord(
          shelf: cur.shelf,
          shelfOrders: FolderOrder.stamp(cur.shelfOrders, null, stamp),
          manualOrder: cur.manualOrder,
          groupKey: key,
          name: cur.name,
          parentKey: cur.parentKey,
          isDeleted: cur.isDeleted,
          createTimeIso: cur.createTimeIso,
          updateTimeIso: cur.updateTimeIso,
          hlc: stamp,
        );
      } else {
        final orders =
            FolderOrder.stamp(cur.shelfOrders, prev.shelfOrders, prev.hlc);
        final changed = prev.name != cur.name ||
            (cur.shelf != null && cur.shelf != prev.shelf) ||
            orders != prev.shelfOrders ||
            (cur.manualOrder != null && cur.manualOrder != prev.manualOrder) ||
            prev.parentKey != cur.parentKey ||
            prev.isDeleted != cur.isDeleted;
        final stamp = changed ? clock.tick() : prev.hlc;
        groups[key] = SyncGroupRecord(
          shelf: cur.shelf ?? prev.shelf,
          shelfOrders:
              FolderOrder.stamp(cur.shelfOrders, prev.shelfOrders, stamp),
          manualOrder: cur.manualOrder ?? prev.manualOrder,
          groupKey: key,
          name: cur.name,
          parentKey: cur.parentKey,
          isDeleted: cur.isDeleted,
          // Root is created independently on every install and is not
          // replaced in SQLite. Keep the agreed creation timestamp with the
          // agreed version rather than republishing the local install time.
          createTimeIso: key == 'group:root'
              ? prev.createTimeIso
              : cur.createTimeIso ?? prev.createTimeIso,
          updateTimeIso: changed ? cur.updateTimeIso : prev.updateTimeIso,
          hlc: stamp,
        );
      }
    }
    for (final entry in prevGroups.entries) {
      if (groups.containsKey(entry.key)) continue;
      final prev = entry.value;
      groups[entry.key] = restored || prev.isDeleted
          ? prev
          : prev.copyWith(isDeleted: true, hlc: clock.tick());
    }

    // 4. Tags
    final prevTags = {
      for (final e in prevTagsRaw.entries)
        e.key: SyncTagRecord.fromJson(e.value),
    };
    final tags = <String, SyncTagRecord>{};
    for (final entry in raw.tags.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevTags[key];
      if (prev == null) {
        tags[key] = SyncTagRecord(
          tagKey: key,
          name: cur.name,
          colorValue: cur.colorValue,
          isDeleted: false,
          hlc: initialStamp(null),
        );
      } else {
        final changed = prev.name != cur.name ||
            prev.colorValue != cur.colorValue ||
            prev.isDeleted;
        tags[key] = SyncTagRecord(
          tagKey: key,
          name: cur.name,
          colorValue: cur.colorValue,
          isDeleted: false,
          hlc: changed ? clock.tick() : prev.hlc,
        );
      }
    }
    for (final entry in prevTags.entries) {
      if (tags.containsKey(entry.key)) continue;
      final prev = entry.value;
      tags[entry.key] = restored || prev.isDeleted
          ? prev
          : SyncTagRecord(
              tagKey: prev.tagKey,
              name: prev.name,
              colorValue: prev.colorValue,
              isDeleted: true,
              hlc: clock.tick(),
            );
    }

    // 5. Book-Tag relations
    final prevBookTags = {
      for (final e in prevBookTagsRaw.entries)
        e.key: SyncBookTagRecord.fromJson(e.value),
    };
    final bookTags = <String, SyncBookTagRecord>{};
    for (final entry in raw.bookTags.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevBookTags[key];
      if (prev == null) {
        bookTags[key] = SyncBookTagRecord(
          key: key,
          bookKey: cur.bookKey,
          tagKey: cur.tagKey,
          isDeleted: false,
          hlc: initialStamp(null),
        );
      } else {
        bookTags[key] = SyncBookTagRecord(
          key: key,
          bookKey: cur.bookKey,
          tagKey: cur.tagKey,
          isDeleted: false,
          hlc: prev.isDeleted ? clock.tick() : prev.hlc,
        );
      }
    }
    for (final entry in prevBookTags.entries) {
      if (bookTags.containsKey(entry.key)) continue;
      final prev = entry.value;
      bookTags[entry.key] = restored || prev.isDeleted
          ? prev
          : SyncBookTagRecord(
              key: prev.key,
              bookKey: prev.bookKey,
              tagKey: prev.tagKey,
              isDeleted: true,
              hlc: clock.tick(),
            );
    }

    // 6. Themes
    final prevThemes = {
      for (final e in prevThemesRaw.entries)
        e.key: SyncThemeRecord.fromJson(e.value),
    };
    final themes = <String, SyncThemeRecord>{};
    for (final entry in raw.themes.entries) {
      final key = entry.key;
      final cur = entry.value;
      final prev = prevThemes[key];
      if (prev == null) {
        themes[key] = SyncThemeRecord(
          themeKey: key,
          backgroundColor: cur.backgroundColor,
          textColor: cur.textColor,
          backgroundImagePath: cur.backgroundImagePath,
          isDeleted: false,
          hlc: initialStamp(null),
        );
      } else {
        themes[key] = SyncThemeRecord(
          themeKey: key,
          backgroundColor: cur.backgroundColor,
          textColor: cur.textColor,
          backgroundImagePath: cur.backgroundImagePath,
          isDeleted: false,
          hlc: prev.isDeleted ? clock.tick() : prev.hlc,
        );
      }
    }
    for (final entry in prevThemes.entries) {
      if (themes.containsKey(entry.key)) continue;
      final prev = entry.value;
      themes[entry.key] = restored || prev.isDeleted
          ? prev
          : SyncThemeRecord(
              themeKey: prev.themeKey,
              backgroundColor: prev.backgroundColor,
              textColor: prev.textColor,
              backgroundImagePath: prev.backgroundImagePath,
              isDeleted: true,
              hlc: clock.tick(),
            );
    }

    // 7. Reading Time CRDT delta accounting
    // On first bootstrap for a cell (no previous applied total), place legacy
    // pre-v2 seconds into `externalReadingTime` (which merges via MAX across
    // devices instead of SUM) so upgrading two previously-synced devices NEVER
    // doubles historical reading time! All new post-v2 reading seconds accrue
    // into `ownReadingTime[deviceId]` and sum accurately across devices.
    final storedCounters = await metaStore.loadAllReadingTimeCounters();
    final appliedTotals = await metaStore.loadAppliedReadingTotals();
    final cleared = await metaStore.loadReadingTimeCleared();
    if (!restored && raw.pendingTimeDeletes.isNotEmpty) {
      final handled = await metaStore.handledTimeDeletes();
      // Project local intent against the last applied counters BEFORE fetching
      // new remote snapshots. Any seconds now in SQLite were read after deletion.
      for (final op in raw.pendingTimeDeletes.entries) {
        if (handled.contains(op.key)) continue;
        appliedTotals[op.value] = 0;
        for (final writer in storedCounters.entries) {
          final seen = writer.value[op.value] ?? 0;
          if (seen <= 0) continue;
          final marks = cleared.putIfAbsent(writer.key, () => {});
          if (seen > (marks[op.value] ?? 0)) marks[op.value] = seen;
        }
      }
    }
    final ownReading = Map<String, int>.from(
      storedCounters[deviceId] ?? const <String, int>{},
    );
    final extReading = Map<String, int>.from(
      storedCounters[externalBridgeDeviceId] ?? const <String, int>{},
    );

    // Restored aggregate seconds are reconciled after fetching peers.
    if (!restored) {
      for (final entry in raw.readingTotals.entries) {
        final cellKey = entry.key;
        final currentTotal = entry.value;
        if (currentTotal <= 0) continue;
        final applied = appliedTotals[cellKey];
        if (applied == null) {
          if (isFirstBootstrap) {
            extReading[cellKey] = currentTotal > (extReading[cellKey] ?? 0)
                ? currentTotal
                : (extReading[cellKey] ?? 0);
          } else {
            ownReading[cellKey] = (ownReading[cellKey] ?? 0) + currentTotal;
          }
        } else if (currentTotal > applied) {
          final delta = currentTotal - applied;
          ownReading[cellKey] = (ownReading[cellKey] ?? 0) + delta;
        }
      }
    }
    return DeviceStateSnapshot(
      deviceId: deviceId,
      deviceName: deviceName,
      generatedAtIso: DateTime.now().toIso8601String(),
      latestHlc: clock.current,
      books: books,
      notes: notes,
      groups: groups,
      tags: tags,
      bookTags: bookTags,
      themes: themes,
      ownReadingTime: ownReading,
      externalReadingTime: extReading,
      readingTimeCleared: cleared,
    );
  }

  /// Applies a merged [SyncV2MergeOutcome] atomically into local
  /// `app_database.db`, preserving existing local `tb_books.id` and
  /// `tb_groups.id` so active UI providers remain stable.
  static Future<Set<String>> applyMergedOutcomeToLocalDb(
    Database db,
    SyncV2MergeOutcome outcome, {
    required RawSqliteSnapshot before,
    required HlcClock clock,
    required Future<void> Function(Transaction) checkpoint,
  }) async {
    final liveProgress = <String, SyncBookRecord>{};
    await SyncDirtyTracker.instance.runSuppressed(() async {
      await db.transaction((txn) async {
        // ---- 1. Groups ----
        await DBHelper.ensureFolderOrderColumn(txn);
        await DBHelper.ensureBookDeletionColumn(txn);
        final existingGroups = await _safeQuery(txn, 'tb_groups');
        final existingGroupIdByKey = <String, int>{};
        final existingGroupParentIds = <int, int?>{};
        final existingGroupNames = <int, String>{};
        for (final row in existingGroups) {
          final id = (row['id'] as num?)?.toInt();
          if (id == null) continue;
          existingGroupParentIds[id] = (row['parent_id'] as num?)?.toInt();
          existingGroupNames[id] = row['name']?.toString() ?? '';
        }

        String resolveExistingGroupKey(int id, Set<int> visited) {
          if (id == 0) return 'group:root';
          if (visited.contains(id)) return 'group:root';
          visited.add(id);
          final pId = existingGroupParentIds[id];
          final pKey = pId == null
              ? 'group:root'
              : resolveExistingGroupKey(pId, visited);
          return SyncKeyBuilder.groupKey(
            id: id,
            name: existingGroupNames[id] ?? '',
            parentKey: pKey,
          );
        }

        for (final row in existingGroups) {
          final id = row['id'] as int;
          final key = resolveExistingGroupKey(id, <int>{});
          final prior = before.groups[key];
          if (prior == null || prior.localId != id && row['is_deleted'] != 1) {
            throw const LibraryChangedDuringSync();
          }
          if (prior.localId != id) continue;
          if (prior.isDeleted != (row['is_deleted'] == 1) ||
              prior.createTimeIso != row['create_time'] ||
              prior.manualOrder != row['manual_order'] ||
              prior.shelfOrders != row['shelf_orders'] ||
              prior.shelf != null && prior.shelf != row['shelf'] ||
              prior.updateTimeIso != row['update_time']) {
            throw const LibraryChangedDuringSync();
          }
          existingGroupIdByKey[key] = id;
        }
        if (existingGroupIdByKey.length != before.groups.length) {
          throw const LibraryChangedDuringSync();
        }

        // Ensure root group (id = 0) exists.
        if (!existingGroupNames.containsKey(0)) {
          final now = DateTime.now().toIso8601String();
          await txn.insert(
            'tb_groups',
            {
              'id': 0,
              'name': 'Root',
              'parent_id': null,
              'is_deleted': 0,
              'create_time': now,
              'update_time': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          existingGroupIdByKey['group:root'] = 0;
        }

        // Insert / update non-root groups (two passes so parent_id can resolve).
        final groupKeyToLocalId = <String, int>{'group:root': 0};
        for (final g in outcome.groups.values) {
          if (g.groupKey == 'group:root') continue;
          final existingId = existingGroupIdByKey[g.groupKey];
          final now = DateTime.now().toIso8601String();
          if (existingId != null) {
            await txn.update(
              'tb_groups',
              {
                'name': g.name,
                'manual_order': g.manualOrder,
                'shelf': g.shelf,
                'shelf_orders': g.shelfOrders,
                if (g.createTimeIso != null) 'create_time': g.createTimeIso,
                'is_deleted': g.isDeleted ? 1 : 0,
                'update_time': g.updateTimeIso ?? now,
              },
              where: 'id = ?',
              whereArgs: [existingId],
            );
            groupKeyToLocalId[g.groupKey] = existingId;
          } else {
            final newId = await txn.insert('tb_groups', {
              'name': g.name,
              if (g.manualOrder != null) 'manual_order': g.manualOrder,
              if (g.shelf != null) 'shelf': g.shelf,
              if (g.shelfOrders != null) 'shelf_orders': g.shelfOrders,
              'parent_id': 0,
              'is_deleted': g.isDeleted ? 1 : 0,
              'create_time': g.createTimeIso ?? now,
              'update_time': g.updateTimeIso ?? now,
            });
            groupKeyToLocalId[g.groupKey] = newId;
          }
        }
        // Pass 2: wire parent_id.
        for (final g in outcome.groups.values) {
          if (g.groupKey == 'group:root') continue;
          final localId = groupKeyToLocalId[g.groupKey];
          if (localId == null) continue;
          final parentLocalId =
              groupKeyToLocalId[g.parentKey ?? 'group:root'] ?? 0;
          await txn.update(
            'tb_groups',
            {'parent_id': parentLocalId},
            where: 'id = ?',
            whereArgs: [localId],
          );
        }

        // ---- 2. Books ----
        final existingBookRows = await _safeQuery(txn, 'tb_books');
        final existingBookIdByKey = <String, int>{};
        for (final row in existingBookRows) {
          final id = (row['id'] as num?)?.toInt();
          if (id == null) continue;
          final key = SyncKeyBuilder.bookKey(
            fileMd5: row['file_md5']?.toString(),
            filePath: row['file_path']?.toString() ?? '',
            title: row['title']?.toString(),
          );
          final old = before.books[key];
          if (old == null) throw const LibraryChangedDuringSync();
          // Use the same row chosen during extraction when an old import
          // left a deleted duplicate beside the active copy.
          if (old.localId != id) continue;
          existingBookIdByKey[key] = id;
          final oldGroupId = row['group_id'] as int? ?? 0;
          final oldGroup = existingGroupNames.containsKey(oldGroupId)
              ? resolveExistingGroupKey(oldGroupId, <int>{})
              : 'group:root';
          if (old.groupKey != oldGroup ||
              old.isDeleted != (row['is_deleted'] == 1) ||
              old.isDeleted && old.deletedAtMs != row['deleted_at_ms'] ||
              old.filePath != (row['file_path'] ?? '') ||
              old.title != (row['title'] ?? '') ||
              old.author != (row['author'] ?? '') ||
              old.coverPath != (row['cover_path'] ?? '') ||
              old.description != row['description'] ||
              old.rating != (row['rating'] ?? 0)) {
            throw const LibraryChangedDuringSync();
          }

          // Reading can continue during the network round trip. Check inside
          // this transaction, including intentional moves to earlier pages.
          final merged = outcome.books[key];
          if (merged == null || old.isDeleted || merged.isDeleted) {
            continue;
          }
          final recent = row['last_read_at']?.toString();
          if (recent != old.lastReadAtIso) {
            // Do not commit the remote baseline over a visit which occurred
            // while the snapshot was on the wire. Retry from the live row.
            if (row['last_read_position'] == old.lastReadPosition &&
                row['reading_percentage'] == old.readingPercentage) {
              throw const LibraryChangedDuringSync();
            }
          }
          final position = row['last_read_position']?.toString() ?? '';
          final fraction = (row['reading_percentage'] as num?)?.toDouble() ?? 0;
          if (position == old.lastReadPosition &&
              (fraction - old.readingPercentage).abs() < 1e-6) {
            continue;
          }
          liveProgress[key] = merged.copyWith(
            lastReadPosition: position,
            readingPercentage: fraction,
            lastReadAtIso: SyncBookRecord.latestReadAt(merged.lastReadAtIso, recent),
            progressUpdateTimeIso: row['update_time']?.toString(),
            progressHlc: clock.observe(merged.progressHlc),
          );
        }

        if (existingBookIdByKey.length != before.books.length) {
          throw const LibraryChangedDuringSync();
        }
        final bookKeyToLocalId = <String, int>{};
        for (final merged in outcome.books.values) {
          final book = liveProgress[merged.bookKey] ?? merged;
          final existingId = existingBookIdByKey[book.bookKey];
          final groupId = groupKeyToLocalId[book.groupKey] ?? 0;
          final values = <String, Object?>{
            'title': book.title,
            'cover_path': book.coverPath,
            'file_path': book.filePath,
            'last_read_position': book.lastReadPosition,
            'reading_percentage': book.readingPercentage,
            'author': book.author,
            'is_deleted': book.isDeleted ? 1 : 0,
            'deleted_at_ms': book.isDeleted ? book.deletedAtMs : null,
            'description': book.description,
            'rating': book.rating,
            'group_id': groupId,
            'file_md5': book.fileMd5,
            'create_time': book.createTimeIso,
            'update_time': book.progressUpdateTimeIso,
            'last_read_at': book.lastReadAtIso,
          };
          if (existingId != null) {
            await txn.update(
              'tb_books',
              values,
              where: 'id = ?',
              whereArgs: [existingId],
            );
            bookKeyToLocalId[book.bookKey] = existingId;
          } else {
            final newId = await txn.insert('tb_books', values);
            bookKeyToLocalId[book.bookKey] = newId;
          }
        }

        // ---- 3. Notes ----
        await DBHelper.ensureNoteReferenceColumn(txn);
        final existingNoteRows = await _safeQuery(txn, 'tb_notes');
        final bookIdToKey = <int, String>{
          for (final e in bookKeyToLocalId.entries) e.value: e.key,
        };
        final existingNoteIdByKey = <String, int>{};
        final pending = await ThoughtConflicts.pending(txn);
        for (final row in existingNoteRows) {
          final id = (row['id'] as num?)?.toInt();
          final bId = (row['book_id'] as num?)?.toInt();
          if (id == null || bId == null) continue;
          final bKey = bookIdToKey[bId];
          if (bKey == null) continue;
          final nKey = SyncKeyBuilder.noteKey(
            bookKey: bKey,
            type: row['type']?.toString() ?? 'highlight',
            cfi: row['cfi']?.toString() ?? '',
            createTimeIso: row['create_time']?.toString(),
            content: row['content']?.toString(),
          );
          existingNoteIdByKey[nKey] = id;
          if (row['type'] != 'bookmark') {
            final original = before.notes[nKey];
            if (original == null ||
                original.readerNote != row['reader_note'] ||
                original.referenceJson != row['reference_json'] ||
                original.excerptSourcesJson !=
                    NoteExcerpts.validated(row['reader_note']?.toString(),
                        row['excerpt_sources_json'] as String?) ||
                original.conflict != pending[id]) {
              throw const ThoughtChangedDuringSync();
            }
          }
        }

        for (final note in outcome.notes.values) {
          final localBookId = bookKeyToLocalId[note.bookKey];
          final existingId = existingNoteIdByKey[note.noteKey];
          if (note.tracksText &&
              existingId == null &&
              before.notes.containsKey(note.noteKey)) {
            throw const ThoughtChangedDuringSync();
          }
          if (note.isDeleted) {
            if (existingId != null) {
              await txn.delete(
                'tb_notes',
                where: 'id = ?',
                whereArgs: [existingId],
              );
            }
            continue;
          }
          if (localBookId == null) continue;
          final values = <String, Object?>{
            'book_id': localBookId,
            'content': note.content,
            'cfi': note.cfi,
            'chapter': note.chapter,
            'type': note.type,
            'color': note.color,
            'reader_note': note.readerNote,
            'reference_json': note.referenceJson,
            'excerpt_sources_json': note.excerptSourcesJson,
            'create_time': note.createTimeIso ?? note.updateTimeIso,
            'update_time': note.updateTimeIso,
          };
          late final int id;
          if (existingId != null) {
            id = existingId;
            await txn.update(
              'tb_notes',
              values,
              where: 'id = ?',
              whereArgs: [existingId],
            );
          } else {
            id = await txn.insert('tb_notes', values);
          }
          if (note.tracksText) {
            final conflict = note.versions?.conflict;
            if (conflict != null && pending[id] != conflict) {
              await ThoughtConflicts.put(
                  txn, id, localBookId, note.type, conflict);
            } else if (conflict == null && pending[id] != null) {
              await txn.delete(ThoughtConflicts.table,
                  where: 'note_id=?', whereArgs: [id]);
            }
          }
        }

        // ---- 4. Tags & Book-Tag relations (tb_styles sentinel rows) ----
        final existingStyleRows = await _safeQuery(txn, 'tb_styles');
        final existingTagIdByKey = <String, int>{};
        for (final row in existingStyleRows) {
          final fs = (row['font_size'] as num?)?.toDouble();
          if (fs != null && (fs - _tagSentinel).abs() < 0.0001) {
            final id = (row['id'] as num?)?.toInt();
            final name = row['font_family']?.toString().trim() ?? '';
            if (id != null && name.isNotEmpty) {
              existingTagIdByKey[SyncKeyBuilder.tagKey(name)] = id;
            }
          }
        }

        final tagKeyToLocalId = <String, int>{};
        for (final tag in outcome.tags.values) {
          final existingId = existingTagIdByKey[tag.tagKey];
          if (tag.isDeleted) {
            if (existingId != null) {
              await txn.delete(
                'tb_styles',
                where: 'id = ?',
                whereArgs: [existingId],
              );
            }
            continue;
          }
          if (existingId != null) {
            await txn.update(
              'tb_styles',
              {
                'font_family': tag.name,
                'line_height': tag.colorValue?.toDouble(),
              },
              where: 'id = ?',
              whereArgs: [existingId],
            );
            tagKeyToLocalId[tag.tagKey] = existingId;
          } else {
            final newId = await txn.insert('tb_styles', {
              'font_size': _tagSentinel,
              'font_family': tag.name,
              if (tag.colorValue != null)
                'line_height': tag.colorValue!.toDouble(),
            });
            tagKeyToLocalId[tag.tagKey] = newId;
          }
        }

        // Rebuild relation sentinel rows cleanly.
        await txn.delete(
          'tb_styles',
          where: 'ABS(font_size - ?) < 0.0001',
          whereArgs: [_relationSentinel],
        );
        for (final rel in outcome.bookTags.values) {
          if (rel.isDeleted) continue;
          final localBookId = bookKeyToLocalId[rel.bookKey];
          final localTagId = tagKeyToLocalId[rel.tagKey];
          if (localBookId == null || localTagId == null) continue;
          await txn.insert('tb_styles', {
            'font_size': _relationSentinel,
            'line_height': localBookId.toDouble(),
            'letter_spacing': localTagId.toDouble(),
          });
        }

        // ---- 5. Themes ----
        final existingThemeRows = await _safeQuery(txn, 'tb_themes');
        final existingThemeIdByKey = <String, int>{};
        for (final row in existingThemeRows) {
          final id = (row['id'] as num?)?.toInt();
          if (id == null) continue;
          final key = SyncKeyBuilder.themeKey(
            backgroundColor: row['background_color']?.toString() ?? '',
            textColor: row['text_color']?.toString() ?? '',
            backgroundImagePath: row['background_image_path']?.toString() ?? '',
          );
          existingThemeIdByKey[key] = id;
        }
        for (final theme in outcome.themes.values) {
          final existingId = existingThemeIdByKey[theme.themeKey];
          if (theme.isDeleted) {
            if (existingId != null) {
              await txn.delete(
                'tb_themes',
                where: 'id = ?',
                whereArgs: [existingId],
              );
            }
            continue;
          }
          if (existingId == null) {
            await txn.insert('tb_themes', {
              'background_color': theme.backgroundColor,
              'text_color': theme.textColor,
              'background_image_path': theme.backgroundImagePath,
            });
          }
        }

        // ---- 6. Reading Time ----
        // Never overwrite a deletion committed while we fetched other devices.
        if (await _hasTimeDeletes(txn)) {
          final localIds = bookKeyToLocalId.values.toSet();
          for (final row in await txn.query('anx_pending_time_delete')) {
            if (localIds.contains(row['book_id']) &&
                !before.pendingTimeDeletes.containsKey(row['token'])) {
              throw const LibraryChangedDuringSync();
            }
          }
        }
        for (final entry in outcome.mergedReadingTotals.entries) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(entry.key);
          if (parsed == null) continue;
          final localBookId = bookKeyToLocalId[parsed.$1];
          if (localBookId == null) continue;
          final date = parsed.$2;
          final targetSeconds = entry.value;

          final existing = await txn.query(
            'tb_reading_time',
            where: 'book_id = ? AND date = ?',
            whereArgs: [localBookId, date],
          );
          final currentSum = existing.fold<int>(
            0,
            (acc, r) => acc + ((r['reading_time'] as num?)?.toInt() ?? 0),
          );
          if (currentSum != (before.readingTotals[entry.key] ?? 0)) {
            throw const LibraryChangedDuringSync();
          }
          if (targetSeconds == 0) {
            if (existing.isNotEmpty) {
              await txn.delete('tb_reading_time',
                  where: 'book_id = ? AND date = ?',
                  whereArgs: [localBookId, date]);
            }
          } else if (existing.isEmpty) {
            await txn.insert('tb_reading_time', {
              'book_id': localBookId,
              'date': date,
              'reading_time': targetSeconds,
            });
          } else {
            if (currentSum != targetSeconds) {
              final firstId = (existing.first['id'] as num?)?.toInt();
              if (existing.length > 1) {
                await txn.delete(
                  'tb_reading_time',
                  where: 'book_id = ? AND date = ? AND id != ?',
                  whereArgs: [localBookId, date, firstId],
                );
              }
              await txn.update(
                'tb_reading_time',
                {'reading_time': targetSeconds},
                where: 'id = ?',
                whereArgs: [firstId],
              );
            }
          }
        }
        await checkpoint(txn);
      });
    });
    // The local database, sync metadata and outgoing snapshot must agree.
    outcome.books.addAll(liveProgress);
    outcome.progressNotices
        .removeWhere((n) => liveProgress.containsKey(n.bookKey));
    return liveProgress.keys.toSet();
  }

  static Future<bool> _hasTimeDeletes(DatabaseExecutor db) async =>
      (await db.query('sqlite_master',
              columns: ['name'],
              where: "type='table' AND name='anx_pending_time_delete'"))
          .isNotEmpty;

  static Future<List<Map<String, Object?>>> _safeQuery(
    DatabaseExecutor db,
    String table,
  ) async {
    try {
      return await db.query(table);
    } on DatabaseException catch (error) {
      // Only pre-v7 libraries can legitimately lack groups. A busy or
      // damaged database must never look like an empty library.
      if (table != 'tb_groups' || !error.isNoSuchTableError(table)) rethrow;
      final version = (await db.rawQuery('PRAGMA user_version'))
          .single
          .values
          .single as int?;
      if (version == null || version < 1 || version >= 7) rethrow;
      return const [];
    }
  }

  static Future<String?> _tryBackfillLocalBookMd5(
    Database db,
    int bookId,
    String filePath,
  ) async {
    try {
      final fullPath = getBasePath(filePath);
      final file = File(fullPath);
      if (!file.existsSync()) return null;
      final digest = await md5.bind(file.openRead()).first;
      final hex = digest.toString();
      await SyncDirtyTracker.instance.runSuppressed(() async {
        final changed = await db.update(
          'tb_books',
          {'file_md5': hex},
          where:
              "id = ? AND file_path = ? AND is_deleted=0 AND TRIM(COALESCE(file_md5, '')) = ''",
          whereArgs: [bookId, filePath],
        );
        if (changed != 1) throw const LibraryChangedDuringSync();
      });
      return hex;
    } on LibraryChangedDuringSync {
      rethrow;
    } catch (e) {
      AnxLog.warning('SyncV2: failed to backfill MD5 for $filePath: $e');
      return null;
    }
  }
}
