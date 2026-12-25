import 'dart:async';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Different logins and replacement editions must not inherit a progress
/// indicator or an error from a previous request for the same database ID.
typedef BookDownloadKey = (CloudSyncClient?, int, String, String?);

BookDownloadKey downloadKey(Book book, CloudSyncClient? client) =>
    (client, book.id, book.filePath, book.md5);

enum BookDownloadIssue {
  configuration,
  missing,
  mismatch,
  conversion,
  changed,
  network,
  access,
  storage,
  server,
  unknown;

  static BookDownloadIssue classify(Object error) {
    if (error is UnverifiedTextConversion) return conversion;
    if (error is FormatException) return mismatch;
    if (error is TimeoutException) return network;
    if (error is DioException && error.error is FileSystemException) {
      return storage;
    }
    if (error is PathNotFoundException &&
            error.path?.startsWith('anx/data/') == true ||
        error is DioException && error.response?.statusCode == 404) {
      return missing;
    }
    return switch (SyncFailure.classify(error)) {
      SyncFailure.access => access,
      SyncFailure.network => network,
      SyncFailure.storage => storage,
      SyncFailure.server => server,
      SyncFailure.conflict => changed,
      _ => unknown,
    };
  }
}

typedef BookDownloadState = ({
  bool waiting,
  int? remaining,
  BookDownloadIssue? issue,
});

final bookDownloadProvider = NotifierProvider.autoDispose
    .family<BookDownload, BookDownloadState?, BookDownloadKey>(
        BookDownload.new);

class BookDownload
    extends AutoDisposeFamilyNotifier<BookDownloadState?, BookDownloadKey> {
  @override
  BookDownloadState? build(BookDownloadKey arg) => null;

  void unavailable() {
    state = (
      waiting: false,
      remaining: null,
      issue: BookDownloadIssue.configuration
    );
  }

  /// The server may not provide a Content-Length. Keep that distinct from
  /// having received every byte and checking the local file.
  Future<void> track(Future<void> Function(ProgressCallback report) run) async {
    if (state != null && state!.issue == null) {
      throw StateError('Book download already in progress');
    }
    final link = ref.keepAlive();
    state = (waiting: true, remaining: null, issue: null);
    try {
      await run((received, total) {
        final remaining = total > 0 && received >= 0 && received <= total
            ? total - received
            : null;
        state = (waiting: false, remaining: remaining, issue: null);
      });
      state = null;
    } catch (error) {
      state = (
        waiting: false,
        remaining: null,
        issue: BookDownloadIssue.classify(error)
      );
      rethrow;
    } finally {
      link.close();
    }
  }
}
