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
  final problems = <String>[];
  Future<void> Function()? _retry;
  bool get canRetry => !running && _retry != null;

  void pause() {
    _pauseRequested = true;
    if (_building) _builder.pause();
    notifyListeners();
  }

  Future<void> resume() async {
    if (canRetry) await _retry!();
  }

  void dismiss() {
    if (running) return;
    action = null;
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
  }) async {
    if (running || (mode == VectorAction.build && _builder.busy))
      throw StateError('Index job busy');
    if (mode != VectorAction.build && cloud == null)
      throw StateError('Missing WebDAV');
    if (mode != VectorAction.remove &&
        mode != VectorAction.build &&
        model == null) throw StateError('Missing model');
    running = true;
    paused = blocked = _pauseRequested = false;
    _retry = null;
    problems.clear();
    stats = VectorSummary();
    action = mode;
    error = null;
    done = 0;
    total = mode == VectorAction.remove ? removing.length : books.length;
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
        if (cloud != null && mode != VectorAction.build) await cloud.refresh();
        for (final book in books) {
          if (_pauseRequested) break;
          active = book.title;
          notifyListeners();
          try {
            if (book.isDeleted ||
                !BookIndex.supports(book) ||
                !await File(book.fileFullPath).exists()) {
              stats.skipped++;
            } else if (mode == VectorAction.build) {
              final key = await _index.ensure(book);
              if (_pauseRequested) break;
              final info = cache[book.id];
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
                  restore: restore &&
                      mode == VectorAction.upload &&
                      books.length == 1);
            }
          } on VectorNetworkBlocked {
            rethrow;
          } catch (e) {
            _failure(e);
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
    } finally {
      paused = _pauseRequested;
      stats.paused = paused;
      stats.blocked = blocked;
      running = false;
      active = null;
      if (paused || blocked || stats.failed > 0) {
        _retry = () async {
          if (mode == VectorAction.build) {
            await build(books, model);
            return;
          }
          await run(mode,
              model: model,
              books: books,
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
    if (active != null) problems.add(active!);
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
    if ((!knownComplete && !receive) ||
        (knownComplete && !restore && (!send || listed)) ||
        (!knownComplete && hint != null && hint.length == 32 && !listed)) {
      stats.skipped++;
      return;
    }
    final key = await _index.fileKey(book);
    final digest = key.split(':').last;
    final id = '${digest}_${model.key}';
    final remote = cloud.files[id];
    final complete = info != null &&
        info.fingerprint == digest &&
        info.total > 0 &&
        info.models[model.key] == info.total;
    if (cloud.deleted.contains(id) && !restore) {
      stats.skipped++;
      return;
    }
    if (complete && send && (remote == null || restore)) {
      final archive =
          await _index.packVectors(key, model.key, model.dimensions);
      final entry = CloudIndex.forBook(digest, model, archive.length);
      if (await cloud.publish(entry, archive, restore: restore)) {
        stats.sent++;
        stats.bytes += archive.length;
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
          if (await _index.fileKey(book) != key)
            throw const FormatException('Book changed');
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
    stats.skipped++;
  }

  /// Triggered only after a requested batch completes and only for the
  /// selected device's explicit upload preference.
  Future<void> build(List<Book> books, LocalModel? model) async {
    await run(VectorAction.build, model: model, books: books);
    if (model != null &&
        !canRetry &&
        VectorSettings.enabled &&
        VectorSettings.upload) {
      await run(VectorAction.sync,
          model: model,
          books: books,
          upload: true,
          cloud: VectorCloud(VectorSettings.client()));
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
