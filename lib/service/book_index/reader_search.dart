import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';

import 'book_index.dart';
import 'local_index.dart';
import 'model_install.dart';

enum ReaderSearchMode { keyword, semantic }

class SemanticUnavailable implements Exception {
  const SemanticUnavailable();
}

/// A page of results belongs to one immutable edition. Only keep IDs for
/// remaining literal matches so a common word in a long book stays cheap.
class ReaderMatches {
  ReaderMatches._(this.key, this.passages, this._remaining,
      [this._joined = const {}]);
  final String key;
  final List<BookPassage> passages;
  final List<int> _remaining;
  final Set<int> _joined;
  bool get hasMore => _remaining.isNotEmpty;

  Future<List<PassageContext>> context() =>
      BookIndex.instance.adjacent(key, passages, _joined);

  // Checking the switch must not extract text, build an index or run a model.
  static Future<bool> semanticReady(Book book,
      {Future<LocalModel?> Function() model = selectedLocalModel}) async {
    try {
      final local = await model();
      if (local == null) return false;
      final key = await BookIndex.instance.fileKey(book);
      return await _complete(key, local);
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _complete(String key, LocalModel model) async {
    final stats = await BookIndex.instance.stats(key, model.key);
    return stats.done > 0 && stats.done == stats.total;
  }

  Future<void> more() async {
    final ids = _remaining.take(20).toList();
    if (ids.isEmpty) return;
    final page = await BookIndex.instance.byIds(key, ids, joined: _joined);
    _remaining.removeRange(0, ids.length);
    passages.addAll(page);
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
        final vector = await (encode ?? LocalIndex.instance.encodeQuery)(
                local, input.trim())
            .timeout(const Duration(seconds: 6));
        final ranked = await index.searchLocal(
            exact.key, input.trim(), local.key, vector,
            limit: limit < 8 ? 8 : limit + 1,
            preferSemantic: exact.passages.isEmpty);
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
          ...ranked,
          ...exact.passages
        ]) {
          final hit = literal[p.id] ?? p;
          merged[hit.locator] = hit;
        }
        final page = ReaderMatches._(
            exact.key, merged.values.take(limit).toList(), [], exact._joined);
        return (matches: page, mode: 'hybrid');
      }
    } catch (_) {
      // A broken or unavailable encoder cannot disable literal lookup.
    }
    if (exact.passages.isNotEmpty) return (matches: exact, mode: 'keyword');
    final words = await index.search(book, input, limit: limit);
    return (matches: ReaderMatches._(exact.key, words, []), mode: 'lexical');
  }

  static Future<ReaderMatches> find(
      Book book, String input, ReaderSearchMode mode,
      {int limit = 20,
      Future<LocalModel?> Function() model = selectedLocalModel,
      Future<List<double>> Function(LocalModel, String)? encode}) async {
    final query = input.trim();
    if (query.isEmpty || limit <= 0) throw ArgumentError.value(input);
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    if (mode == ReaderSearchMode.keyword) {
      final result = await index.literal(key, query);
      return ReaderMatches._(
          key,
          await index.byIds(key, result.ids.take(limit).toList(),
              joined: result.joined),
          result.ids.skip(limit).toList(),
          result.joined);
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
