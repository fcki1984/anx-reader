import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/book_passage.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show FolderOrder;
import 'package:anx_sync_core/epub_extractor.dart';

import '../db/cloud_database.dart';
import '../search/fts_service.dart';
import '../storage/pdf_tools.dart';
import '../storage/book_outline.dart';
import '../storage/pdf_corrections.dart';
import 'ai_failure.dart';
import 'model_transport.dart';

/// Provide all capabilities granted to this turn. Registration does not read
/// the database or a book. Combined tools keep each grant independent.
void addLibraryTools(Map<String, ReaderTool> tools,
    {required FtsSearchService fts,
    required Set<String> grants,
    String? bookKey,
    String? fileSha256,
    String? format,
    String? currentCfi,
    int? utcOffsetMinutes,
    void Function()? check}) {
  if (grants.isEmpty) return;
  final library = _Library(fts, bookKey, fileSha256, currentCfi);
  final bound = bookKey != null &&
      bookKey.isNotEmpty &&
      fileSha256 != null &&
      fileSha256.isNotEmpty;
  void add(String id, String description, Json fields,
      Future<Json> Function(Json) perform,
      {List<String> required = const []}) {
    void checked() {
      check?.call();
      if (id != 'query_tags' && id != 'read_chapter' && !grants.contains(id)) {
        throw AiFailure('tool_scope');
      }
    }

    tools[id] = _readTool(
        id,
        fields.containsKey('limit')
            ? '$description $_pagingGuide'
            : description,
        fields,
        required,
        perform,
        checked);
  }

  if (grants.contains('bookshelf_lookup')) {
    add(
        'bookshelf_lookup',
        'List active books, most recently read first. Filter by title or author substring (query), exact bookKey, groupKey, format, shelf, cabinetId, or withoutCabinet=true. '
            'Use cabinetsOnly=true to list cabinets with their folders, including empty ones, and active book counts. To find books in a cabinet folder, pass both its cabinetId and seriesId. '
            'A book may be in multiple cabinets ([] means none). Each membership may have a folder (seriesId and seriesName). Its ordinary shelf folder is independent (groupKey, group:root means no folder). '
            'Use foldersOnly=true to list ordinary shelf folders. For either directory mode use only query (cabinet or ordinary folder name substring), shelf or format, and pagination. An attached book fixes the directory shelf. '
            'Use exact keys and IDs to distinguish editions, cabinets and same-named folders.',
        {
          'query': _string,
          'bookKey': _string,
          'groupKey': _string,
          'format': _string,
          'shelf': {'type': 'string', 'enum': FolderOrder.shelves},
          'foldersOnly': {'type': 'boolean'},
          'cabinetsOnly': {'type': 'boolean'},
          'cabinetId': _string,
          'seriesId': _string,
          'withoutCabinet': {'type': 'boolean'},
          ..._page
        },
        library.shelf);
  }
  final dictionary = grants.contains('tags_list'),
      assigned = grants.contains('books_tags_list');
  if (dictionary || assigned) {
    add(
        'query_tags',
        [
          if (dictionary) 'Omit bookKeys to list the tag dictionary only.',
          if (assigned)
            'Pass bookKeys to list assignments for those active books. A null tagKey means no assigned tag. Use exact keys for the intended editions.',
        ].join(' '),
        {
          if (assigned)
            'bookKeys': {'type': 'array', 'items': _string, 'minItems': 1},
          ..._page,
        }, (args) async {
      final grant =
          args.containsKey('bookKeys') ? 'books_tags_list' : 'tags_list';
      if (!grants.contains(grant)) throw AiFailure('tool_scope');
      final result = await library.tags(args);
      if (!grants.contains(grant)) throw AiFailure('tool_scope');
      return result;
    }, required: dictionary ? const [] : const ['bookKeys']);
  }
  if (grants.contains('reading_history')) {
    add(
        'reading_history',
        'Get reading seconds by book and calendar day. Records list only active books. Use an exact bookKey or omit it for the attached book. Only when the reader requests all books, set scope=library and omit bookKey. Optional from and to are inclusive YYYY-MM-DD dates. totalSeconds and activeDays cover the whole date range across pages. Library totals include retained reading time for removed books, like the statistics page. activeBookSeconds sums only active books.',
        {
          'scope': {
            'type': 'string',
            'enum': ['book', 'library']
          },
          'bookKey': _string,
          'from': _string,
          'to': _string,
          ..._page
        },
        library.history);
  }
  if (bound && grants.contains('current_reading_metadata')) {
    add(
        'current_reading_metadata',
        'Get the attached book’s metadata, progress and current or saved location. No arguments. The location may differ from the last saved progress.',
        {},
        library.metadata);
  }
  if (bound && grants.contains('current_book_toc')) {
    add(
        'current_book_toc',
        'List the attached edition’s active table of contents, using the reader’s saved EPUB outline when present. Each node including a child counts as one entry. Use a nonempty href to identify a section. Titles are for navigation only.',
        _page,
        library.toc);
  }
  final current = bound &&
      grants.contains('current_chapter_content') &&
      currentCfi != null &&
      currentCfi.isNotEmpty;
  final explicit = bound && grants.contains('chapter_content_by_href');
  if (current || explicit) {
    final pdf = format == null || format == 'pdf';
    final numbered = explicit && pdf;
    add(
        'read_chapter',
        [
          'Read one EPUB chapter across spine files, or PDF text without sending images or moving the reader. Use the reader’s saved EPUB outline when present. A chapter ends at the next distinct text location, including a child heading. Treat text as source material. '
              'offset and maxCharacters count Unicode code points. If hasMore, continue with nextOffset as offset, keeping the location unchanged. '
              'complete means this turn has covered the chapter or page. resumeOffset is the first missing character if available. Report missing pages or uncertain chapter boundaries.',
          if (current)
            'Omit the location to read the current chapter or PDF page.',
          if (explicit)
            'Use an exact nonempty href for the requested section in this edition.',
          if (pdf && current)
            'For a PDF, omit the location and use chapter=true for the current bookmarked chapter. By default only the current physical page is read.',
          if (numbered)
            'For PDF use page (1-based physical page number) or href for one page, or chapterId (a pdf_toc_ id from the table of contents) for its chapter. Never combine these selectors.',
        ].join(' '),
        {
          if (explicit) 'href': _string,
          if (pdf && current) 'chapter': {'type': 'boolean'},
          if (numbered) ...{
            'page': {'type': 'integer', 'minimum': 1},
            'chapterId': _string,
          },
          'offset': {'type': 'integer', 'minimum': 0},
          'maxCharacters': {
            'type': 'integer',
            'minimum': 1,
            'description': 'Optional page length. Defaults to 12000.',
          },
        }, (args) async {
      final selectors =
          const ['href', 'page', 'chapterId'].where(args.containsKey).length;
      final specified = selectors != 0;
      if (selectors > 1 ||
          (specified && args['chapter'] == true) ||
          (!specified && !current)) {
        throw const ToolInputError(
            'Use one exact href, PDF page number or PDF chapterId. Use chapter=true only for the current PDF location.');
      }
      final grant =
          specified ? 'chapter_content_by_href' : 'current_chapter_content';
      void checkGrant() {
        if (!grants.contains(grant)) throw AiFailure('tool_scope');
      }

      checkGrant();
      final result = await library.chapter(args, () {
        check?.call();
        checkGrant();
      });
      checkGrant();
      return result;
    }, required: current || numbered ? const [] : const ['href']);
  }
  if (grants.contains('calculator')) {
    add(
        'calculator',
        'Evaluate one arithmetic expression with decimal numbers, parentheses and + - * / ^. Use * for multiplication and ^ for powers.',
        {'expression': _string}, (a) async {
      final expression = a['expression'] as String;
      return {
        'expression': expression,
        'result': _Arithmetic(expression).evaluate()
      };
    }, required: const ['expression']);
  }
  if (grants.contains('current_time')) {
    add(
        'current_time',
        'Get the current UTC time and, when available, the reader’s local time and UTC offset in minutes. No arguments needed.',
        {
          'includeTimezone': {'type': 'boolean'}
        }, (a) async {
      final now = DateTime.now().toUtc();
      final offset = utcOffsetMinutes;
      return {
        'utcIso': now.toIso8601String(),
        'timestampMs': now.millisecondsSinceEpoch,
        if (offset != null && offset.abs() <= 840) ...{
          'localIso': now
              .add(Duration(minutes: offset))
              .toIso8601String()
              .replaceFirst('Z', ''),
          if (a['includeTimezone'] != false) 'offsetMinutes': offset,
        },
      };
    });
  }
}

const _pagingGuide =
    'Omit pagination for the first 20 entries. If hasMore, continue with nextOffset as offset and keep the same filters. complete describes whether this page alone contains all matching entries.';
const _string = {'type': 'string', 'minLength': 1};
const _page = {
  'limit': {'type': 'integer', 'minimum': 1},
  'offset': {'type': 'integer', 'minimum': 0},
};

ReaderTool _readTool(
        String id,
        String description,
        Json fields,
        List<String> required,
        Future<Json> Function(Json) perform,
        void Function()? check) =>
    ReaderTool.structured(description, {
      'type': 'object',
      'additionalProperties': false,
      'properties': fields,
      if (required.isNotEmpty) 'required': required
    }, (args) async {
      check?.call();
      if (!required.every(args.containsKey))
        throw const FormatException('Required field missing');
      for (final entry in args.entries) {
        final field = fields[entry.key] as Map?;
        final value = entry.value;
        bool string(dynamic s) =>
            s is String && s.trim().isNotEmpty && !s.contains('\x00');
        if (field == null ||
            !(switch (field['type']) {
              'string' => string(value) &&
                  (field['enum'] == null || field['enum'].contains(value)),
              'integer' => value is int &&
                  value >= field['minimum'] &&
                  (field['maximum'] == null || value <= field['maximum']),
              'boolean' => value is bool,
              'array' =>
                value is List && value.isNotEmpty && value.every(string),
              _ => false,
            })) throw const FormatException('Invalid tool arguments or scope');
      }
      try {
        return await perform(args);
      } on FileSystemException {
        throw AiFailure('tool_data_unavailable');
      } on FormatException catch (error) {
        // Parsers can reject damaged, unsupported, or empty content after the
        // arguments have been validated. Changing arguments cannot fix a file.
        if ((id == 'read_chapter' || id == 'current_book_toc') &&
            error is! ToolInputError &&
            error is! AiFailure) {
          throw AiFailure('tool_data_unavailable');
        }
        rethrow;
      } finally {
        // An edition change takes precedence over a recoverable read error.
        check?.call();
      }
    });

Json _pageInfo(int start, int count, int total) => {
      'totalEntries': total,
      'offset': start,
      'returned': count,
      'complete': count == total,
      'hasMore': start + count < total,
      if (start + count < total) 'nextOffset': start + count,
    };

Json _pageOf(List<Json> rows, Json args, String name) {
  final start = args['offset'] as int? ?? 0;
  final count = args['limit'] as int? ?? 20;
  final values = rows.skip(start).take(count).toList();
  return {
    name: values,
    ..._pageInfo(start, values.length, rows.length),
  };
}

// The model can ask for text only. The server calls this path exclusively for
// a reader-confirmed page, pinned to the current edition and model route.
typedef PdfPageRead = ({Json data, Uint8List? image, bool Function() current});

Future<PdfPageRead> confirmedPdfPage({
  required FtsSearchService fts,
  required String bookKey,
  required String fileSha256,
  required Set<String> grants,
  required int page,
  String? currentCfi,
}) {
  if (!grants.contains('chapter_content_by_href') &&
      !(grants.contains('current_chapter_content') &&
          currentCfi == 'epubcfi(/6/${page * 2})')) {
    throw const FormatException('This page is not authorized');
  }
  return _Library(fts, bookKey, fileSha256, currentCfi)
      .pdfPage(page, null, original: true);
}

class _Library {
  _Library(this.fts, this.bookKey, this.sha, this.currentCfi);
  final FtsSearchService fts;
  final String? bookKey, sha, currentCfi;
  CloudDatabase get db => fts.db;

  // The SQL equivalent of FolderOrder.shelfOf for filtered and counted rows.
  static const _bookShelf =
      "CASE WHEN lower(b.format)='cbz' THEN 'comic' ELSE 'book' END";

  static const _placedBook =
      'books b ON b.book_key=p.book_key AND b.is_deleted=0 AND c.shelf=$_bookShelf';
  static const _placements = '''
    FROM shelf_places p JOIN shelf_cabinets c ON c.id=p.cabinet_id
    JOIN $_placedBook
  ''';

  Json _cabinetPage(Json args, String? shelf, String query) {
    final rows = db.db.select('''
      SELECT c.id AS cabinetId,c.name,c.shelf,COUNT(b.book_key) AS bookCount
      FROM shelf_cabinets c
      LEFT JOIN shelf_places p ON p.cabinet_id=c.id
      LEFT JOIN $_placedBook
      WHERE (? IS NULL OR c.shelf=?)
      GROUP BY c.id ORDER BY c.name,c.shelf,c.id
    ''', [shelf, shelf]);
    final page = _pageOf([
      for (final row in rows)
        if ((row['name'] as String).toLowerCase().contains(query))
          Map<String, dynamic>.from(row)
    ], args, 'cabinets');

    // Pagination counts cabinets. Return every folder under a displayed
    // cabinet, including folders whose only books are in the trash.
    final folders = <String, List<Json>>{};
    for (final Json cabinet in page['cabinets']) {
      cabinet['folders'] = folders[cabinet['cabinetId']] = <Json>[];
    }
    if (folders.isEmpty) return page;
    final children = db.db.select('''
      SELECT s.cabinet_id,s.id AS seriesId,s.name,COUNT(b.book_key) AS bookCount
      FROM shelf_series s JOIN shelf_cabinets c ON c.id=s.cabinet_id
      LEFT JOIN shelf_places p ON p.cabinet_id=s.cabinet_id AND p.series_id=s.id
      LEFT JOIN $_placedBook
      WHERE s.cabinet_id IN (SELECT value FROM json_each(?))
      GROUP BY s.id ORDER BY s.rowid
    ''', [jsonEncode(folders.keys.toList())]);
    for (final row in children) {
      folders[row['cabinet_id']]!.add({
        'seriesId': row['seriesId'],
        'name': row['name'],
        'bookCount': row['bookCount'],
      });
    }
    return page;
  }

  Future<Json> shelf(Json args) async {
    final folders = args['foldersOnly'] == true;
    final cabinets = args['cabinetsOnly'] == true;
    final unfiled = args['withoutCabinet'] == true;
    final cabinetId = args['cabinetId'] as String?;
    final seriesId = args['seriesId'] as String?;
    final requestedShelf = args['shelf'] as String?;
    if (folders || cabinets) {
      if (folders && cabinets ||
          unfiled ||
          cabinetId != null ||
          seriesId != null ||
          args.containsKey('bookKey') ||
          args.containsKey('groupKey')) {
        throw const ToolInputError(
            'Choose foldersOnly or cabinetsOnly with only query, shelf or format, and pagination. Omit both flags to find books.');
      }
      var format = args['format'] as String?;
      if (bookKey != null) {
        final attached = db.db.select(
            'SELECT format FROM books WHERE book_key=? AND is_deleted=0',
            [bookKey]).firstOrNull;
        if (attached == null) {
          throw const ToolInputError('The attached book is no longer active.');
        }
        format = attached['format'] as String;
      }
      final shelf = format == null
          ? requestedShelf
          : (format == 'comic' ? 'comic' : FolderOrder.shelfOf(format));
      if (requestedShelf != null && shelf != requestedShelf) {
        throw const ToolInputError(
            'Choose the shelf of the attached book or specified format.');
      }
      final q = (args['query'] as String? ?? '').toLowerCase();
      if (cabinets) return _cabinetPage(args, shelf, q);
      return _pageOf([
        for (final group in db.listGroups())
          if (group.groupKey != 'group:root' &&
              group.shelf != null &&
              (shelf == null || FolderOrder.accepts(group.shelf, shelf)) &&
              group.name.toLowerCase().contains(q))
            {
              'groupKey': group.groupKey,
              'shelf': group.shelf,
              'name': group.name,
              'parentKey': group.parentKey
            },
      ], args, 'folders');
    }
    final filter = <String>['b.is_deleted=0'];
    final params = <Object?>[];
    if (args['query'] case final String q) {
      filter.add(
          '(instr(lower(b.title),lower(?))>0 OR instr(lower(b.author),lower(?))>0)');
      params.addAll([q, q]);
    }
    for (final entry in {
      'bookKey': 'book_key',
      'groupKey': 'group_key',
      'format': 'format'
    }.entries) {
      if (args.containsKey(entry.key)) {
        filter.add('b.${entry.value}=?');
        params.add(args[entry.key]);
      }
    }
    var shelf = requestedShelf;
    if (seriesId != null && cabinetId == null) {
      throw const ToolInputError(
          'To look up a cabinet folder, pass both cabinetId and seriesId.');
    }
    if (cabinetId != null) {
      if (unfiled) {
        throw const ToolInputError(
            'Use either cabinetId or withoutCabinet=true.');
      }
      final cabinet = db.db.select('''
        SELECT c.shelf FROM shelf_cabinets c
        LEFT JOIN shelf_series s ON s.cabinet_id=c.id AND s.id=?
        WHERE c.id=? AND (? IS NULL OR s.id IS NOT NULL)
      ''', [seriesId, cabinetId, seriesId]).firstOrNull;
      if (cabinet == null ||
          requestedShelf != null && cabinet['shelf'] != requestedShelf) {
        throw const ToolInputError(
            'Use cabinetsOnly=true to find the cabinetId on the intended shelf and select a seriesId from that cabinet’s folders.');
      }
      shelf = cabinet['shelf'] as String;
      filter.add('''b.book_key IN (
        SELECT book_key FROM shelf_places WHERE cabinet_id=?
        ${seriesId == null ? '' : 'AND series_id=?'}
      )''');
      params.addAll([cabinetId, if (seriesId != null) seriesId]);
    } else if (unfiled) {
      filter.add('b.book_key NOT IN (SELECT p.book_key $_placements)');
    }
    if (shelf != null) {
      filter.add('$_bookShelf=?');
      params.add(shelf);
    }
    final start = args['offset'] as int? ?? 0,
        limit = args['limit'] as int? ?? 20;
    final rows = db.db.select('''
      SELECT b.book_key AS bookKey,b.title,b.author,b.format,b.rating,b.reading_percentage AS progress,
        b.group_key AS groupKey,g.name AS groupName,b.progress_update_time_iso AS updatedAt,
        b.description,$_bookShelf AS shelf,COUNT(*) OVER() AS total
      FROM books b LEFT JOIN groups g ON g.group_key=b.group_key AND g.is_deleted=0
      WHERE ${filter.join(' AND ')}
      ORDER BY b.progress_update_time_iso DESC,b.book_key LIMIT ? OFFSET ?
    ''', [...params, limit, start]);
    final int total = rows.isNotEmpty
        ? rows.first['total']
        : start == 0
            ? 0
            : db.db
                .select(
                    'SELECT COUNT(*) AS n FROM books b WHERE ${filter.join(' AND ')}',
                    params)
                .single['n'];
    // Page books before expanding their many-to-many placements. Trashed
    // books keep their links for undo but never occur in this page.
    final memberships = <String, List<Json>>{
      for (final row in rows) row['bookKey'] as String: []
    };
    if (memberships.isNotEmpty && !unfiled) {
      final places = db.db.select('''
        SELECT p.book_key,c.id AS cabinetId,c.name,s.id AS seriesId,s.name AS seriesName
        $_placements
        LEFT JOIN shelf_series s ON s.cabinet_id=p.cabinet_id AND s.id=p.series_id
        WHERE p.book_key IN (SELECT value FROM json_each(?))
        ORDER BY c.name,c.id
      ''', [jsonEncode(memberships.keys.toList())]);
      for (final place in places) {
        memberships[place['book_key']]!.add({
          'cabinetId': place['cabinetId'],
          'name': place['name'],
          if (place['seriesId'] != null) ...{
            'seriesId': place['seriesId'],
            'seriesName': place['seriesName'],
          }
        });
      }
    }
    return {
      'results': [
        for (final row in rows)
          Map<String, dynamic>.from(row)
            ..remove('total')
            ..['cabinets'] = memberships[row['bookKey']]
      ],
      ..._pageInfo(start, rows.length, total),
    };
  }

  Future<Json> tags(Json args) async {
    final keys = (args['bookKeys'] as List?)?.cast<String>().toSet();
    if (keys == null) {
      return _pageOf([
        for (final row in db.db.select(
            'SELECT tag_key AS tagKey,name,color FROM tags WHERE is_deleted=0 ORDER BY name,tag_key'))
          Map<String, dynamic>.from(row)
      ], args, 'tags');
    }
    final rows = db.db.select('''
      SELECT b.book_key AS bookKey,b.title,t.tag_key AS tagKey,t.name,t.color
      FROM books b
      LEFT JOIN (book_tags r JOIN tags t ON t.tag_key=r.tag_key AND t.is_deleted=0)
        ON b.book_key=r.book_key AND r.is_deleted=0
      WHERE b.is_deleted=0 AND b.book_key IN (SELECT value FROM json_each(?))
      ORDER BY b.book_key,t.name,t.tag_key
    ''', [jsonEncode(keys.toList())]);
    return {
      ..._pageOf([for (final row in rows) Map<String, dynamic>.from(row)], args,
          'assignments'),
      'requestedBooks': keys.length,
      'matchedBooks': rows.map((row) => row['bookKey']).toSet().length,
    };
  }

  Future<Json> history(Json args) async {
    final all = args['scope'] == 'library';
    final selected = args['bookKey'] as String? ?? bookKey;
    if (all) {
      if (args.containsKey('bookKey')) {
        throw const ToolInputError(
            'Use scope=library without bookKey, or omit scope for one book.');
      }
    } else {
      if (selected == null || selected.isEmpty) {
        throw const ToolInputError(
            'No book is attached. Supply an exact bookKey, or scope=library if the reader requested all books.');
      }
      if (db.db.select('SELECT 1 FROM books WHERE book_key=? AND is_deleted=0',
          [selected]).isEmpty) {
        throw const ToolInputError(
            'Choose an active bookKey from this library. Clarify the edition if it is ambiguous.');
      }
    }
    String? date(String field) {
      final value = args[field] as String?;
      if (value == null) return null;
      final parsed = DateTime.tryParse(value);
      if (parsed == null ||
          value.length != 10 ||
          parsed.toIso8601String().substring(0, 10) != value)
        throw const ToolInputError(
            'Use real calendar dates in YYYY-MM-DD format for from and to.');
      return value;
    }

    final from = date('from'), to = date('to');
    if (from != null && to != null && from.compareTo(to) > 0)
      throw const ToolInputError(
          'The from date must be on or before the to date.');
    final rows = db.db.select('''
      SELECT b.book_key AS bookKey,b.title,b.author,r.date,
        SUM(MAX(0,r.seconds-MAX(0,COALESCE(c.cleared_seconds,0)))) AS seconds
      FROM reading_time_counters r LEFT JOIN books b ON b.book_key=r.book_key AND b.is_deleted=0
      LEFT JOIN reading_time_cleared c ON c.writer_device_id=r.device_id AND c.book_key=r.book_key AND c.date=r.date
      WHERE 1=1 ${all ? '' : 'AND r.book_key=?'} ${from == null ? '' : 'AND r.date>=?'} ${to == null ? '' : 'AND r.date<=?'}
      GROUP BY r.date,r.book_key HAVING SUM(MAX(0,r.seconds-MAX(0,COALESCE(c.cleared_seconds,0))))>0
      ORDER BY r.date DESC,r.book_key
    ''', [if (!all) selected, if (from != null) from, if (to != null) to]);
    // The statistics page retains historical time even if a book was
    // removed. Expose that time only in aggregates, never in the book list.
    final records = [
      for (final r in rows)
        if (r['bookKey'] != null) Map<String, dynamic>.from(r)
    ];
    int seconds(int n, Map row) => n + (row['seconds'] as int);
    final total = rows.fold<int>(0, seconds);
    final active = records.fold<int>(0, seconds);
    return {
      ..._pageOf(records, args, 'records'),
      'scope': all ? 'library' : 'book',
      if (!all) 'bookKey': selected,
      if (from != null) 'from': from,
      if (to != null) 'to': to,
      'totalSeconds': total,
      'activeDays': rows.map((r) => r['date']).toSet().length,
      'matchedBooks': records.map((r) => r['bookKey']).toSet().length,
      if (all) ...{
        'activeBookSeconds': active,
        'retainedSeconds': total - active,
        if (total != active)
          'notice':
              'Totals include ${total - active} retained seconds from removed books. Only active books appear in records and matchedBooks.',
      }
    };
  }

  CloudBookRow active() {
    final book = db.getBook(bookKey!);
    if (book == null || book.record.isDeleted || book.fileSha256 != sha)
      throw AiFailure('tool_data_unavailable');
    return book;
  }

  Future<Json> metadata(Json args) async {
    final book = active(), record = book.record;
    return {
      'bookKey': bookKey,
      'title': record.title,
      'author': record.author,
      'format': book.format,
      'description': record.description ?? '',
      'complete': true,
      'rating': record.rating,
      'groupKey': record.groupKey,
      'createdAt': record.createTimeIso,
      'progressUpdatedAt': record.progressUpdateTimeIso,
      'progress': record.readingPercentage,
      'position':
          currentCfi?.isNotEmpty == true ? currentCfi : record.lastReadPosition,
      'positionSource': currentCfi?.isNotEmpty == true ? 'reader' : 'saved'
    };
  }

  String _original() {
    final row = db.db
        .select('SELECT rel_path FROM blobs WHERE sha256=?', [sha]).firstOrNull;
    if (row == null) throw const FormatException('Missing original');
    return fts.blobStore.absolutePath(row['rel_path']);
  }

  Future<List<BookPassage>> chapters(
      {required String target, bool explicit = false}) async {
    final book = active();
    final path = _original();
    final List<BookPassage> passages;
    if (book.format == 'epub') {
      // Images can dominate an EPUB. The targeted extractor bounds the
      // package, navigation and selected XHTML without opening image data.
      final spine =
          RegExp(r'^epubcfi\(/\d+/(\d+)!').firstMatch(_withoutIds(target));
      final step = int.tryParse(spine?[1] ?? '');
      if (step == null || step < 2 || step.isOdd) {
        if (explicit) {
          throw const ToolInputError(
              'Use an exact nonempty EPUB section href from the attached edition.');
        }
        throw AiFailure('tool_data_unavailable');
      }
      passages = await extractEpub(path,
          spineIndex: step ~/ 2 - 1, splitPassages: false);
    } else {
      throw const FormatException('No readable outline for this format');
    }
    active();
    return passages;
  }

  Future<BookOutline>? _outline;
  late final _reader = readerOutline(db, bookKey!, sha!);

  void _verifyOutline() {
    if (readerOutline(db, bookKey!, sha!)?.id != _reader?.id) {
      throw AiFailure('tool_data_unavailable');
    }
  }

  List<OutlineEntry> _savedEntries(ReaderOutline saved, int spineLength) {
    final path = <num>[];
    final entries = <OutlineEntry>[];
    List<int>? previous;
    for (final row in saved.rows) {
      final rank = row['rank'] as num;
      while (path.isNotEmpty && path.last >= rank) {
        path.removeLast();
      }
      path.add(rank);
      // A supplemented publisher link retains an XHTML href for navigation
      // and a second, canonical position for locating it in the spine.
      final position = row['position'];
      final raw = position is String && position.isNotEmpty
          ? position
          : row['href'] as String;
      final href = _withoutIds(raw);
      final point = _steps(href);
      if (point == null ||
          href.contains(',') ||
          point[1] < 2 ||
          point[1].isOdd ||
          point[1] ~/ 2 > spineLength ||
          previous != null && _compare(previous, point) > 0) {
        throw AiFailure('tool_data_unavailable');
      }
      previous = point;
      final canonical = point[point.length - 2].isEven
          ? href.replaceFirst(RegExp(r':0\)$'), ')')
          : href;
      entries.add(OutlineEntry(row['label'], canonical, path.length,
          (row['fraction'] as num).toDouble()));
    }
    return entries;
  }

  Future<BookOutline> _loadOutline(CloudBookRow book) async {
    final path = _original();
    if (book.format == 'pdf') return BookOutline.pdf(path);
    if (book.format != 'epub')
      throw const FormatException('No outline for this format');
    final saved = _reader;
    final outline = await extractEpubOutline(path, spineOnly: saved != null);
    if (saved != null) {
      return BookOutline(_savedEntries(saved, outline.spineLength),
          readerDefined: true,
          spineLength: outline.spineLength,
          auxiliary: outline.auxiliary);
    }
    return BookOutline([
      for (final item in outline.items)
        OutlineEntry(item.title, item.href, item.level, item.fraction),
    ],
        fallback: outline.fallback,
        spineLength: outline.spineLength,
        auxiliary: outline.auxiliary);
  }

  Future<BookOutline> _tree() async {
    final book = active();
    // Requests for different pages can arrive in one model response. Share
    // the extraction and release only a failed attempt so a retry can read.
    final pending = _outline ??= _loadOutline(book);
    final BookOutline tree;
    try {
      tree = await pending;
    } catch (_) {
      if (identical(_outline, pending)) _outline = null;
      rethrow;
    }
    active();
    if (book.format == 'epub') _verifyOutline();
    return tree;
  }

  Future<Json> toc(Json args) async {
    final book = active();
    final tree = await _tree();
    Json? current;
    final cfi = currentCfi;
    if (cfi != null && cfi.isNotEmpty) {
      if (tree.pages != null) {
        current = tree.currentPdf(cfi);
      } else {
        OutlineEntry? entry;
        try {
          entry = (await _epubSection(tree, cfi, explicit: false)).entry;
        } on FormatException {
          // A stale or unsupported location must not hide a valid outline.
          active();
        }
        if (entry != null) {
          current = {
            'href': entry.href,
            'title': entry.title,
            if (book.record.lastReadPosition == cfi)
              'percentage': book.record.readingPercentage,
          };
        }
      }
    }
    if (tree.readerDefined) _verifyOutline();
    final start = args['offset'] as int? ?? 0;
    final page = tree.page(
        start, math.min(args['limit'] as int? ?? 20, tree.entries.length));
    final next = page['nextOffset'] as int? ?? tree.entries.length;
    return {
      ...page,
      ..._pageInfo(start, math.max(0, next - start), tree.entries.length),
      if (current != null) 'currentLocation': current,
      'bookKey': bookKey,
      'notice': 'Navigation only. No chapter text or citation numbers.'
    };
  }

  Future<
          ({
            OutlineEntry? entry,
            String href,
            List<int>? end,
            String? endHref,
            int last
          })>
      _epubSection(BookOutline tree, String cfi,
          {required bool explicit}) async {
    final at = _steps(cfi);
    if (at == null || at[1].isOdd || at[1] < 2) {
      if (explicit)
        throw const ToolInputError(
            'Use an exact EPUB section href from this edition.');
      throw AiFailure('tool_data_unavailable');
    }
    final spine = at[1] ~/ 2 - 1;
    final standalone = tree.fallback || tree.auxiliary.contains(spine);
    OutlineEntry? entry;
    List<int>? start, end;
    String? endHref;
    for (final item in tree.entries) {
      final point = _steps(item.href);
      if (point == null || point[0] != at[0]) continue;
      final file = point[1] ~/ 2 - 1;
      if (standalone ? file != spine : tree.auxiliary.contains(file)) continue;
      if (_compare(point, at) <= 0) {
        if (start == null || _compare(point, start) >= 0) {
          start = point;
          entry = item;
        }
      } else if (end == null || _compare(point, end) < 0) {
        end = point;
        endHref = item.href;
      }
    }
    if (tree.fallback && !explicit) {
      // The Web reader has no publisher boundary in this case. Keep all
      // inferred headings available for explicit reads, but no other file.
      entry =
          tree.entries.where((e) => _steps(e.href)?[1] == at[1]).firstOrNull;
      end = null;
      endHref = null;
    }
    final exact = entry?.href == _withoutIds(cfi);
    if (!exact) {
      // Validate the position in its actual spine item before choosing an
      // earlier bookmark. Reject invented positions beyond the last passage.
      final passages = await chapters(target: cfi, explicit: explicit);
      final local = _currentChapter(passages, cfi);
      if (local == null || (explicit && (entry != null || local != cfi))) {
        throw AiFailure('tool_data_unavailable');
      }
      if (entry == null)
        return (
          entry: null,
          href: explicit ? local : passages.first.chapterId!,
          end: end,
          endHref: end != null && end[1] == at[1] ? endHref : null,
          last: spine
        );
    }
    final last = standalone
        ? spine
        : end == null
            ? tree.spineLength! - 1
            : end[1] ~/ 2 - 1;
    return (
      entry: entry,
      href: entry!.href,
      end: end,
      endHref: endHref,
      last: last
    );
  }

  // Intervals are half-open. A tail read alone or duplicate reads must
  // never fill gaps. Correcting a PDF page changes its source revision.
  final _readRanges = <(String, String), Map<int, int>>{};

  Json _textPage(String href, String text, int offset, int max,
      {String revision = ''}) {
    final total = text.runes.length;
    if (offset > total) {
      throw const ToolInputError(
          'Use an offset within the returned totalCharacters.');
    }
    final count = math.min(max, total - offset);
    final end = offset + count;
    final content = count == total
        ? text
        : String.fromCharCodes(text.runes.skip(offset).take(count));
    final ranges = _readRanges.putIfAbsent((href, revision), () => {});
    var start = offset, until = end;
    ranges.removeWhere((left, right) {
      if (right < start || left > until) return false;
      start = math.min(start, left);
      until = math.max(until, right);
      return true;
    });
    ranges[start] = until;
    final resume = ranges[0] ?? 0;
    return {
      'content': content,
      'offset': offset,
      'characters': count,
      'totalCharacters': total,
      'truncated': end < total,
      'hasMore': end < total,
      if (end < total) 'nextOffset': end,
      'complete': total > 0 && resume == total,
      if (resume < total) 'resumeOffset': resume,
      if (total == 0) 'notice': 'No readable text is available for this page.',
    };
  }

  Future<PdfPageRead> pdfPage(int page, int? max,
      {bool original = false, int offset = 0, void Function()? recheck}) async {
    final book = active();
    if (book.format != 'pdf' || page < 1) {
      throw const FormatException('Invalid PDF page');
    }
    final path = _original();
    final md5 = book.record.fileMd5;
    final pdf = PdfReadingText.read(db, bookKey!, sha!, md5, onlyPage: page);
    final image = original ? await PdfTools.originalForChat(path, page) : null;
    if (!original) await PdfTools.checkPage(path, page);
    var text = pdf.page(page, '');
    if (text.isEmpty) {
      try {
        final native = await PdfTools.text(path, onlyPage: page);
        if (native.length != 1) throw const FormatException('Missing PDF page');
        text = native.single.trim();
      } on FormatException {
        // A bad text layer need not prevent checking an authorized scan.
        if (image == null) rethrow;
      }
    }
    bool current() => pdf.current(db, bookKey!, sha!, md5);
    if (!current()) throw const FormatException('PDF has changed');
    if (text.isEmpty && !original) {
      throw const FormatException('No readable text on this page');
    }
    recheck?.call();
    final locator = 'epubcfi(/6/${page * 2})';
    return (
      image: image,
      current: current,
      data: {
        'bookKey': bookKey,
        'bookTitle': book.record.title,
        'title': '第 $page 页',
        'page': page,
        'href': locator,
        'locator': locator,
        ..._textPage(locator, text, offset, max ?? text.length,
            revision: pdf.revision),
        if (original) 'originalPage': true,
      }
    );
  }

  Future<Json> _pdfChapter(int page, String? id, int offset, int max,
      void Function() recheck) async {
    final tree = await _tree();
    recheck();
    OutlineEntry? chosen;
    if (id != null) {
      final index =
          int.tryParse(RegExp(r'^pdf_toc_(\d+)$').firstMatch(id)?[1] ?? '');
      if (index == null ||
          index >= tree.entries.length ||
          tree.entries[index].page == null) {
        throw const ToolInputError(
            'Use a chapterId for a PDF bookmark with a physical page.');
      }
      chosen = tree.entries[index];
      page = chosen.page!;
    }
    final span = tree.pdfSpan(page);
    final fallback = span.starts.isEmpty;
    final shared = span.starts.length > 1;
    final book = active();
    final md5 = book.record.fileMd5;
    final pdf = PdfReadingText.read(db, bookKey!, sha!, md5,
        pageRange: (first: span.first, last: span.last));
    final text = StringBuffer();
    final missing = <int>[];
    final boundaries = <({int page, int start, int end})>[];
    var length = 0;
    await for (final batch in PdfTools.textBatches(_original(),
        range: (first: span.first, last: span.last, total: tree.pages!))) {
      recheck();
      for (final (i, native) in batch.pages.indexed) {
        final number = batch.first + i;
        final body = pdf.page(number, native);
        if (body.isEmpty) {
          missing.add(number);
          continue;
        }
        if (text.isNotEmpty) {
          text.writeln();
          length++;
        }
        final start = length;
        text.write(body);
        length += body.runes.length;
        boundaries.add((page: number, start: start, end: length));
      }
    }
    if (!pdf.current(db, bookKey!, sha!, md5)) {
      throw const FormatException('PDF has changed');
    }
    recheck();
    final title =
        chosen?.title ?? (shared ? null : span.starts.firstOrNull?.title);
    final locator = 'epubcfi(/6/${span.first * 2})';
    final result = _textPage(
        'pdf:${span.first}-${span.last}', text.toString(), offset, max,
        revision: pdf.revision);
    final until = offset + (result['characters'] as int);
    return {
      'bookKey': bookKey,
      'bookTitle': book.record.title,
      'title': title?.isNotEmpty == true
          ? title
          : span.first == span.last
              ? '第 ${span.first} 页'
              : '第 ${span.first}–${span.last} 页',
      'href': locator,
      'locator': locator,
      if (id != null) 'chapterId': id,
      'firstPage': span.first,
      'lastPage': span.last,
      'totalPages': tree.pages,
      'pageRanges': [
        for (final item in boundaries)
          if (item.start < until && item.end > offset)
            {
              'page': item.page,
              'start': math.max(item.start, offset) - offset,
              'end': math.min(item.end, until) - offset
            }
      ],
      if (fallback) 'pageFallback': true,
      if (shared) ...{
        'sharedPage': true,
        'bookmarkTitles': [for (final item in span.starts) item.title],
      },
      if (missing.isNotEmpty) 'unreadablePages': missing,
      ...result,
      'textComplete': result['complete'],
      'complete':
          result['complete'] == true && !shared && !fallback && missing.isEmpty,
      'notice': [
        'PDF chapter boundaries are physical pages. pageRanges use code point offsets in this response.',
        if (shared)
          'Several bookmarks share the first page. Their text cannot be separated reliably within that page.',
        if (fallback)
          'No bookmark starts at or before this page. Only the current physical page is returned.',
        if (missing.isNotEmpty)
          'Pages without readable text may be blank or scanned. Report the missing pages.',
      ].join(' '),
    };
  }

  Future<void>? _pendingPage;

  Future<Json> chapter(Json args, void Function() recheck) async {
    final max = args['maxCharacters'] as int? ?? 12000;
    final offset = args['offset'] as int? ?? 0;
    final book = active();
    if (book.format == 'pdf') {
      final cfi = args['href'] as String? ?? currentCfi ?? '';
      final match = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(cfi);
      final step = int.tryParse(match?[1] ?? '');
      final page =
          args['page'] as int? ?? (step != null && step.isEven ? step ~/ 2 : 0);
      if (page < 1 && args.containsKey('href')) {
        throw const ToolInputError(
            'Use a PDF page href from this edition or a 1-based physical page number.');
      }
      // A single turn can request many pages at once. Queue this edition's
      // reads so they don't exhaust Poppler's shared process pool. The queue
      // signals completion only. A failed page still reports its own error.
      final previous = _pendingPage;
      final done = Completer<void>();
      _pendingPage = done.future;
      try {
        if (previous != null) {
          await previous;
          recheck();
        }
        if (args['chapter'] == true || args.containsKey('chapterId')) {
          return await _pdfChapter(
              page, args['chapterId'] as String?, offset, max, recheck);
        }
        return (await pdfPage(page, max, offset: offset, recheck: recheck))
            .data;
      } finally {
        if (identical(_pendingPage, done.future)) _pendingPage = null;
        done.complete();
      }
    }
    if (args.containsKey('page') ||
        args.containsKey('chapterId') ||
        args['chapter'] == true) {
      throw const ToolInputError(
          'Use an exact section href for an EPUB. Page numbers apply only to PDFs.');
    }
    // A damaged or oversized unrelated TOC target must not disable the
    // previously supported targeted read. Mark that fallback as partial.
    BookOutline tree;
    var localOnly = false;
    try {
      tree = await _tree();
    } on FormatException catch (error) {
      if (error is AiFailure || error is ToolInputError || _reader != null)
        rethrow;
      tree = const BookOutline([], fallback: true);
      localOnly = true;
    }
    final section = await _epubSection(
        tree, args['href'] as String? ?? currentCfi!,
        explicit: args.containsKey('href'));
    recheck();
    final target = section.href;
    final start = _steps(target)!;
    final first = start[1] ~/ 2 - 1;
    final passages = await extractEpub(_original(),
        spineIndex: first,
        lastSpineIndex: section.last,
        splitPassages: false,
        chapterBreaks: tree.readerDefined
            ? {
                if (section.entry != null) target,
                if (section.endHref != null) section.endHref!
              }
            : const {});
    active();
    _verifyOutline();
    final selected = passages.where((passage) {
      if (localOnly) return passage.chapterId == target;
      final point = _steps(passage.chapterId!);
      return point != null &&
          _compare(point, start) >= 0 &&
          (section.end == null || _compare(point, section.end!) < 0);
    }).toList();
    if (selected.isEmpty) throw AiFailure('tool_data_unavailable');
    // A grant can change while the section is being extracted. Never count
    // a denied read towards subsequent coverage of the same location.
    recheck();
    final text = selected.map((p) => p.text).join('\n');
    return {
      'bookKey': bookKey,
      'bookTitle': book.record.title,
      'title': section.entry?.title ??
          (tree.auxiliary.contains(first)
              ? '独立附页'
              : tree.entries.isNotEmpty && !tree.fallback
                  ? '首章之前'
                  : selected.first.chapter),
      if (localOnly)
        'notice':
            'The full outline could not be verified. Only the local section is available.'
      else if (tree.fallback || section.entry == null)
        'notice':
            'No matching outline entry. Only the local spine file up to the next chapter is used.',
      'firstSpine': first + 1,
      'lastSpine': _steps(selected.last.chapterId!)![1] ~/ 2,
      'href': target,
      'locator': selected.first.locator,
      ..._textPage(target, text, offset, max,
          revision: localOnly ? 'local' : ''),
      if (localOnly) 'complete': false,
    };
  }
}

String _withoutIds(String cfi) => cfi.replaceAll(RegExp(r'\[[^\]]*\]'), '');

List<int>? _steps(String raw, {bool end = false}) {
  final m = RegExp(
          r'^epubcfi\((/\d+/\d+)!((?:/\d+)+)(?::(\d+))?(?:,((?:/\d+)*)(?::(\d+))?,((?:/\d+)*)(?::(\d+))?)?\)$')
      .firstMatch(_withoutIds(raw));
  if (m == null) return null;
  final path = '${m[1]}${m[2]}${m[end ? 6 : 4] ?? ''}';
  return [
    ...path.split('/').skip(1).map(int.parse),
    int.parse(m[end ? 7 : 5] ?? m[3] ?? '0')
  ];
}

int _compare(List<int> at, List<int> other) {
  for (var i = 0; i < other.length && i < at.length; ++i) {
    final order = at[i].compareTo(other[i]);
    if (order != 0) return order;
  }
  return at.length.compareTo(other.length);
}

String? _currentChapter(List<BookPassage> passages, String cfi) {
  if (passages.any((p) => p.chapterId == cfi)) return cfi;
  // Compare the start of the displayed range with chapter boundaries. A
  // position past all known text must not silently open the last chapter.
  final at = _steps(cfi);
  if (at == null) return null;
  BookPassage? last;
  String? found;
  for (final p in passages) {
    if (p.chapterId == null) continue;
    if (p.chapterId != found) {
      final start = _steps(p.chapterId!);
      if (start == null || at[0] != start[0] || at[1] != start[1]) continue;
      if (_compare(at, start) < 0) break;
      found = p.chapterId;
    }
    last = p;
  }
  if (last == null) return null;
  final end = _steps(last.locator, end: true);
  return end != null && _compare(at, end) <= 0 ? found : null;
}

class _Arithmetic {
  _Arithmetic(this.source);
  final String source;
  int i = 0;
  bool take(String token) {
    while (i < source.length && source[i].trim().isEmpty) i++;
    if (!source.startsWith(token, i)) return false;
    i += token.length;
    return true;
  }

  double _value(int precedence) {
    double value;
    if (take('-')) {
      value = -_value(3);
    } else if (take('+')) {
      value = _value(3);
    } else if (take('(')) {
      value = _value(0);
      if (!take(')')) throw const FormatException('Unclosed group');
    } else {
      final match = RegExp(r'(?:\d+(?:\.\d*)?|\.\d+)').matchAsPrefix(source, i);
      if (match == null) throw const FormatException('Number required');
      i = match.end;
      value = double.parse(match[0]!);
    }
    while (i < source.length) {
      final op = source[i];
      if (op.trim().isEmpty) {
        i++;
        continue;
      }
      final priority =
          switch (op) { '+' || '-' => 1, '*' || '/' => 2, '^' => 3, _ => -1 };
      if (priority < precedence) break;
      i++;
      final other = _value(priority + (op == '^' ? 0 : 1));
      value = switch (op) {
        '+' => value + other,
        '-' => value - other,
        '*' => value * other,
        '/' => value / other,
        _ => math.pow(value, other).toDouble()
      };
    }
    if (!value.isFinite) throw const FormatException('Not a finite result');
    return value;
  }

  String evaluate() {
    final value = _value(0);
    if (i != source.length) throw const FormatException('Unexpected token');
    return value.toString();
  }
}
