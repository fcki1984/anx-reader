import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';

const bookRecordFields = {
  'book_id': {
    'type': 'integer',
    'description': 'Exact local book ID. Omit for the attached book.'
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
    final restricted = RegExp(
            r'(?:不要?|别|別|无需|無需|禁止|排除).{0,6}(?:跨[书書]|全[库庫]|[书書]架|其他|所有)|只(?:查|看|用)?(?:本|[这這]本)[书書]|'
            r'this book only|(?:not|except|exclude|avoid).{0,12}(?:other books|all books|library)',
            caseSensitive: false)
        .hasMatch(query);
    final allBooks = RegExp(
            r'跨[书書]|全[库庫]|全[书書]架|(?:所有|全部|各本|每本)(?:的|的?藏|的?图|的?圖)?[书書]|'
            r'\b(?:across books|all (?:my )?books|whole library|entire bookshelf)\b',
            caseSensitive: false)
        .hasMatch(query);
    final titles = RegExp(r'《([^》]+)》')
        .allMatches(readerQuery ?? '')
        .map((m) => m[1]!.trim())
        .toSet();
    final selectedBooks = titles.length > 1 ||
        RegExp(r'(?:其他|不同|多本|几本|幾本|多部|两本|兩本).{0,3}[书書]|\bother books\b',
                caseSensitive: false)
            .hasMatch(query);
    if (library) {
      if (discussion || restricted || !allBooks || bookId != null) {
        throw StateError(
            'Library access requires an explicit cross-book request.');
      }
      return null;
    }
    final id = bookId ?? attached;
    if (id == null ||
        id <= 0 ||
        (discussion && id != attached) ||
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
    if (titles.isNotEmpty && !allBooks) {
      final candidates = titles.where((title) => book.title.contains(title));
      if (candidates.isEmpty) {
        throw StateError('Book does not match the requested title.');
      }
      if (attached == id) return book;
      final matches = await bookDao.searchBooks(candidates.first,
          field: BookSearchField.title);
      final explicitId =
          RegExp('(?:#|ID\\s*)$id(?![0-9])', caseSensitive: false)
              .hasMatch(query);
      if (!explicitId &&
          matches.length > 1 &&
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
String readerIntent(String? query) => (query ?? '').replaceAll(
    RegExp(r'“[^”]*”|「[^」]*」|『[^』]*』|《[^》]*》|"[^"]*"|`[^`]*`'), ' ');
