import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'book_index.dart';
import 'local_index.dart';
import 'model_install.dart';

enum ReaderSearchMode { keyword, semantic }

enum SemanticStatus {
  ready,
  disabled,
  missingModel,
  missingFile,
  incomplete,
  editionChanged,
  modelChanged,
  unavailable,
}

typedef SemanticIndexInfo = ({
  SemanticStatus status,
  LocalModel? model,
  int done,
  int total,
});

class SemanticUnavailable implements Exception {
  const SemanticUnavailable();
}

/// A page of results belongs to one immutable edition. Only keep IDs for
/// remaining literal matches so a common word in a long book stays cheap.
class ReaderMatches {
  ReaderMatches._(this.key, this.passages, this._remaining,
      [this._joined = const {}, this.nameMatch]);

  /// When present, the first two hits are a possible reference and the
  /// literal name, respectively. A result limit of one omits the latter.
  final String? nameMatch;
  final String key;
  final List<BookPassage> passages;
  final List<int> _remaining;
  final Set<int> _joined;
  bool get hasMore => _remaining.isNotEmpty;

  Future<List<PassageContext>> context() =>
      BookIndex.instance.adjacent(key, passages, _joined);

  // Checking the switch must not extract text, build an index or run a model.
  static Future<SemanticIndexInfo> semanticIndex(Book book,
      {Future<LocalModel?> Function() model = selectedLocalModel}) async {
    LocalModel? local;
    int total = 0, done = 0;
    SemanticIndexInfo snapshot(SemanticStatus status) =>
        (status: status, model: local, done: done, total: total);
    try {
      if (book.isDeleted || !await File(book.fileFullPath).exists()) {
        return snapshot(SemanticStatus.missingFile);
      }
      local = await model();
      if (local == null) {
        final prefs =
            LibraryWorkspace.open(await SharedPreferences.getInstance());
        return snapshot(prefs.getBool(localSemanticKey) == false
            ? SemanticStatus.disabled
            : SemanticStatus.missingModel);
      }
      final index = BookIndex.instance;
      final key = await index.fileKey(book);
      final info = (await index.inventory(bookId: book.id))[book.id];
      if (info == null) return snapshot(SemanticStatus.incomplete);
      if (key != '${book.id}:${info.fingerprint}') {
        return snapshot(SemanticStatus.editionChanged);
      }
      if (book.isPdf && !await index.pdfSourcesCurrent(key)) {
        return snapshot(SemanticStatus.incomplete);
      }
      total = info.total;
      final count = info.models[local.key];
      if (count == null && info.models.isNotEmpty) {
        return snapshot(SemanticStatus.modelChanged);
      }
      done = count ?? 0;
      return snapshot(total > 0 && done == total
          ? SemanticStatus.ready
          : SemanticStatus.incomplete);
    } catch (_) {
      local = null;
      return snapshot(SemanticStatus.unavailable);
    }
  }

  static Future<bool> semanticReady(Book book,
          {Future<LocalModel?> Function() model = selectedLocalModel}) async =>
      (await semanticIndex(book, model: model)).status == SemanticStatus.ready;

  static Future<bool> _complete(String key, LocalModel model) async {
    final stats = await BookIndex.instance.stats(key, model.key);
    return stats.done > 0 && stats.done == stats.total;
  }

  static Future<List<BookPassage>> _inResultOrder(
      String key, List<int> ids, Set<int> joined) async {
    final hits = await BookIndex.instance.byIds(key, ids, joined: joined);
    final byId = {for (final p in hits) p.id: p};
    return [for (final id in ids) byId[id]!];
  }

  Future<void> more() async {
    final ids = _remaining.take(20).toList();
    if (ids.isEmpty) return;
    final page = await _inResultOrder(key, ids, _joined);
    _remaining.removeRange(0, ids.length);
    passages.addAll(page);
  }

  // Check possible subjects at clause boundaries and after a question or
  // reporting phrase. Use the book to decide which prefixes are actual
  // matches. Do not segment arbitrary character pairs throughout a sentence.
  static final _nameStart = RegExp(
    r'(?<=^|[，。！？、：；“「\s]|请问|為什麼|为什么|为何|為何|怎么|怎麼|何时|到底|究竟|书中|文中|提到|关于|说|說|让|讓|认为|觉得|是|有关|所謂)(?=[一-鿿]{2})',
  );
  static final _alternative = RegExp(
    r'(?<=^|[，。！？、：；“「\s]|名叫|叫做|叫|由|遇到|提到|看见|是|让|讓)(?=([一-鿿]{2,4}))',
  );
  static final _latinName = RegExp(r'\b[A-Z][a-z]{2,}\b');
  static final _han = RegExp(r'[一-鿿]{2,4}');
  static final _leadingWords =
      RegExp(r'^(?:是)?(?:为什么|為什麼|为何|如何|怎么|怎样|是否|何时|什么时候|最后|真的|究竟|到底|有没有|\s)');
  static final _nonSubject = RegExp(
      r'^(?:在|从|向|把|被|以|为|对于|如果|因为|所以|但是|这样|这些|那些|有人|有些|人们|大家|他们|她们|什么|谁是|我们)');
  static final _reference = RegExp(
    r'^(?:[他她](?!们)|[一-鿿]{2})(?=[一-鿿])|^(?:the )?(he|she|[a-z]{3,})\b',
    caseSensitive: false,
    multiLine: true,
  );

  static Iterable<String> _subjects(String query) sync* {
    for (final m in _nameStart.allMatches(query)) {
      // Consume leading question/time markers before taking a short name.
      // Looking at the first four characters alone can cut the name in half.
      final rest = query.substring(m.end).replaceFirst(_leadingWords, '');
      final word = _han.matchAsPrefix(rest)?[0];
      if (word == null) continue;
      // Question words, prepositions and pronouns can occur in many unrelated
      // passages. In particular, "有人" and "有些" are not competing names.
      if (_leadingWords.hasMatch(word) || _nonSubject.hasMatch(word)) {
        continue;
      }
      for (int n = word.length; n >= 2; n--) {
        yield word.substring(0, n);
      }
    }
    for (final m in _latinName.allMatches(query)) {
      yield m[0]!;
    }
  }

  static bool _hasAlternative(String subject, String text) {
    // At a word boundary or after punctuation. Chinese two-character
    // names otherwise often match parts of an unrelated word.
    final chinese = _han.hasMatch(subject);
    final alternatives = chinese
        ? _alternative.allMatches(text).map((m) => m[1]!)
        : _latinName.allMatches(text).map((m) => m[0]!);
    for (final word in alternatives) {
      if (!chinese && word.length != subject.length) {
        // Only a single internal insertion/deletion with the same initial.
        // A shared prefix on its own is too weak.
        final (short, long) =
            word.length < subject.length ? (word, subject) : (subject, word);
        if (long.length == short.length + 1 &&
            long[0] == short[0] &&
            !long.startsWith(short)) {
          var i = 1;
          while (long[i] == short[i]) {
            i++;
          }
          if (long.substring(i + 1) == short.substring(i)) return true;
        }
        continue;
      }
      if (word.length < subject.length) continue;
      var differences = 0;
      for (var i = 0; i < subject.length; i++) {
        if (subject[i] != word[i]) differences++;
      }
      if (differences == 1 ||
          (!chinese &&
              differences == 2 &&
              subject.length >= 4 &&
              word.startsWith(subject.substring(0, 2)))) {
        return true;
      }
    }
    return false;
  }

  /// A spelling conflict alone is not evidence. Require an
  /// unambiguous subject and a local reference within the same chapter.
  static Future<({String name, BookPassage identity, BookPassage neighbor})?>
      _linkEvidence(String key, String query, List<BookPassage> ranked) async {
    if (ranked.length < 3 || query.length > 200 || query.length < 4) {
      return null;
    }
    final first = ranked.first;
    final candidates = <String, BookPassage>{};
    for (final name in _subjects(query)) {
      final Pattern pattern = _han.hasMatch(name)
          ? name
          : RegExp(r'\b' + RegExp.escape(name) + r'\b');
      if (first.text.contains(pattern) ||
          candidates.keys.any((prev) => prev.startsWith(name))) {
        continue;
      }
      final matches = ranked.skip(1).where((p) => p.text.contains(pattern));
      if (matches.length != 1 || !_hasAlternative(name, first.text)) continue;
      candidates[name] = matches.single;
    }
    if (candidates.length != 1) return null;
    final subject = candidates.keys.single;
    final intro = candidates.values.single;
    if (intro.chapterId == null) return null;
    final action = query
        .substring(query.indexOf(subject) + subject.length)
        .replaceFirst(_leadingWords, '')
        .replaceFirst(RegExp(r'[吗呢?？]+$'), '')
        .trim();
    if (action.length >= 2 && intro.text.contains(action)) return null;

    bool linked(BookPassage p) {
      if ((p.id! - intro.id!).abs() != 1 || p.chapterId != intro.chapterId) {
        return false;
      }
      for (final m in _reference.allMatches(p.text)) {
        final word = (m[1] ?? m[0]!).toLowerCase();
        if (const {'他', '她', 'he', 'she'}.contains(word) ||
            (word != subject.toLowerCase() &&
                intro.text.toLowerCase().contains(word))) {
          return true;
        }
      }
      return false;
    }

    // When the competing spelling and the requested name lead the list,
    // verify both neighbours even if the answer fell outside the top five.
    // Avoid a second vector search or extra snippets in the tool response.
    Iterable<BookPassage> neighbours = ranked;
    if (intro == ranked[1]) {
      try {
        final adjacent =
            await BookIndex.instance.adjacent(key, [intro], const {});
        neighbours = adjacent.map((entry) => entry.passage);
      } catch (_) {
        return null;
      }
    }
    final hits = neighbours.where(linked);
    if (hits.length != 1) return null;
    final event = hits.single;
    if (event.id == ranked.first.id) return null;
    return (name: subject, identity: intro, neighbor: event);
  }

  static Future<ReaderMatches> _chatPage(ReaderMatches exact, String query,
      List<BookPassage> ranked, int limit) async {
    final link = exact.passages.isEmpty
        ? await _linkEvidence(exact.key, query, ranked)
        : null;
    final merged = <String, BookPassage>{};
    // A joined quote has a different locator from either indexed half.
    // Substitute the complete quote before deduplicating the results.
    final literal = <int, BookPassage>{};
    for (final p in exact.passages) {
      final id = p.id!;
      literal[id] = p;
      if (exact._joined.contains(id)) literal[id + 1] = p;
    }
    for (final p in [
      ...exact.passages.take(1),
      if (link != null) ...[link.neighbor, link.identity],
      ...ranked,
      ...exact.passages
    ]) {
      final hit = literal[p.id] ?? p;
      merged[hit.locator] = hit;
    }
    return ReaderMatches._(exact.key, merged.values.take(limit).toList(), [],
        exact._joined, link?.name);
  }

  /// In a conversation, preserve exact matches (even across two chunks)
  /// while using local rank fusion for the remaining evidence. Manual search
  /// continues to honor the reader's explicit mode.
  static Future<({ReaderMatches matches, String mode})> forChat(
      Book book, String input,
      {required int limit,
      Future<LocalModel?> Function() model = selectedLocalModel,
      Future<List<double>> Function(LocalModel, String)? encode}) async {
    final exact =
        await find(book, input, ReaderSearchMode.keyword, limit: limit);
    final index = BookIndex.instance;
    try {
      final local = await model();
      if (local != null && await _complete(exact.key, local)) {
        const timeout = Duration(seconds: 6);
        final vector = encode == null
            ? await LocalIndex.instance
                .encodeQuery(local, input.trim(), timeout: timeout)
            : await encode(local, input.trim()).timeout(timeout);
        final ranked = await index.searchLocal(
            exact.key, input.trim(), local.key, vector,
            limit: limit < 8 ? 8 : limit + 1,
            preferSemantic: exact.passages.isEmpty);
        final page = await _chatPage(exact, input.trim(), ranked, limit);
        return (matches: page, mode: 'hybrid');
      }
    } catch (_) {
      // A broken or unavailable encoder cannot disable literal lookup.
    }
    if (exact.passages.isNotEmpty) return (matches: exact, mode: 'keyword');
    final words = await index.search(book, input, limit: limit);
    return (
      matches: await _chatPage(exact, input.trim(), words, limit),
      mode: 'lexical'
    );
  }

  static Future<ReaderMatches> find(
      Book book, String input, ReaderSearchMode mode,
      {int limit = 20,
      String? question,
      Future<LocalModel?> Function() model = selectedLocalModel,
      Future<List<double>> Function(LocalModel, String)? encode}) async {
    final query = input.trim();
    if (query.isEmpty || limit <= 0) throw ArgumentError.value(input);
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    if (mode == ReaderSearchMode.keyword) {
      final result = await index.literal(key, query, question: question);
      final ids = result.ids.take(limit).toList();
      final hits = await _inResultOrder(key, ids, result.joined);
      return ReaderMatches._(
          key, hits, result.ids.skip(limit).toList(), result.joined);
    }
    final local = await model();
    if (local == null || !await _complete(key, local)) {
      throw const SemanticUnavailable();
    }
    final vector =
        await (encode ?? LocalIndex.instance.encodeQuery)(local, query);
    return ReaderMatches._(
        key, await index.semantic(key, local.key, vector, limit), []);
  }
}
