import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';

const bookRecordFields = {
  'book_id': {
    'type': 'integer',
    'description':
        'Exact local book ID. Omit for the attached book. For other books, ask the reader for the ID or an unambiguous title.'
  },
  'scope': {
    'type': 'string',
    'enum': ['book', 'library'],
    'description':
        'Use library only for explicit all-books requests. Never guess a missing book.'
  },
  'from': {'type': 'string', 'description': 'Inclusive ISO date or timestamp.'},
  'to': {'type': 'string', 'description': 'Inclusive ISO date or timestamp.'},
  'limit': {'type': 'integer'},
  'offset': {
    'type': 'integer',
    'description': 'Use nextOffset with unchanged filters for another page.'
  },
};

class BookRecordsInput {
  const BookRecordsInput(
      {this.bookId,
      this.library = false,
      this.from,
      this.to,
      this.limit,
      this.offset = 0});
  final int? bookId, limit;
  final int offset;
  final bool library;
  final DateTime? from, to;

  factory BookRecordsInput.parse(Map<String, dynamic> json,
      {Set<String> extra = const {}}) {
    if (json.keys.any((key) =>
        !bookRecordFields.containsKey(key) &&
        key != 'bookId' &&
        !extra.contains(key))) {
      throw const FormatException(
          'Unknown filter. Clarify the requested book.');
    }
    final id = json['book_id'] ?? json['bookId'];
    if (['book_id', 'bookId'].any((key) =>
            json.containsKey(key) &&
            (json[key] is! int || json[key] != id || json[key] <= 0)) ||
        (json.containsKey('scope') &&
            !const ['book', 'library'].contains(json['scope'])) ||
        (id != null && json['scope'] == 'library')) {
      throw const FormatException(
          'Invalid or conflicting book scope. Ask which book to use.');
    }
    DateTime? date(String key) {
      final value = json[key];
      if (value == null) return null;
      final date = DateTime.parse(value as String).toLocal();
      if (value.length == 10 &&
          date.toIso8601String().substring(0, 10) != value) {
        throw const FormatException('Invalid calendar date.');
      }
      if (key == 'to' && value.length == 10) {
        return DateTime(date.year, date.month, date.day + 1)
            .subtract(const Duration(microseconds: 1));
      }
      return date;
    }

    final from = date('from'), to = date('to');
    final offset = json['offset'] ?? 0;
    if ((from != null && to != null && from.isAfter(to)) ||
        offset is! int ||
        offset < 0) {
      throw const FormatException('Invalid date range or offset.');
    }
    return BookRecordsInput(
        bookId: id as int?,
        library: json['scope'] == 'library',
        from: from,
        to: to,
        limit: json['limit'] as int?,
        offset: offset);
  }

  /// A model argument cannot expand a single-book request into a library scan.
  Future<Book?> resolve(
      {int? attached, required bool discussion, String? readerQuery}) async {
    final query = readerIntent(readerQuery);
    final booksRequested = readerBookSelection(readerQuery);
    final restricted = RegExp(
            r'(?:不要?|別|别|禁止|排除|無需|无需).{0,8}(?:跨[书書]|全[库庫]|[书書]架|其他|所有|全部|各本|每本)|只.{0,4}(?:本|[这這]本)[书書]|'
            r"this book only|\b(?:not|never|except|exclude|avoid|don['’]t)\b.{0,24}(?:other books|all (?:my )?books|library|bookshelf|across books)",
            caseSensitive: false)
        .hasMatch(query);
    final allBooks = !restricted &&
        !booksRequested.limited &&
        booksRequested.excludedIds.isEmpty &&
        booksRequested.excludedTitles.isEmpty &&
        RegExp(
                r'跨[书書]|全[库庫]|全[书書]架|(?:所有|全部|各本|每本)(?:的|的?藏|的?图|的?圖)?[书書]|'
                r'\b(?:across books|all (?:my )?books|whole library|entire bookshelf)\b',
                caseSensitive: false)
            .hasMatch(query);
    final titles = booksRequested.titles;
    final selectedBooks = titles.length > 1 ||
        RegExp(r'(?:其他|不同|多本|几本|幾本|多部|两本|兩本).{0,3}[书書]|\bother books\b',
                caseSensitive: false)
            .hasMatch(query);
    if (library) {
      if (discussion || !allBooks || bookId != null) {
        throw StateError(
            'Library access requires an explicit cross-book request.');
      }
      return null;
    }
    final id = bookId ?? attached;
    if (id == null ||
        id <= 0 ||
        (discussion && id != attached) ||
        booksRequested.excludedIds.contains('$id') ||
        (!allBooks &&
            booksRequested.ids.isNotEmpty &&
            !booksRequested.ids.contains('$id')) ||
        (attached != null &&
            attached != id &&
            (restricted || !(allBooks || selectedBooks))) ||
        (attached == null &&
            RegExp(r'本[书書]|[这這]本[书書]|\bthis book\b', caseSensitive: false)
                .hasMatch(query))) {
      throw StateError(
          'Ask which book to use. Do not retry across the library.');
    }
    final books = await bookDao.selectBooksByIds([id]);
    if (books.length != 1) {
      throw StateError('Book unavailable. Ask which book to use.');
    }
    final book = books.single;
    if (booksRequested.excludedTitles.any(book.title.contains)) {
      throw StateError('Book explicitly excluded.');
    }
    if (allBooks) return book;
    final named =
        titles.where((title) => book.title.contains(title)).firstOrNull;
    if (titles.isNotEmpty && named == null) {
      throw StateError('Book does not match the requested title.');
    }
    if (attached != id && !booksRequested.ids.contains('$id')) {
      // A local ID chosen by a model is not a reader selection. With no
      // attachment the question itself must identify the book.
      final name = named ?? book.title.trim();
      if (name.isEmpty ||
          (named == null &&
              !query.toLowerCase().contains(name.toLowerCase()))) {
        throw StateError('Ask for the book title or local book ID.');
      }
      final matches =
          await bookDao.searchBooks(name, field: BookSearchField.title);
      if (matches.length > 1 &&
          (book.author.isEmpty ||
              !query.contains(book.author) ||
              matches.where((b) => b.author == book.author).length != 1)) {
        throw StateError(
            'Ambiguous title. Ask for the author or local book ID.');
      }
    }
    return book;
  }
}

/// Quoted lookup terms are not permission to broaden a search.
String _outsideQuotes(String? query) => (query ?? '').replaceAll(
    RegExp(
        r'''“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|`[^`]*`|(?<![A-Za-z])'[^']+'(?![A-Za-z])'''),
    ' ');

String readerIntent(String? query) =>
    _outsideQuotes(query).replaceAll(RegExp(r'《[^》]*》'), ' ');

/// An excluded book is never permission, even if another clause asks
/// for a full-library lookup. Quoted passages cannot grant access.
({
  bool limited,
  Set<String> ids,
  Set<String> excludedIds,
  Set<String> titles,
  Set<String> excludedTitles
}) readerBookSelection(String? query) {
  final ids = <String>{}, excludedIds = <String>{};
  final titles = <String>{}, excludedTitles = <String>{};
  // Preserve punctuation and negations that are part of the title itself.
  final names = <String>[];
  final title = RegExp(r'《([^》]+)》');
  final text = _outsideQuotes(query).replaceAllMapped(title, (match) {
    names.add(match[1]!.trim());
    return '《${names.length - 1}》';
  });
  final only = RegExp(r'只(?:查|看|用|搜)|\b(?:only|just)\b', caseSensitive: false);
  final clauses = text.split(RegExp(
      r'[，,;；。.!！?？\n]|(?<=[0-9》])\s*(?=' '${only.pattern})',
      caseSensitive: false));
  final denied = RegExp(
      r'不要|不(?:得|准|許|许|可|能|用|读|讀|看|查|搜|检|檢|含|包括|包含)|别|別|排除|禁止|除(?:了|去|外)|跳[过過]|忽略|無需|无需|'
      r"\b(?:not|never|except|excluding|exclude|avoid|skip|without|don['’]t)\b",
      caseSensitive: false);
  final id =
      RegExp(r'(?:#|\bID\s*|[书書][号號]\s*)([1-9][0-9]*)', caseSensitive: false);
  var reject = false, limited = false;
  for (var clause in clauses) {
    final marker = only.firstMatch(clause);
    final selection = marker == null ? null : clause.substring(marker.end);
    // Punctuation can separate items in a single exclusion list. Require
    // an explicit new selection before interpreting more items as grants.
    if (denied.hasMatch(clause)) {
      reject = true;
    } else if (selection != null &&
        (id.hasMatch(selection) || title.hasMatch(selection))) {
      reject = false;
      limited = true;
      clause = selection;
      ids.clear();
      titles.clear();
    }
    final intent = clause.replaceAll(title, ' ');
    (reject ? excludedIds : ids)
        .addAll(id.allMatches(intent).map((m) => m[1]!));
    (reject ? excludedTitles : titles).addAll(title
        .allMatches(clause)
        .map((m) => names[int.parse(m[1]!)])
        .where((t) => t.isNotEmpty));
  }
  ids.removeAll(excludedIds);
  titles.removeAll(excludedTitles);
  return (
    limited: limited,
    ids: ids,
    excludedIds: excludedIds,
    titles: titles,
    excludedTitles: excludedTitles
  );
}
