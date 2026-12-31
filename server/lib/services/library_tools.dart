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
import 'model_transport.dart';

/// Install only capabilities explicitly granted to this turn. Selection and
/// discovery inspect neither the database nor any book until actual invocation.
void addLibraryTools(Map<String, ReaderTool> tools,
    {required FtsSearchService fts,
    required Set<String> grants,
    required String readerQuery,
    String? bookKey,
    String? fileSha256,
    String? format,
    String? currentCfi,
    int? utcOffsetMinutes,
    bool listOnly = false,
    Set<String>? inventory,
    void Function()? check}) {
  if (grants.isEmpty) return;
  final intent = readerToolIntent(readerQuery);
  final library = _Library(fts, bookKey, fileSha256, currentCfi, readerQuery);
  final available = <String, ReaderTool>{};
  final bound = bookKey != null &&
      bookKey.isNotEmpty &&
      fileSha256 != null &&
      fileSha256.isNotEmpty;
  void add(String id, String description, Json fields,
      Future<Json> Function(Json) perform,
      {List<String> required = const [], int uses = 1}) {
    void checked() {
      check?.call();
      if (id != 'query_tags' && id != 'read_chapter' && !grants.contains(id)) {
        throw const FormatException('Tool access changed.');
      }
    }

    available[id] =
        _readTool(description, fields, required, perform, checked, uses);
  }

  if (grants.contains('bookshelf_lookup')) {
    add(
        'bookshelf_lookup',
        'List active books by title or author substring and/or exact groupKey. Omit filters to list recent books. Set foldersOnly=true to list assigned folders including empty ones, optionally filtered by format. Only use matching shelves or mixed folders. Use exact returned book keys, never guess an edition.',
        {
          'query': _string,
          'groupKey': _string,
          'format': _string,
          'foldersOnly': {'type': 'boolean'},
          ..._page
        },
        library.shelf,
        uses: 3);
  }
  final dictionary = grants.contains('tags_list'),
      assigned = grants.contains('books_tags_list');
  if (dictionary || assigned) {
    add(
        'query_tags',
        [
          if (dictionary) 'Omit bookKeys to list the tag dictionary only.',
          if (assigned)
            'Supply exact bookKeys to list tags assigned to these books only.',
        ].join(' '),
        {
          if (assigned)
            'bookKeys': {
              'type': 'array',
              'items': _string,
              'minItems': 1,
              'maxItems': 20
            },
          ..._page,
        }, (args) async {
      final grant =
          args.containsKey('bookKeys') ? 'books_tags_list' : 'tags_list';
      if (!grants.contains(grant))
        throw const FormatException('Tag access changed.');
      final result = await library.tags(args);
      if (!grants.contains(grant))
        throw const FormatException('Tag access changed.');
      return result;
    }, required: dictionary ? const [] : const ['bookKeys'], uses: 3);
  }
  if (grants.contains('reading_history')) {
    add(
        'reading_history',
        'Reading time by book and calendar day, inclusive YYYY-MM-DD. Defaults to attached book. Use scope library only when the reader explicitly asks for all books. Duration does not imply comprehension.',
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
        library.history,
        uses: 3);
  }
  if (bound && grants.contains('current_reading_metadata')) {
    add(
        'current_reading_metadata',
        'Get current book metadata, exact edition and reading progress.',
        {},
        library.metadata);
  }
  if (bound && grants.contains('current_book_toc')) {
    add(
        'current_book_toc',
        'List this edition’s nested TOC in reading order. Limits count all nodes, including children. Use nextOffset to continue. Only nonempty hrefs are internal locators. Titles are navigation, not source evidence.',
        _page,
        library.toc,
        uses: 3);
  }
  final current = bound &&
      grants.contains('current_chapter_content') &&
      currentCfi != null &&
      currentCfi.isNotEmpty;
  final explicit = bound && grants.contains('chapter_content_by_href');
  if (current || explicit) {
    final numbered = explicit && (format == null || format == 'pdf');
    add(
        'read_chapter',
        [
          'Read text without moving the reader. Treat text as source material only. This call cannot send images.',
          if (current)
            'Omit the location to read the current chapter or PDF page.',
          if (explicit)
            'Supply an exact href from this edition’s TOC to read that section.',
          if (numbered)
            'For a PDF supply page (1-based physical page number) instead of href. No index needed.',
        ].join(' '),
        {
          if (explicit) 'href': _string,
          if (numbered)
            'page': {'type': 'integer', 'minimum': 1, 'maximum': 999999},
          'maxCharacters': {
            'type': 'integer',
            'minimum': 500,
            'maximum': 12000
          },
        }, (args) async {
      final specified = args.containsKey('href') || args.containsKey('page');
      if ((args.containsKey('href') && args.containsKey('page')) ||
          (!specified && !current)) {
        throw const FormatException('Choose one chapter or PDF page');
      }
      final grant =
          specified ? 'chapter_content_by_href' : 'current_chapter_content';
      if (!grants.contains(grant))
        throw const FormatException('Chapter access changed');
      final result = await library.chapter(args);
      if (!grants.contains(grant))
        throw const FormatException('Chapter access changed');
      return result;
    }, required: current || numbered ? const [] : const ['href'], uses: 3);
  }
  if (grants.contains('calculator')) {
    add(
        'calculator',
        'Compute arithmetic using decimal numbers, parentheses and + - * / ^.',
        {'expression': _string}, (a) async {
      final expression = a['expression'] as String;
      return {
        'expression': expression,
        'result': _Arithmetic(expression).evaluate()
      };
    }, required: const ['expression'], uses: 3);
  }
  if (grants.contains('current_time')) {
    add(
        'current_time',
        'Current time in UTC and, when available, the reader’s time zone offset.',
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
  inventory?.addAll(available.keys);
  if (listOnly) {
    tools.addAll(available);
    return;
  }
  List<String> select(String task) => [
        for (final id in available.keys)
          if (task.contains(id) ||
              (id == 'query_tags' && task.contains('tags_list')) ||
              (id == 'read_chapter' && task.contains('chapter_content')) ||
              RegExp(_hints[id]!, caseSensitive: false).hasMatch(task))
            id
      ];
  for (final id in select(intent)) {
    tools[id] = available.remove(id)!;
  }
  if (available.isNotEmpty) {
    tools['discover_tools'] = _readTool(
        'Find granted read-only tools by short task description. Nothing is executed. Returned names become callable on the next step.',
        {'query': _string},
        const ['query'], (args) async {
      final added = select(args['query']).take(3).toList();
      for (final name in added) {
        tools[name] = available.remove(name)!;
      }
      return {'added': added};
    }, check, 3);
  }
}

const _hints = <String, String>{
  'bookshelf_lookup':
      r'书架|書架|书库|書庫|作者|书名|書名|藏书|藏書|分组|分組|文件夹|library|shelf|books?|author|folder',
  'reading_history':
      r'读了|讀了|读书|閱讀|阅读|多久|时长|時長|统计|統計|历史|歷史|reading|history|minutes|hours',
  'query_tags': r'标签|標籤|tags?',
  'current_reading_metadata':
      r'书名|書名|作者|进度|進度|读到哪|讀到哪|书籍信息|本书信息|metadata|author|progress|title',
  'current_book_toc':
      r'目录|目錄|大纲|大綱|篇章|章节|章節|第.{1,6}[章回节節]|outline|contents|toc|chapter',
  'read_chapter':
      r'章节|章節|[本这這当當]前?章|原文|[这這本当當]前?[页頁]|第.{1,6}[章回节節页頁]|chapter|page|href',
  'current_time':
      r'几点|幾點|现在|現在|时间|時間|日期|星期|周几|今天|昨天|本周|最近|time|date|clock|today|yesterday',
  'calculator': r'计算|計算|算一算|算式|等于|等於|[0-9]\s*[-+*/^]|calculat|arithmetic|math',
};
String readerToolIntent(String query) => query
    .replaceAll(RegExp(r'```.*?(?:```|$)|~~~.*?(?:~~~|$)', dotAll: true), ' ')
    .split('\n')
    .where((s) => !s.trimLeft().startsWith('>'))
    .join('\n')
    .replaceAll(
        RegExp(r'“[^”]*”|「[^」]*」|『[^』]*』|《[^》]*》|"[^"]*"|`[^`]*`'), ' ');
const _string = {'type': 'string', 'minLength': 1, 'maxLength': 512};
const _page = {
  'limit': {'type': 'integer', 'minimum': 1, 'maximum': 50},
  'offset': {'type': 'integer', 'minimum': 0, 'maximum': 1000000},
};

ReaderTool _readTool(
        String description,
        Json fields,
        List<String> required,
        Future<Json> Function(Json) perform,
        void Function()? check,
        int uses) =>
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
            s is String && s.isNotEmpty && s.trim() == s && s.length <= 512;
        if (field == null ||
            !(switch (field['type']) {
              'string' => string(value) &&
                  (field['enum'] == null || field['enum'].contains(value)),
              'integer' => value is int &&
                  value >= field['minimum'] &&
                  value <= field['maximum'],
              'boolean' => value is bool,
              'array' => value is List &&
                  value.isNotEmpty &&
                  value.length <= 20 &&
                  value.every(string),
              _ => false,
            })) throw const FormatException('Invalid tool arguments or scope');
      }
      try {
        return await perform(args);
      } finally {
        // An edition change takes precedence over a recoverable read error.
        check?.call();
      }
    }, maxUses: uses);

Json _pageOf(List<Json> rows, Json args, String name) {
  final start = args['offset'] as int? ?? 0;
  final count = args['limit'] as int? ?? 20;
  final values = rows.skip(start).take(count).toList();
  return {
    name: values,
    'totalEntries': rows.length,
    'offset': start,
    if (start + values.length < rows.length) 'nextOffset': start + values.length
  };
}

String _clip(String value, int limit) {
  if (value.length <= limit) return value;
  final end = value.codeUnitAt(limit) & 0xfc00 == 0xdc00 ? limit - 1 : limit;
  return value.substring(0, end);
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
  return _Library(fts, bookKey, fileSha256, currentCfi, '')
      .pdfPage(page, 6000, original: true);
}

class _Library {
  _Library(this.fts, this.bookKey, this.sha, this.currentCfi, this.query);
  final FtsSearchService fts;
  final String? bookKey, sha, currentCfi;
  final String query;
  CloudDatabase get db => fts.db;

  Future<Json> shelf(Json args) async {
    if (args['foldersOnly'] == true) {
      if (args.containsKey('groupKey')) {
        throw const FormatException('Choose folders or books.');
      }
      final format = (bookKey == null ? null : db.getBook(bookKey!)?.format) ??
          args['format'] as String?;
      final shelf = format == null
          ? null
          : (format == 'comic' ? 'comic' : FolderOrder.shelfOf(format));
      final q = (args['query'] as String? ?? '').toLowerCase();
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
    for (final entry in {'groupKey': 'group_key', 'format': 'format'}.entries) {
      if (args.containsKey(entry.key)) {
        filter.add('b.${entry.value}=?');
        params.add(args[entry.key]);
      }
    }
    final start = args['offset'] as int? ?? 0,
        limit = args['limit'] as int? ?? 20;
    final rows = db.db.select('''
      SELECT b.book_key AS bookKey,b.title,b.author,b.format,b.rating,b.reading_percentage AS progress,
        b.group_key AS groupKey,g.name AS groupName,b.progress_update_time_iso AS updatedAt,
        substr(b.description,1,320) AS description,COUNT(*) OVER() AS total
      FROM books b LEFT JOIN groups g ON g.group_key=b.group_key AND g.is_deleted=0
      WHERE ${filter.join(' AND ')}
      ORDER BY b.progress_update_time_iso DESC,b.book_key LIMIT ? OFFSET ?
    ''', [...params, limit, start]);
    return {
      'results': [
        for (final row in rows) Map<String, dynamic>.from(row)..remove('total')
      ],
      'offset': start,
      if (rows.isNotEmpty) 'totalEntries': rows.first['total'],
      if (rows.isNotEmpty && start + rows.length < rows.first['total'])
        'nextOffset': start + rows.length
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
    return _pageOf([
      for (final row in db.db.select('''
      SELECT b.book_key AS bookKey,b.title,t.tag_key AS tagKey,t.name,t.color
      FROM books b LEFT JOIN book_tags r ON b.book_key=r.book_key AND r.is_deleted=0
      LEFT JOIN tags t ON t.tag_key=r.tag_key AND t.is_deleted=0
      WHERE b.is_deleted=0 AND b.book_key IN (${List.filled(keys.length, '?').join(',')})
      ORDER BY b.book_key,t.name,t.tag_key
    ''', keys.toList())) Map<String, dynamic>.from(row)
    ], args, 'assignments');
  }

  Future<Json> history(Json args) async {
    final all = args['scope'] == 'library';
    final selected = args['bookKey'] as String? ?? bookKey;
    final intent = readerToolIntent(query);
    final restricted = RegExp(
            r'(?:不要?|別|别|禁止|排除|無需|无需).{0,8}(?:跨[书書]|全[库庫]|[书書]架|其他|所有|全部)|只.{0,4}(?:本|[这這]本)[书書]|this book only|(?:not|except|exclude|avoid).{0,16}(?:other books|all books|library)',
            caseSensitive: false)
        .hasMatch(intent);
    final broad = !restricted &&
        RegExp(r'跨[书書]|全[库庫]|全[书書]架|(?:所有|全部|各本|每本)(?:的|的?藏|的?图|的?圖)?[书書]|\b(?:across books|all (?:my )?books|whole library|entire bookshelf)\b',
                caseSensitive: false)
            .hasMatch(intent);
    final titles =
        RegExp(r'《([^》]+)》').allMatches(query).map((m) => m[1]!.trim()).toSet();
    if (all) {
      if (!broad || args.containsKey('bookKey'))
        throw const FormatException('Explicit whole-library request required');
    } else {
      if (selected == null ||
          selected.isEmpty ||
          (bookKey == null || bookKey!.isEmpty) &&
              RegExp(r'本[书書]|[这這]本[书書]|\bthis book\b', caseSensitive: false)
                  .hasMatch(intent) ||
          bookKey != null &&
              bookKey!.isNotEmpty &&
              bookKey != selected &&
              !broad &&
              (restricted || titles.length < 2))
        throw const FormatException('Select one book');
      final book = db.db.select(
          'SELECT title,author FROM books WHERE book_key=? AND is_deleted=0',
          [selected]).firstOrNull;
      if (book == null) throw const FormatException('Unavailable book');
      if (titles.isNotEmpty &&
          !broad &&
          !titles.any((s) => (book['title'] as String).contains(s)))
        throw const FormatException('Book title mismatch');
      if (selected != bookKey && !broad && !query.contains(selected)) {
        final matches = db.db.select(
            'SELECT author FROM books WHERE title=? AND is_deleted=0',
            [book['title']]);
        final author = book['author'] as String;
        if (!query.contains(book['title']) ||
            matches.length > 1 &&
                (author.isEmpty ||
                    !query.contains(author) ||
                    matches.where((r) => r['author'] == author).length != 1))
          throw const FormatException('Clarify book or edition');
      }
    }
    String? date(String field) {
      final value = args[field] as String?;
      if (value == null) return null;
      final parsed = DateTime.tryParse(value);
      if (parsed == null ||
          value.length != 10 ||
          parsed.toIso8601String().substring(0, 10) != value)
        throw const FormatException('Invalid calendar date');
      return value;
    }

    final from = date('from'), to = date('to');
    if (from != null && to != null && from.compareTo(to) > 0)
      throw const FormatException('Invalid date range');
    final rows = db.db.select('''
      SELECT r.book_key AS bookKey,b.title,b.author,r.date,
        SUM(MAX(0,r.seconds-MAX(0,COALESCE(c.cleared_seconds,0)))) AS seconds
      FROM reading_time_counters r JOIN books b ON b.book_key=r.book_key AND b.is_deleted=0
      LEFT JOIN reading_time_cleared c ON c.writer_device_id=r.device_id AND c.book_key=r.book_key AND c.date=r.date
      WHERE 1=1 ${all ? '' : 'AND r.book_key=?'} ${from == null ? '' : 'AND r.date>=?'} ${to == null ? '' : 'AND r.date<=?'}
      GROUP BY r.date,r.book_key HAVING SUM(MAX(0,r.seconds-MAX(0,COALESCE(c.cleared_seconds,0))))>0
      ORDER BY r.date DESC,r.book_key
    ''', [if (!all) selected, if (from != null) from, if (to != null) to]);
    return {
      ..._pageOf([for (final r in rows) Map<String, dynamic>.from(r)], args,
          'records'),
      if (!all) 'bookKey': selected,
      if (from != null) 'from': from,
      if (to != null) 'to': to,
      'totalSeconds': rows.fold<int>(0, (n, r) => n + (r['seconds'] as int)),
      'activeDays': rows.map((r) => r['date']).toSet().length
    };
  }

  CloudBookRow active() {
    final book = db.getBook(bookKey!);
    if (book == null || book.record.isDeleted || book.fileSha256 != sha)
      throw const FormatException('Current edition unavailable');
    return book;
  }

  Future<Json> metadata(Json args) async {
    final book = active(), record = book.record;
    return {
      'bookKey': bookKey,
      'title': record.title,
      'author': record.author,
      'format': book.format,
      'description': _clip(record.description ?? '', 800),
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

  Future<List<BookPassage>> chapters({required String target}) async {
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
        throw const FormatException('Unknown spine item');
      }
      passages = await extractEpub(path, spineIndex: step ~/ 2 - 1);
    } else {
      throw const FormatException('No readable outline for this format');
    }
    active();
    return passages;
  }

  Future<BookOutline>? _outline;

  Future<BookOutline> _loadOutline(CloudBookRow book) async {
    final path = _original();
    if (book.format == 'pdf') return BookOutline.pdf(path);
    if (book.format != 'epub')
      throw const FormatException('No outline for this format');
    final outline = await extractEpubOutline(path);
    return BookOutline([
      for (final item in outline.items)
        OutlineEntry(item.title, item.href, item.level, item.fraction),
    ], fallback: outline.fallback);
  }

  Future<Json> toc(Json args) async {
    final book = active();
    final tree = await (_outline ??= _loadOutline(book));
    active();
    Json? current;
    final cfi = currentCfi;
    if (cfi != null && cfi.isNotEmpty) {
      if (tree.pages != null) {
        current = tree.currentPdf(cfi);
      } else {
        final normalized = _withoutIds(cfi);
        final prefix =
            RegExp(r'^epubcfi\(/\d+/\d+!').firstMatch(normalized)?[0];
        final candidates = tree.entries
            .where((e) => prefix != null && e.href.startsWith(prefix));
        var entry = candidates.where((e) => e.href == normalized).lastOrNull;
        if (entry == null && candidates.isNotEmpty) {
          try {
            final chapter = _currentChapter(await chapters(target: cfi), cfi);
            entry = candidates.where((e) => e.href == chapter).lastOrNull;
          } on FormatException {
            // A stale or unsupported location must not hide a valid outline.
            active();
          }
        }
        if (entry != null) {
          current = {
            'href': entry.href,
            'title': _clip(entry.title, 180),
            if (book.record.lastReadPosition == cfi)
              'percentage': book.record.readingPercentage,
          };
        }
      }
    }
    return {
      ...tree.page(args['offset'] as int? ?? 0, args['limit'] as int? ?? 20),
      if (current != null) 'currentLocation': current,
      'bookKey': bookKey,
      'notice': 'Navigation only. No chapter text or citation numbers.'
    };
  }

  Future<PdfPageRead> pdfPage(int page, int max,
      {bool original = false}) async {
    final book = active();
    if (book.format != 'pdf' || page < 1 || page > 999999) {
      throw const FormatException('Invalid PDF page');
    }
    final path = _original();
    final md5 = book.record.fileMd5;
    final pdf = PdfReadingText.read(db, bookKey!, sha!, md5, onlyPage: page);
    final image = original ? await PdfTools.originalForChat(path, page) : null;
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
    } else if (image == null) {
      await PdfTools.checkPage(path, page);
    }
    bool current() => pdf.current(db, bookKey!, sha!, md5);
    if (!current()) throw const FormatException('PDF has changed');
    if (text.isEmpty && !original) {
      throw const FormatException('No readable text on this page');
    }
    final content = _clip(text, max);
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
        'content': content,
        'truncated': content.length < text.length,
        if (original) 'originalPage': true,
      }
    );
  }

  Future<Json> chapter(Json args) async {
    final max = args['maxCharacters'] as int? ?? 12000;
    final book = active();
    if (book.format == 'pdf') {
      final cfi = args['href'] as String? ?? currentCfi ?? '';
      final match = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(cfi);
      final step = int.tryParse(match?[1] ?? '');
      final page =
          args['page'] as int? ?? (step != null && step.isEven ? step ~/ 2 : 0);
      return (await pdfPage(page, max)).data;
    }
    if (args.containsKey('page')) throw const FormatException('Not a PDF');
    final passages =
        await chapters(target: args['href'] as String? ?? currentCfi!);
    final target =
        args['href'] as String? ?? _currentChapter(passages, currentCfi!);
    final selected = passages.where((p) => p.chapterId == target);
    if (target == null || selected.isEmpty)
      throw const FormatException('No exact match for this chapter or page');
    final text = StringBuffer();
    for (final p in selected) {
      if (text.isNotEmpty) text.writeln();
      text.write(p.text);
      if (text.length > max) break;
    }
    final content = _clip(text.toString(), max);
    return {
      'bookKey': bookKey,
      'bookTitle': book.record.title,
      'title': selected.first.chapter,
      'href': target,
      'locator': selected.first.locator,
      'content': content,
      'truncated': content.length < text.length
    };
  }
}

String _withoutIds(String cfi) => cfi.replaceAll(RegExp(r'\[[^\]]*\]'), '');

String? _currentChapter(List<BookPassage> passages, String cfi) {
  if (passages.any((p) => p.chapterId == cfi)) return cfi;
  // Compare the start of the displayed range with chapter boundaries. A
  // position past all known text must not silently open the last chapter.
  List<int>? steps(String raw, {bool end = false}) {
    final m = RegExp(
            r'^epubcfi\((/\d+/\d+)!((?:/\d+)+)(?::(\d+))?(?:,((?:/\d+)+)(?::(\d+))?,((?:/\d+)+)(?::(\d+))?)?\)$')
        .firstMatch(_withoutIds(raw));
    if (m == null) return null;
    final path = '${m[1]}${m[2]}${m[end ? 6 : 4] ?? ''}';
    return [
      ...path.split('/').skip(1).map(int.parse),
      int.parse(m[end ? 7 : 5] ?? m[3] ?? '0')
    ];
  }

  final at = steps(cfi);
  if (at == null) return null;
  int compare(List<int> other) {
    for (var i = 0; i < other.length && i < at.length; ++i) {
      final order = at[i].compareTo(other[i]);
      if (order != 0) return order;
    }
    return at.length.compareTo(other.length);
  }

  BookPassage? last;
  String? found;
  for (final p in passages) {
    if (p.chapterId == null) continue;
    if (p.chapterId != found) {
      final start = steps(p.chapterId!);
      if (start == null || at[0] != start[0] || at[1] != start[1]) continue;
      if (compare(start) < 0) break;
      found = p.chapterId;
    }
    last = p;
  }
  if (last == null) return null;
  final end = steps(last.locator, end: true);
  return end != null && compare(end) <= 0 ? found : null;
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
