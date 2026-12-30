import 'dart:typed_data';

import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:dio/dio.dart';

import 'comic_archive.dart';
import 'comic_options.dart';
import 'comic_progress.dart';
import 'online_reading_session.dart';

/// The manifest and each displayed scan belong to the same original. The
/// existing reader owns the decoded image cache for the lifetime of the route.
class OnlineComicSource implements ComicPages {
  OnlineComicSource._(this.session, this.options, this.length, this._path);
  final OnlineReadingSession session;
  final OnlineComicOptions options;
  final String _path;
  @override
  final int length;

  static Future<OnlineComicSource> open(OnlineReadingSession session) async {
    final connection = session.connection;
    final book = session.book;
    if (!session.active ||
        book.record.isDeleted ||
        book.blob.format != 'cbz' ||
        !book.blob.hasFile) {
      throw StateError('Comic unavailable');
    }
    final path = '/api/comics/${Uri.encodeComponent(book.record.bookKey)}';
    final manifest = await connection
        .run(() => connection.client.onlineJson('GET', '$path/manifest'));
    final count = manifest['pageCount'];
    if (!session.active ||
        manifest['bookKey'] != book.record.bookKey ||
        manifest['etag'] != '"cbz-manifest-${book.blob.fileSha256}"' ||
        count is! int ||
        count <= 0) {
      throw StateError('Comic changed');
    }
    final options = await OnlineComicOptions.load(connection, book: book);
    return OnlineComicSource._(session, options, count, path);
  }

  ComicProgress get initial {
    final record = session.book.record;
    final saved = ComicProgress.parse(record.lastReadPosition);
    final page = saved.total > 0
        ? saved.page
        : (record.readingPercentage * length).round();
    return ComicProgress(
        page: page.clamp(1, length), total: length, fraction: saved.fraction);
  }

  bool _presented = false;
  void displayed(int page, double fraction, double percentage, bool moved) {
    // A one-page book and a restored final pair have no further turn with
    // which to mark completion. Never rewrite a restored strip or half.
    final completion = !_presented &&
        (length == 1 && session.book.record.lastReadPosition.isEmpty ||
            options.mode != 'strip' &&
                options.layout == 'pair' &&
                page == length &&
                initial.page == length - 1 &&
                initial.fraction == 0);
    _presented = true;
    if (!moved && !completion) {
      session.displayed();
      return;
    }
    session.displayed(
        position: ComicProgress(page: page, total: length, fraction: fraction)
            .encode(),
        percentage: percentage,
        debounce: options.mode == 'strip');
  }

  @override
  Future<Uint8List> page(int index) async {
    if (!session.active) throw StateError('Comic closed');
    final connection = session.connection;
    try {
      return await connection.run(() => connection.client.onlineImage(
          '$_path/page/$index?v=${session.book.blob.fileSha256}&variant=display'));
    } on DioException catch (error) {
      // A malformed scan is skippable. A new original invalidates the route.
      if (const {404, 409}.contains(error.response?.statusCode)) {
        session.changed();
      }
      rethrow;
    }
  }

  @override
  Future<void> close() => session.finish();
}

/// Updates use only fields explicitly edited in this view. The per-book
/// register and the four library defaults are separate server resources.
class OnlineComicOptions implements ComicOptions {
  OnlineComicOptions._(this._connection, this._path)
      : _epoch = _connection.epoch;
  final OnlineConnection _connection;
  final int _epoch;
  final String? _path;
  static const _keys = {
    'mode': 'comicDefaultMode',
    'layout': 'comicDefaultLayout',
    'trim': 'comicDefaultTrim',
    'width': 'comicDefaultWidth',
  };
  Map<String, dynamic> _defaults = {}, _overrides = {};
  String? _revision;
  bool _enabled = true;

  static Future<OnlineComicOptions> load(OnlineConnection connection,
      {CloudBookListEntry? book}) async {
    final path = book == null
        ? null
        : '/api/books/${Uri.encodeComponent(book.record.bookKey)}/preferences?sha=${book.blob.fileSha256}';
    final result = OnlineComicOptions._(connection, path);
    result._library(await connection.run(() => connection.client
        .onlineJson('GET', '/api/preferences/values/comicPdf')));
    if (path != null) {
      result._volume(await connection
          .run(() => connection.client.onlineJson('GET', path)));
    }
    return result;
  }

  void _library(Map<String, dynamic> snapshot) {
    _defaults = snapshot['values'] as Map<String, dynamic>;
    if (_path == null &&
        (snapshot['conflicts'] as List).any(_keys.containsValue)) {
      _enabled = false;
    }
  }

  void _volume(Map<String, dynamic> snapshot) {
    _enabled = snapshot['verified'] == true &&
        snapshot['kind'] == 'comic' &&
        snapshot['conflict'] != true &&
        snapshot['revision'] is String;
    if (!_enabled) return;
    _revision = snapshot['revision'] as String;
    _overrides = snapshot['values'] as Map<String, dynamic>? ?? {};
  }

  dynamic _get(String field) => _overrides[field] ?? _defaults[_keys[field]];
  @override
  bool get canEdit => _enabled && _connection.isCurrent(_epoch);
  @override
  bool get hasOverrides => _overrides.isNotEmpty;
  @override
  String get mode => _get('mode') ?? 'ltr';
  @override
  String get layout => _get('layout') ?? 'single';
  @override
  int get width => (_get('width') as num? ?? 100).round().clamp(20, 100);
  @override
  bool get trim => _get('trim') == true;

  @override
  Future<void> save(Map<String, dynamic>? patch) async {
    if (!canEdit) return;
    final path = _path;
    try {
      if (path != null) {
        _volume(await _connection.run(() => _connection.client.onlineJson(
            'PATCH', path,
            data: {'patch': patch, 'revision': _revision})));
      } else if (patch != null) {
        _library(await _connection.run(() => _connection.client
                .onlineJson('PATCH', '/api/preferences/comicPdf', data: {
              for (final entry in patch.entries) _keys[entry.key]!: entry.value,
            })));
      }
    } catch (_) {
      // Keep reading at the last confirmed settings. A stale revision must be
      // reread before the user can edit again.
      _enabled = false;
    }
  }
}
