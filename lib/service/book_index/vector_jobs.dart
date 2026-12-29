import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:flutter/foundation.dart';
import 'book_index.dart';
import 'local_index.dart';
import 'model_install.dart';
import 'passage_store.dart';

enum VectorAction { build, upload, download, sync, remove }

enum VectorSkip { model, edition, cleared, incomplete, missing, unmatched }

typedef VectorIssue = ({
  String title,
  SyncFailure? failure,
  VectorSkip? skip,
  String? otherModel,
});

/// One book at a time across the batch UI and Sync v2. Each completed book
/// is committed independently. A retry lists the server again and skips work
/// already present at the destination.
class VectorJobs extends ChangeNotifier {
  VectorJobs({LocalIndex? builder}) : _builder = builder ?? LocalIndex.instance;
  static final instance = VectorJobs();
  final LocalIndex _builder;
  final _index = BookIndex.instance;
  bool running = false;
  bool paused = false;
  bool blocked = false;
  bool _pauseRequested = false;
  bool _building = false;
  bool get pausing => _pauseRequested;
  int total = 0, done = 0;
  String? active;
  VectorAction? action;
  VectorSummary stats = VectorSummary();
  SyncFailure? error;
  final issues = <int, VectorIssue>{};
  final _pending = <int, Book>{};
  Future<void> Function(int?)? _retry;
  VectorCloud? _cloud;
  LocalModel? currentModel;
  int? singleBook;
  bool get currentSession => _cloud?.currentSession ?? true;
  bool get canRetry => !running && _retry != null && currentSession;
  bool get multiplePending => _pending.length > 1;

  void pause() {
    _pauseRequested = true;
    if (_building) _builder.pause();
    notifyListeners();
  }

  Future<void> resume() async {
    if (canRetry) await _retry!(null);
  }

  Future<void> retryBook(int id) async {
    if (canRetry && issues[id]?.failure != null && _pending.containsKey(id)) {
      await _retry!(id);
    }
  }

  void dismiss() {
    if (running) return;
    action = null;
    _cloud = null;
    issues.clear();
    _pending.clear();
    _retry = null;
    paused = false;
    notifyListeners();
  }

  Future<VectorSummary> run(
    VectorAction mode, {
    required LocalModel? model,
    required List<Book> books,
    VectorCloud? cloud,
    List<CloudIndex> removing = const [],
    bool upload = false,
    bool download = false,
    bool restore = false,
  }) {
    return _run(mode,
        model: model,
        books: books,
        cloud: cloud,
        removing: removing,
        upload: upload,
        download: download,
        restore: restore && mode == VectorAction.upload && books.length == 1);
  }

  Future<VectorSummary> _run(
    VectorAction mode, {
    required LocalModel? model,
    required List<Book> books,
    required VectorCloud? cloud,
    required List<CloudIndex> removing,
    required bool upload,
    required bool download,
    required bool restore,
    bool retry = false,
  }) async {
    if (running || (mode == VectorAction.build && _builder.busy))
      throw StateError('Index job busy');
    if (mode != VectorAction.build && cloud == null)
      throw StateError('Missing Anx Cloud client');
    if (mode != VectorAction.remove &&
        mode != VectorAction.build &&
        model == null) throw StateError('Missing model');
    running = true;
    paused = blocked = _pauseRequested = false;
    _retry = null;
    final transfer = mode != VectorAction.build && mode != VectorAction.remove;
    if (!retry) {
      issues.clear();
      _pending.clear();
      if (transfer) _pending.addEntries(books.map((b) => MapEntry(b.id, b)));
      singleBook = books.length == 1 ? books.first.id : null;
      currentModel = model;
      _cloud = cloud;
    }
    // A report may still reference the preceding summary. Keep its snapshot.
    stats = retry
        ? (VectorSummary()
          ..sent = stats.sent
          ..received = stats.received
          ..bytes = stats.bytes
          ..skipped = stats.skipped)
        : VectorSummary();
    action = mode;
    error = null;
    if (!retry) {
      total = mode == VectorAction.remove ? removing.length : books.length;
    }
    done = retry ? total - _pending.length : 0;
    notifyListeners();
    try {
      if (mode == VectorAction.remove) {
        for (final index in removing) {
          if (_pauseRequested) break;
          active = index.fingerprint.substring(0, 8);
          notifyListeners();
          await cloud!.remove(index);
          stats.removed++;
          stats.bytes += index.bytes;
          done++;
        }
      } else {
        final cache = await _index.inventory();
        if (transfer) await cloud!.refresh();
        for (final book in books) {
          if (_pauseRequested) break;
          active = book.title;
          notifyListeners();
          try {
            if (book.isDeleted ||
                !BookIndex.supports(book) ||
                !await File(book.fileFullPath).exists()) {
              _skip(book, VectorSkip.missing);
            } else if (mode == VectorAction.build) {
              final key = await _index.ensure(book);
              if (_pauseRequested) break;
              // ensure() may invalidate the changed PDF pages while keeping
              // the same file fingerprint and the other pages' vectors.
              final info = book.isPdf
                  ? (await _index.inventory(bookId: book.id))[book.id]
                  : cache[book.id];
              if (info != null &&
                  info.fingerprint == key.split(':').last &&
                  (model == null || info.models[model.key] == info.total)) {
                stats.skipped++;
              } else {
                if (model != null) {
                  if (_builder.busy) throw StateError('Encoder busy');
                  _building = true;
                  final complete = await _builder.start(book, model);
                  if (!complete) {
                    if (_builder.paused) {
                      _pauseRequested = true;
                      break;
                    }
                    throw StateError('Local model unavailable');
                  }
                }
                stats.built++;
              }
            } else {
              await _transfer(book, cache[book.id], model!, cloud!,
                  send: mode == VectorAction.upload || upload,
                  receive: mode == VectorAction.download || download,
                  restore: restore);
            }
            _pending.remove(book.id);
            if (issues[book.id]?.failure != null) issues.remove(book.id);
          } on VectorNetworkBlocked {
            rethrow;
          } catch (e) {
            _failure(e);
            issues[book.id] = (
              title: book.title,
              failure: error,
              skip: null,
              otherModel: null
            );
            if (error == SyncFailure.network || error == SyncFailure.access)
              break;
          } finally {
            _building = false;
          }
          done++;
        }
      }
    } on VectorNetworkBlocked {
      blocked = true;
    } catch (e) {
      _failure(e);
      if (mode == VectorAction.remove && active != null) {
        issues[done] =
            (title: active!, failure: error, skip: null, otherModel: null);
      } else if (transfer) {
        // Listing failed before the first book. Any of the requested books
        // can still be retried on its own when the network returns.
        for (final book in books) {
          issues[book.id] =
              (title: book.title, failure: error, skip: null, otherModel: null);
        }
      }
    } finally {
      if (transfer && books.isNotEmpty) {
        final failed = issues.values.where((issue) => issue.failure != null);
        stats.failed = failed.length;
        error = failed.firstOrNull?.failure;
        done = total - _pending.length + stats.failed;
      }
      paused = _pauseRequested;
      stats.paused = paused;
      stats.blocked = blocked;
      running = false;
      active = null;
      if (paused || blocked || stats.failed > 0 || _pending.isNotEmpty) {
        _retry = (id) async {
          if (mode == VectorAction.build) {
            await build(books, model);
            return;
          }
          await _run(mode,
              model: model,
              retry: transfer,
              books: id == null ? _pending.values.toList() : [_pending[id]!],
              cloud: cloud,
              removing: removing
                  .skip(mode == VectorAction.remove ? done : 0)
                  .toList(),
              upload: upload,
              download: download,
              restore: restore);
        };
      }
      notifyListeners();
    }
    return stats;
  }

  void _failure(Object e) {
    error = SyncFailure.classify(e);
    stats.failed++;
  }

  void _skip(Book book, VectorSkip reason, [String? otherModel]) {
    stats.skipped++;
    if (action == VectorAction.upload ||
        action == VectorAction.download ||
        (action == VectorAction.sync && reason == VectorSkip.model)) {
      issues[book.id] = (
        title: book.title,
        failure: null,
        skip: reason,
        otherModel: otherModel
      );
    }
  }

  void _unmatched(Book book, VectorCloud cloud, String digest) {
    final other = cloud.modelFor(digest);
    _skip(book, other == null ? VectorSkip.unmatched : VectorSkip.model, other);
  }

  Future<void> _transfer(
      Book book, BookIndexInfo? info, LocalModel model, VectorCloud cloud,
      {required bool send,
      required bool receive,
      required bool restore}) async {
    // Metadata is only a hint to skip unrelated files. Rehash actual bytes
    // before exporting or attaching a downloaded archive.
    final hint = info?.fingerprint ?? book.md5?.toLowerCase();
    final knownComplete = info != null && info.models[model.key] == info.total;
    final listed = hint != null &&
        hint.length == 32 &&
        cloud.files.containsKey('${hint}_${model.key}');
    if (!knownComplete && !receive) {
      _skip(book, VectorSkip.incomplete);
      return;
    }
    if (knownComplete && !restore && (!send || listed)) {
      stats.skipped++;
      return;
    }
    if (!knownComplete && hint != null && hint.length == 32 && !listed) {
      if (cloud.deleted.contains('${hint}_${model.key}')) {
        _skip(book, VectorSkip.cleared);
      } else {
        _unmatched(book, cloud, hint);
      }
      return;
    }
    final key = await _index.fileKey(book);
    final digest = key.split(':').last;
    final id = '${digest}_${model.key}';
    final remote = cloud.files[id];
    if ((hint != null && hint.length == 32 && hint != digest) ||
        (book.md5?.length == 32 && book.md5!.toLowerCase() != digest)) {
      _skip(book, VectorSkip.edition);
      return;
    }
    final complete = info != null &&
        info.fingerprint == digest &&
        info.total > 0 &&
        info.models[model.key] == info.total;
    if (cloud.deleted.contains(id) && !restore) {
      _skip(book, VectorSkip.cleared);
      return;
    }
    if (complete && send && (remote == null || restore)) {
      if (book.isPdf && !await _index.pdfSourcesCurrent(key)) {
        _skip(book, VectorSkip.incomplete);
        return;
      }
      final archive =
          await _index.packVectors(key, model.key, model.dimensions);
      final entry = CloudIndex.forBook(digest, model, archive.length);
      if (await cloud.publish(entry, archive, restore: restore)) {
        stats.sent++;
        stats.bytes += archive.length;
        return;
      }
      if (cloud.deleted.contains(id)) {
        _skip(book, VectorSkip.cleared);
        return;
      }
    } else if (!complete && remote != null && receive) {
      if (await _index.ensure(book) != key)
        throw const FormatException('Book changed');
      final state = await _index.stats(key, model.key);
      if (state.total > 0 && state.done < state.total) {
        final data = await cloud.download(
            remote, VectorArchive.size(state.total, model.dimensions));
        if (data != null) {
          if (await _index.fileKey(book) != key ||
              (book.isPdf && !await _index.pdfSourcesCurrent(key))) {
            throw const FormatException('Book changed');
          }
          final added = await _index.unpackVectors(
              key, model.key, model.dimensions, data);
          if (added > 0) {
            stats.received++;
            stats.bytes += data.length;
            return;
          }
        }
      }
    }
    if (!complete && receive && remote == null) {
      _unmatched(book, cloud, digest);
    } else {
      stats.skipped++;
    }
  }

  /// Triggered only after a requested batch completes and only for the
  /// selected device's explicit upload preference.
  Future<void> build(List<Book> books, LocalModel? model) async {
    VectorCloud? destination;
    if (model != null && VectorSettings.enabled && VectorSettings.upload) {
      try {
        destination = VectorCloud(VectorSettings.client());
      } on StateError {
        // A missing session must not block local indexing.
      }
    }
    await run(VectorAction.build, model: model, books: books);
    if (destination != null &&
        destination.currentSession &&
        !canRetry &&
        VectorSettings.enabled &&
        VectorSettings.upload) {
      await run(VectorAction.sync,
          model: model, books: books, upload: true, cloud: destination);
    }
  }

  // A Wi-Fi restriction or offline WebDAV must not permanently suppress
  // the next automatic sync. A user-paused or manual batch retains its place.
  bool get _inUse =>
      running ||
      _builder.busy ||
      (canRetry && (paused || action != VectorAction.sync));

  Future<VectorSummary?> sync(VectorCloud cloud, LocalModel? model) async {
    if (model == null ||
        !VectorSettings.enabled ||
        _inUse ||
        (!VectorSettings.upload && !VectorSettings.download)) return null;
    final books = (await bookDao.selectNotDeleteBooks())
        .where(BookIndex.supports)
        .toList();
    if (_inUse) return null;
    return run(VectorAction.sync,
        model: model,
        books: books,
        cloud: cloud,
        upload: VectorSettings.upload,
        download: VectorSettings.download);
  }
}
