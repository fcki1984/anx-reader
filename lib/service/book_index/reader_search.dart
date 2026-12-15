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

  Future<void> more() async {
    final ids = _remaining.take(20).toList();
    if (ids.isEmpty) return;
    final page = await BookIndex.instance.byIds(key, ids, joined: _joined);
    _remaining.removeRange(0, ids.length);
    passages.addAll(page);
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
    if (local == null) throw const SemanticUnavailable();
    final stats = await index.stats(key, local.key);
    if (stats.done == 0 || stats.done != stats.total) {
      throw const SemanticUnavailable();
    }
    final vector =
        await (encode ?? LocalIndex.instance.encodeQuery)(local, query);
    return ReaderMatches._(
        key, await index.semantic(key, local.key, vector, limit), []);
  }
}
