import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:anx_reader/models/book.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'book_index.dart';
import 'local_model_settings.dart';
import 'local_encoder.dart';
import 'model_install.dart';

/// One book at a time to bound memory on phones. A batch that is already
/// executing can finish on pause. Completed batches survive process restarts.
class LocalIndex extends ChangeNotifier {
  LocalIndex({ModelInstall? installer})
      : _installer = installer ?? ModelInstall.instance;
  static final instance = LocalIndex();
  final ModelInstall _installer;
  final _index = BookIndex.instance;
  final _sessions = <LocalModel, _EncoderSession>{};

  // Hold a lease for the whole build and for each overlapping query. No idle
  // model is retained after the last operation, including cancellation.
  Future<T> _withEncoder<T>(
      LocalModel model, Future<T> Function(LocalEncoder) run,
      {DateTime? deadline}) async {
    if (!await _installer.installed(model)) throw StateError('Missing model');
    final directory = await _installer.directory(model);
    if (deadline != null && !DateTime.now().isBefore(deadline)) {
      throw TimeoutException('Local query expired');
    }
    final session = _sessions.putIfAbsent(
        model, () => _EncoderSession(LocalEncoder(model, directory)));
    session.users++;
    try {
      return await run(session.worker);
    } finally {
      if (--session.users == 0) {
        _sessions.remove(model);
        session.worker.close();
        await session.worker.stopped;
      }
    }
  }

  (int, String, String?)? _activeBook;
  Future<bool>? _running;
  LocalModel? _model;
  bool _paused = false;
  int done = 0;
  int total = 0;
  bool failed = false;

  bool active(Book book, LocalModel? model) =>
      matches(book, model) && _running != null;
  bool get paused => _paused;
  bool get busy => _running != null;
  bool matches(Book book, LocalModel? model) =>
      _activeBook == (book.id, book.filePath, book.md5) && _model == model;

  void pause() {
    _paused = true;
    notifyListeners();
  }

  Future<bool> start(Book book, LocalModel model) {
    if (_running != null) {
      if (active(book, model)) return _running!;
      return Future.value(false);
    }
    _activeBook = (book.id, book.filePath, book.md5);
    _model = model;
    _paused = false;
    failed = false;
    total = done = 0;
    final result = _build(book, model).whenComplete(() {
      _running = null;
      notifyListeners();
    });
    _running = result;
    notifyListeners();
    return result;
  }

  Future<bool> _build(Book book, LocalModel model) async {
    try {
      final key = await _index.ensure(book);
      final stats = await _index.stats(key, model.key);
      total = stats.total;
      done = stats.done;
      notifyListeners();
      if (done == total) return total > 0;
      return await _withEncoder(model, (worker) async {
        SharedPreferences? prefs;
        try {
          prefs = LibraryWorkspace.open(await SharedPreferences.getInstance());
        } catch (_) {
          // Offline tools can build an index without platform preferences.
        }
        while (!_paused && done < total) {
          final batch = await _index.pending(key, model.key,
              limit: localBatchSize(prefs));
          if (_paused || batch.isEmpty) break;
          final vectors = await worker.encode([for (final p in batch) p.text]);
          await _index.cacheVectors(key, model.key, batch, vectors);
          done += batch.length;
          notifyListeners();
        }
        return !_paused &&
            done == total &&
            (await _index.stats(key, model.key)).done == total;
      });
    } catch (e) {
      failed = true;
      return false;
    }
  }

  Future<List<BookPassage>> search(Book book, LocalModel model, String query,
      {PassageScope scope = PassageScope.whole, String? locator}) async {
    final key = await _index.ensure(book);
    final vector = await encodeQuery(model, query);
    return _index.searchLocal(key, query, model.key, vector,
        scope: scope, locator: locator);
  }

  Future<List<double>> encodeQuery(LocalModel model, String query,
      {Duration? timeout}) {
    final deadline = timeout == null ? null : DateTime.now().add(timeout);
    final result = _withEncoder(
        model,
        (worker) async =>
            (await worker.encode([query], query: true, deadline: deadline))
                .single,
        deadline: deadline);
    // Wake the caller on time even while an in-progress native operation
    // finishes. The worker checks the same deadline before starting more work.
    return timeout == null ? result : result.timeout(timeout);
  }
}

class _EncoderSession {
  _EncoderSession(this.worker);
  final LocalEncoder worker;
  int users = 0;
}
