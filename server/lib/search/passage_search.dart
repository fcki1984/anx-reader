part of 'fts_service.dart';

class PassagePage {
  PassagePage(this.hits, this.total, this.offset, this.byBook,
      {this.coverage = const [], this.ranking, this.keywordCounts});
  final Map<String, int>? keywordCounts;
  final String? ranking;
  final List<SearchHit> hits;
  final int total, offset;
  final Map<String, int> byBook;
  final List<Map<String, dynamic>> coverage;
  int get matchedBooks => byBook.values.where((n) => n > 0).length;
  bool get hasMore => offset + hits.length < total;
  int? get nextOffset => hasMore ? offset + hits.length : null;
  bool get complete =>
      coverage.isNotEmpty &&
      coverage.every((b) =>
          b['keywords'] == 'current' &&
          b['boundaryGaps'] != true &&
          b['gapPages'] == null &&
          (!b.containsKey('semantic') || b['semantic'] == 'current'));
}

// These references live only inside one SQLite read transaction.
class _Word {
  _Word(this.id, this.book, this.row, this.score, [this.bridge]);
  final String id, book;
  final int row;
  final double score;
  final _Bridge? bridge;
}

// A literal hit can span many paragraphs. Keep just its endpoints and
// short surrounding context until the caller asks for this result.
class _Bridge {
  _Bridge(this.first, this.last, this.start, this.end, this.pre, this.post);
  final int first, last, start, end;
  final String pre, post;
  String preview(Database db, String book) {
    final source = db.select("$_sources AND s.book_key=?", [book]).single;
    final breaks = _continuations(source);
    final group = _Section();
    for (final row in db.select("""
      SELECT entity_key,body_raw FROM fts_passages WHERE rowid BETWEEN ? AND ?
      AND book_key=? AND entity_type='passage' ORDER BY rowid
    """, [first, last, book])) {
      group.add(row, breaks);
    }
    return group.text;
  }
}

// Count every match but only materialize the requested window. This also
// bounds allocations when a single character occurs millions of times.
class _Results {
  _Results(this.offset, this.limit, {bool mixed = false})
      : words = mixed ? [] : null;
  final List<_Word>? words;
  final int offset;
  final int? limit;
  int total = 0;
  final hits = <SearchHit>[];
  final counts = <String, int>{};
  bool include(String book) {
    counts[book] = (counts[book] ?? 0) + 1;
    final position = total++;
    return words != null ||
        position >= offset && (limit == null || hits.length < limit!);
  }

  PassagePage page({String? ranking}) =>
      PassagePage(hits, total, offset, counts, ranking: ranking);
}

// Hash the complete ranking, not just this page. Length-prefixed IDs keep
// the sequence unambiguous without allocating a second copy of all keys.
class _Ranking implements Sink<Digest> {
  late Digest value;

  static String of(Iterable<String> ids) {
    final output = _Ranking();
    final digest = sha256.startChunkedConversion(output);
    for (final id in ids) {
      digest.add(utf8.encode('${id.length}:$id'));
    }
    digest.close();
    return output.value.toString();
  }

  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

int _boundary(String text, int at) =>
    at > 0 && at < text.length && (text.codeUnitAt(at) & 0xfc00) == 0xdc00
        ? at - 1
        : at;

({String pre, String match, String post}) _excerpt(
    String text, int start, int end, int radius) {
  final a = _boundary(text, math.max(0, start - radius));
  final b = _boundary(text, math.min(text.length, end + radius));
  return (
    pre: '${a > 0 ? '…' : ''}${text.substring(a, start)}',
    match: text.substring(start, end),
    post: '${text.substring(end, b)}${b < text.length ? '…' : ''}'
  );
}

String _anchor(String entity, int offset, int length, int stamp) =>
    jsonEncode([entity, offset, length, stamp]);

typedef _Anchor = ({String entity, int offset, int length, int stamp});

_Anchor? _parseAnchor(String value) {
  try {
    if (jsonDecode(value)
        case [String entity, int offset, int length, int stamp]) {
      if (offset >= 0 && length >= 0)
        return (entity: entity, offset: offset, length: length, stamp: stamp);
    }
  } on FormatException {
    return null;
  }
  return null;
}

bool _plain(String format) => const {'txt', 'md', 'markdown'}.contains(format);
Set<int> _continuations(Row source) =>
    (jsonDecode(source['continuations'] as String? ?? '[]') as List)
        .cast<int>()
        .toSet();

int? _ordinal(String id) => int.tryParse(id.substring(id.lastIndexOf('#') + 1));

// Keep the original text and offsets. Whitespace can vary in a pasted
// quotation. For unspaced phrases also allow a paragraph break in the text.
class _Phrase {
  _Phrase(String query)
      : needle = query.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  final String needle;
  static final _spaces = RegExp(r'\s+');
  static final _breaks = RegExp(r'[ \t]*[\r\n]+[ \t]*');
  static final _ideographs =
      RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]');
  late final _caseSensitive =
      _ideographs.allMatches(needle).length == needle.length;
  late final _compact = needle.contains(' ');
  late final _mustContain = _ideographs.firstMatch(needle)?[0];

  // The token stream includes each ideograph separately. A literal pair
  // is either adjacent within a row, or its second character is the first
  // token in a later row. Keep both cases, even across many hard splits or
  // blank lines. These are necessary conditions only, never final matches.
  Int64List? rowProbe(Database db) {
    final chars = _ideographs.allMatches(needle);
    final length = chars.length;
    if (length == 0) return null;
    final probes = <String>{};
    for (final (index, m) in chars.indexed) {
      if (index != 0 && index != length ~/ 2 && index != length - 1) continue;
      final a = m[0]!;
      final b = _ideographs.matchAsPrefix(needle, m.end)?[0];
      probes.add('"$a"');
      if (b != null) probes.add('("$a $b" OR ^"$b")');
    }
    int? minimum;
    String? rarest;
    for (final condition in probes) {
      final match = 'search_body : $condition';
      final count = db.select(
          'SELECT COUNT(*) AS n FROM fts_passages WHERE fts_passages MATCH ?',
          [match]).single['n'] as int;
      if (count == 0) return Int64List(0);
      if (minimum == null || count < minimum) {
        minimum = count;
        rarest = match;
      }
    }
    // For dense terms reading both neighbours of every candidate costs
    // more than streaming the book once. This changes only the read plan.
    final total = db
        .select('SELECT coalesce(sum(passage_count),0) AS n FROM fts_current')
        .single['n'] as int;
    if (minimum! * 3 >= total) return null;
    // One posting scan for the whole library. Keep just 8 bytes per row;
    // the same ordered IDs also handle interleaved books during indexing.
    final ids = Int64List(minimum);
    final stmt = db.prepare(
        'SELECT rowid FROM fts_passages WHERE fts_passages MATCH ? ORDER BY rowid');
    try {
      final rows = stmt.selectCursor([rarest]);
      var i = 0;
      while (rows.moveNext()) {
        ids[i++] = rows.current[0] as int;
      }
      return ids;
    } finally {
      stmt.dispose();
    }
  }

  // Probe at possible starts, avoiding an allocation for every line of
  // every book. Only a newline (and its indentation) may disappear in a
  // quote with no spaces. Explicit spaces must correspond to whitespace.
  Iterable<(int, int)> matches(String raw) sync* {
    if (needle.isEmpty || (_mustContain != null && !raw.contains(_mustContain)))
      return;
    final lower = _caseSensitive ? raw : raw.toLowerCase();
    final initial = needle[0];
    final length = lower.length;
    var start = 0, compared = 0;
    while ((start = lower.indexOf(initial, start)) >= 0) {
      var cursor = start + 1, i = 1;
      while (i < needle.length && cursor < length) {
        final code = lower.codeUnitAt(cursor);
        compared++;
        if (_compact && needle.codeUnitAt(i) == 32) {
          final space = _spaces.matchAsPrefix(lower, cursor);
          if (space == null) break;
          cursor = space.end;
          i++;
        } else if (needle.codeUnitAt(i) == code) {
          i++;
          cursor++;
        } else if (!_compact &&
            (code == 10 || code == 13 || code == 9 || code == 32)) {
          final line = _breaks.matchAsPrefix(lower, cursor);
          if (line == null) break;
          cursor = line.end;
        } else {
          break;
        }
      }
      if (i == needle.length) {
        yield (start, cursor);
        start = cursor;
      } else {
        start++;
      }
      // A repeated long prefix can cause quadratic rechecks. Once the same
      // section has been compared twice, search the normalized remainder
      // once with a linear-time substring matcher.
      if (compared > length * 2 && start < length) {
        yield* _remainder(lower, start);
        return;
      }
    }
  }

  Iterable<(int, int)> _remainder(String raw, int from) sync* {
    final back = List<int>.filled(needle.length, 0);
    for (var i = 1, n = 0; i < needle.length; i++) {
      final code = needle.codeUnitAt(i);
      while (n > 0 && code != needle.codeUnitAt(n)) {
        n = back[n - 1];
      }
      if (code == needle.codeUnitAt(n)) n++;
      back[i] = n;
    }
    final starts = List<int>.filled(needle.length, 0);
    var n = 0, index = 0;
    for (var i = from; i < raw.length;) {
      var code = raw.codeUnitAt(i);
      final start = i;
      if (_compact) {
        final space = _spaces.matchAsPrefix(raw, i);
        if (space != null) {
          code = 32;
          i = space.end;
        } else {
          i++;
        }
      } else if (code == 10 || code == 13 || code == 9 || code == 32) {
        final line = _breaks.matchAsPrefix(raw, i);
        if (line != null) {
          i = line.end;
          continue;
        }
        // Consume an ordinary run once, without retrying its full suffix.
        do {
          i++;
        } while (i < raw.length &&
            (raw.codeUnitAt(i) == 9 || raw.codeUnitAt(i) == 32));
      } else {
        i++;
      }
      while (n > 0 && code != needle.codeUnitAt(n)) {
        n = back[n - 1];
      }
      if (code == needle.codeUnitAt(n)) n++;
      starts[index] = start;
      index = (index + 1) % needle.length;
      if (n == needle.length) {
        yield (starts[index], i);
        n = 0;
      }
    }
  }
}

const _excerptRadius = 56;

class _Section {
  // At a streaming boundary carry enough complete rows to verify a phrase
  // which may straddle any number of hard splits and real paragraph breaks.
  int shared = 0;
  _Section suffix(int length, Set<int> continuations) {
    var i = rows.length;
    while (i > 0 && length > 0) {
      i--;
      length -= (rows[i]['body_raw'] as String)
          .replaceAll(_Phrase._spaces, '')
          .length;
    }
    final tail = _Section();
    for (final r in rows.skip(i)) {
      tail.add(r, continuations);
    }
    tail.shared = tail._text.length;
    return tail;
  }

  final rows = <Row>[];
  final starts = <int>[];
  final _text = StringBuffer();
  String get text => _text.toString();
  void add(Row r, Set<int> continuations) {
    final id = r['entity_key'] as String;
    if (rows.isNotEmpty && !continuations.contains(_ordinal(id)))
      _text.write('\n');
    starts.add(_text.length);
    rows.add(r);
    _text.write(r['body_raw']);
  }

  int rowAt(int offset) {
    var lo = 0, hi = starts.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (starts[mid] <= offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo - 1;
  }

  int end(int index) =>
      starts[index] + (rows[index]['body_raw'] as String).length;
}

// A query may begin or end outside the row containing its probe. Walk
// outward until both sides have enough non-whitespace text for the entire
// query and its excerpt. A book can be interleaved with other indexed rows.
Iterable<(int, int)> _windows(
    Database db, Row source, Int64List? probe, int needed) sync* {
  final int first = source['first_row'], last = source['last_row'];
  if (probe == null) {
    yield (first, last);
    return;
  }
  // Stop at the next probe. With a long phrase in many short rows
  // adjacent probes would otherwise keep walking the same text.
  int edge(int row, int bound) {
    if (row == bound) return row;
    final before = bound < row;
    final stmt = db.prepare("""
      SELECT rowid,body_raw FROM fts_passages WHERE rowid BETWEEN ? AND ?
      AND book_key=? AND entity_type='passage' ORDER BY rowid ${before ? 'DESC' : 'ASC'}
    """);
    try {
      final rows = stmt.selectCursor([
        before ? bound : row + 1,
        before ? row - 1 : bound,
        source['book_key']
      ]);
      var left = needed;
      while (rows.moveNext()) {
        final r = rows.current;
        left -=
            (r['body_raw'] as String).replaceAll(_Phrase._spaces, '').length;
        if (left <= 0) return r['rowid'] as int;
      }
      return bound;
    } finally {
      stmt.dispose();
    }
  }

  final begin = lowerBound<int>(probe, first);
  if (begin == probe.length || probe[begin] > last) return;
  final stop =
      last >= probe.last ? probe.length : lowerBound<int>(probe, last + 1);
  if ((stop - begin) * 3 >= source['passage_count']) {
    yield (first, last);
    return;
  }
  var start = edge(probe[begin], first);
  for (int i = begin + 1; i < stop; i++) {
    final prev = probe[i - 1], id = probe[i];
    // Both probes already need a neighbour on either side, so their
    // windows meet if there are at most two rows in between.
    if (id <= prev + 3) continue;
    final right = edge(prev, id);
    if (id <= right + 1) continue;
    final left = edge(id, right);
    if (left > right + 1) {
      yield (start, right);
      start = left;
    }
  }
  yield (start, edge(probe[stop - 1], last));
}

// Only resolve real hits. Sparse references are published with the edition
// and cascade away on replacement, leaving unmodified FTS scoring columns.
String _chapter(Database db, String key, Row row) {
  final label = row['chapter_raw'] as String;
  if (label.length < 256 || !label.endsWith('…')) return label;
  final full = db.select("""
    SELECT p.chapter_raw FROM fts_chapter_starts c
    JOIN fts_passages p ON p.rowid=c.first_row AND p.book_key=c.book_key
      AND p.section_index=c.section_index AND p.entity_type='passage'
    WHERE c.book_key=? AND c.section_index=?
  """, [key, row['section_index']]).firstOrNull?['chapter_raw'] as String?;
  return full != null && chapterPreview(full) == label ? full : label;
}

Iterable<_Section> _sections(Database db, Row source,
    {int? section, int? overlap, Int64List? probe}) sync* {
  final stmt = db.prepare("""
    SELECT rowid,entity_key,body_raw,section_index,section_total,chapter_raw,locator
    FROM fts_passages WHERE rowid BETWEEN ? AND ? AND book_key=?
      AND entity_type='passage' ${section == null ? '' : 'AND section_index=?'} ORDER BY rowid
  """);
  try {
    late final continuations = _continuations(source);
    final plain = _plain(source['format']);
    for (final (start, end)
        in _windows(db, source, probe, (overlap ?? 0) + _excerptRadius + 1)) {
      final cursor = stmt.selectCursor(
          [start, end, source['book_key'], if (section != null) section]);
      var group = _Section();
      while (cursor.moveNext()) {
        final r = cursor.current;
        if (group.rows.isNotEmpty &&
            !plain &&
            r['section_index'] != group.rows.last['section_index']) {
          yield group;
          group = _Section();
        } else if (overlap != null &&
            group._text.length - group.shared >= math.max(65536, overlap)) {
          yield group;
          group = group.suffix(overlap, continuations);
        }
        group.add(r, continuations);
      }
      if (group.rows.isNotEmpty) yield group;
    }
  } finally {
    stmt.dispose();
  }
}

const _sources = """
  SELECT s.*,b.title,lower(b.format) format,z.continuations,bl.rel_path FROM fts_current s
    JOIN books b ON b.book_key=s.book_key
    JOIN blobs bl ON bl.sha256=s.file_sha256
    LEFT JOIN fts_boundaries z ON s.book_key=z.book_key
  WHERE s.passage_count>0
""";

// Relaxed FTS uses independent CJK bigrams and word prefixes. A question
// need not occur verbatim for one of its search terms to straddle a split.
class _BridgeTerms {
  _BridgeTerms(String expression) {
    for (final m in RegExp(r'"([^"]+)"(\*?)').allMatches(expression)) {
      final value = m[1]!;
      if (m[2] == '*') {
        prefixes.add(value);
      } else if (value.contains(' ')) {
        pairs.add(value.replaceAll(' ', ''));
      }
    }
  }
  final pairs = <String>{}, prefixes = <String>{};
  bool get isEmpty => pairs.isEmpty && prefixes.isEmpty;
  static final _word = RegExp(r'[\p{L}\p{M}\p{N}_]', unicode: true);

  Iterable<(int, int)> matches(_Section group, String text) sync* {
    for (final boundary in group.starts.skip(1)) {
      var left = boundary;
      if (text[left - 1] == '\n') left--;
      if (left == 0) continue;
      final start = _boundary(text, left - 1);
      final end =
          boundary + ((text.codeUnitAt(boundary) & 0xfc00) == 0xd800 ? 2 : 1);
      if (pairs.isNotEmpty &&
          end <= text.length &&
          pairs.contains(
              text.substring(start, left) + text.substring(boundary, end))) {
        yield (start, end);
      }
      if (prefixes.isEmpty || left != boundary) continue;
      int word = left;
      while (word > 0) {
        final a = _boundary(text, word - 1);
        final char = text.substring(a, word);
        if (!_word.hasMatch(char) || FtsSearchService._cjkCharRe.hasMatch(char))
          break;
        word = a;
      }
      if (word == left) continue;
      for (final prefix in prefixes) {
        final to = word + prefix.length;
        if (to > left &&
            to <= text.length &&
            text.substring(word, to).toLowerCase() == prefix) {
          yield (word, to);
          break;
        }
      }
    }
  }
}

void _literal(Database db, _Results results, String query, String? book,
    {Set<String>? exclude,
    Map<String, int>? indexed,
    double? maxProgressRatio,
    String? relaxedExpression}) {
  final terms = _BridgeTerms(relaxedExpression ?? '');
  final phrase = _Phrase(query);
  final scoped = book != null && book.isNotEmpty;
  final probe = scoped || !terms.isEmpty ? null : phrase.rowProbe(db);
  if (probe != null && probe.isEmpty) return;
  for (final source in db.select(
      "$_sources ${scoped ? 'AND s.book_key=?' : ''} ORDER BY s.book_key",
      [if (scoped) book])) {
    final key = source['book_key'] as String;
    // The append pass deduplicates by the first row of each match. If
    // every physical row is already present it cannot add any result.
    if (indexed?[key] == source['last_row'] - source['first_row'] + 1) continue;
    var tail = 0;
    for (final group
        in _sections(db, source, overlap: phrase.needle.length, probe: probe)) {
      final text = group.text;
      // Preserve the same non-overlapping occurrence order as searching
      // the entire section, even for repetitive phrases such as 'aaaa'.
      final skip = math.max(0, group.shared - tail);
      tail = text.length - skip;
      Iterable<(int, int)> matches() sync* {
        for (final (x, y) in phrase.matches(text.substring(skip))) {
          tail = text.length - y - skip;
          yield (x + skip, y + skip);
        }
        if (!terms.isEmpty) yield* terms.matches(group, text);
      }

      for (final (start, end) in matches()) {
        final at = group.rowAt(start);
        final row = group.rows[at];
        final id = row['entity_key'] as String;
        if (exclude != null && !exclude.add(id)) continue;
        if (maxProgressRatio != null &&
            row['section_index'] >
                (maxProgressRatio * (row['section_total'] as int)).ceil())
          continue;
        if (!results.include(key)) continue;
        final hit = _excerpt(text, start, end, _excerptRadius);
        final offset = start - group.starts[at];
        if (results.words != null) {
          results.words!.add(_Word(
              id,
              key,
              row['rowid'],
              0,
              _Bridge(row['rowid'], group.rows[group.rowAt(end - 1)]['rowid'],
                  offset, offset + end - start, hit.pre, hit.post)));
          continue;
        }
        results.hits.add(SearchHit(
            entityType: 'passage',
            entityKey: id,
            bookKey: key,
            title: source['title'],
            anchor: _anchor(id, offset, end - start, source['indexed_at_ms']),
            matchOffset: offset,
            fileSha256: source['file_sha256'],
            format: source['format'],
            pdfRevision: source['revision'],
            locator: row['locator'],
            chapter: _chapter(db, source['book_key'], row),
            sectionIndex: row['section_index'],
            sectionTotal: row['section_total'],
            rank: 0,
            snippetPre: hit.pre,
            snippetMatch: hit.match,
            snippetPost: hit.post,
            preview: text.substring(
                group.starts[at], group.end(group.rowAt(end - 1)))));
      }
    }
  }
}

void _chats(Database db, _Results results, String query, String? book) {
  final scoped = book != null && book.isNotEmpty;
  final stmt = db.prepare("""
    SELECT a.session_id,a.book_key,a.title,a.payload_json,a.server_seq,b.title book_title
    FROM ai_sessions a LEFT JOIN books b ON a.book_key=b.book_key
    WHERE a.is_deleted=0 AND (b.is_deleted=0 OR coalesce(a.book_key,'')='')
    ${scoped ? 'AND a.book_key=?' : ''} ORDER BY a.server_seq DESC,a.session_id
  """);
  try {
    final cursor = stmt.selectCursor([if (scoped) book]);
    while (cursor.moveNext()) {
      final row = cursor.current;
      final id = row['session_id'] as String,
          key = row['book_key'] as String? ?? '';
      final title = row['title'] as String;
      Map<String, dynamic> session = {};
      try {
        final payload = jsonDecode(row['payload_json']);
        if (payload is Map<String, dynamic>) session = payload;
      } on FormatException {/* The stored title is still searchable. */}
      final data = conversationHits(session, query,
          title: title, revision: row['server_seq']);
      for (final (n, c) in data.indexed) {
        if (!results.include(key)) continue;
        results.hits.add(SearchHit(
            entityType: 'ai_session',
            entityKey: id,
            bookKey: key,
            title: title,
            chapter: row['book_title'] ?? '全局伴读',
            locator: id,
            conversation: c,
            matchOffset: (c['pre'] as String).length,
            anchor: jsonEncode([id, c['messageId'], c['start'], n]),
            snippetPre: c['pre'],
            snippetMatch: c['match'],
            snippetPost: c['post'],
            preview: '${c['pre']}${c['match']}${c['post']}',
            sectionIndex: 0,
            sectionTotal: 1,
            rank: 0));
      }
    }
  } finally {
    stmt.dispose();
  }
}

Row? _anchorRow(Database db, Row source, String id) => db.select("""
  SELECT entity_key,body_raw,section_index,locator FROM fts_passages
    WHERE rowid BETWEEN ? AND ? AND entity_type='passage' AND book_key=? AND entity_key=?
""", [
      source['first_row'],
      source['last_row'],
      source['book_key'],
      id
    ]).firstOrNull;

SearchHit? _neighbor(Database db, Row source, _Anchor anchor, int direction) {
  final current = _anchorRow(db, source, anchor.entity);
  if (current == null) return null;
  final group = _sections(db, source,
          section: _plain(source['format']) ? null : current['section_index'])
      .firstOrNull;
  if (group == null) return null;
  final i = group.rows.indexWhere((r) => r['entity_key'] == anchor.entity);
  if (i < 0 || anchor.offset >= (current['body_raw'] as String).length)
    return null;
  final start = group.starts[i] + anchor.offset;
  final end = start + anchor.length;
  final text = group.text;
  if (end < start || end > text.length) return null;
  int a, b;
  if (direction < 0) {
    b = text.lastIndexOf('\n', start);
    while (true) {
      if (b <= 0) return null;
      a = text.lastIndexOf('\n', b - 1) + 1;
      if (text.substring(a, b).trim().isNotEmpty) break;
      b = a - 1;
    }
  } else {
    a = text.indexOf('\n', end);
    while (true) {
      if (a < 0 || a + 1 >= text.length) return null;
      a++;
      b = text.indexOf('\n', a);
      if (b < 0) b = text.length;
      if (text.substring(a, b).trim().isNotEmpty) break;
      a = b;
    }
  }
  final at = group.rowAt(a);
  final row = group.rows[at];
  final body = text.substring(a, b);
  return SearchHit(
      entityType: 'passage',
      entityKey: row['entity_key'],
      bookKey: source['book_key'],
      title: source['title'],
      format: source['format'],
      pdfRevision: source['revision'],
      fileSha256: source['file_sha256'],
      chapter: _chapter(db, source['book_key'], row),
      locator: row['locator'],
      sectionIndex: row['section_index'],
      sectionTotal: row['section_total'],
      snippetPre: '',
      snippetMatch: '',
      snippetPost: body,
      preview: body,
      anchor: _anchor(row['entity_key'], a - group.starts[at], b - a,
          source['indexed_at_ms']),
      rank: 0);
}

// The previous splitter could only break a line after 1,200 UTF-16 units.
// Where no such boundary exists, every separator is known without reopening
// the file. Other editions stay searchable and are queued for explicit repair.
void _classifyLegacyBoundaries(Database db) {
  final stmt = db.prepare("""
    SELECT body_raw,section_index FROM fts_passages
      WHERE rowid BETWEEN ? AND ? AND entity_type='passage' AND book_key=?
      ORDER BY rowid
  """);
  try {
    for (final source in db.select("""
        SELECT s.book_key, x.format, x.first_row, x.last_row FROM fts_book_status s
        JOIN fts_sources x ON x.kind='passage' AND x.id=s.book_key
        LEFT JOIN fts_boundaries c ON c.book_key=s.book_key
        LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
        WHERE c.book_key IS NULL AND x.limited=0 AND e.reason IS NULL
    """)) {
      final cursor = stmt.selectCursor(
          [source['first_row'], source['last_row'], source['book_key']]);
      int? previous;
      var uncertain = false;
      while (cursor.moveNext()) {
        final row = cursor.current;
        if (previous != null &&
            (previous == row['section_index'] || _plain(source['format']))) {
          uncertain = true;
          break;
        }
        final body = row['body_raw'] as String;
        previous = body.length == 1200 ? row['section_index'] : null;
      }
      if (!uncertain)
        db.execute("INSERT OR IGNORE INTO fts_boundaries VALUES (?, '[]')",
            [source['book_key']]);
    }
  } finally {
    stmt.dispose();
  }
}
