import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// One object per verified edition. Local row IDs and cache keys never go on
/// the wire. The caller owns account-scoped consent, baselines and conflicts.
abstract final class BookSettingsCodec {
  static const _pdf = 'pdfBookConfigs';
  static const _epub = 'localEpubTranslation.';
  static const _comic = {
    'mode': 'localReadingCache.comicMode.',
    'layout': 'localReadingCache.comicLayout.',
    'width': 'localReadingCache.comicWidth.',
    'trim': 'localReadingCache.comicTrim.',
  };

  /// A trailing dot denotes a prefix followed by cacheBookHash(book).
  static const Set<String> keys = {
    _pdf,
    _epub,
    'localReadingCache.comicMode.',
    'localReadingCache.comicLayout.',
    'localReadingCache.comicWidth.',
    'localReadingCache.comicTrim.',
  };
  static final _edition = RegExp(r'^md5:[a-f0-9]{32}$');
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  static const _invalid = FormatException('Invalid book settings');

  static bool matchesKey(String key) =>
      key == _pdf ||
      keys.any((prefix) =>
          prefix != _pdf &&
          key.startsWith(prefix) &&
          _hash.hasMatch(key.substring(prefix.length)));

  static Map<String, dynamic> _read(Object? raw) {
    if (raw is String) {
      try {
        final data = jsonDecode(raw);
        if (data is Map<String, dynamic>) return data;
      } on FormatException {
        // Never include private data from the JSON in an error.
      }
    }
    throw _invalid;
  }

  static Map<String, int> _unique(Map<int, String> bookKeys) {
    final ids = <String, int>{};
    for (final MapEntry(key: id, value: key) in bookKeys.entries) {
      if (id > 0 && _edition.hasMatch(key)) {
        ids[key] = ids.containsKey(key) ? 0 : id;
      }
    }
    return ids..removeWhere((_, id) => id == 0);
  }

  /// Call for the current library on every sync. Include previously known
  /// keys when checking local resets. An absent book is never a tombstone.
  static Future<Map<int, String>> verifiedBooks(Database db,
      {required Map<String, dynamic> local,
      required Set<String> remoteBookKeys}) async {
    final pdf = local[_pdf] == null ? const {} : _read(local[_pdf]);
    final hashes = {
      for (final key in local.keys)
        if (key != _pdf && matchesKey(key)) key.split('.').last,
    };
    if (hashes.isEmpty && pdf.isEmpty && remoteBookKeys.isEmpty) return {};
    final rows = await db.query('tb_books',
        columns: ['id', 'file_path', 'file_md5'],
        where: 'coalesce(is_deleted, 0) = 0 AND file_md5 IS NOT NULL');
    final byId = <int, String>{};
    final paths = <int, String>{};
    for (final row in rows) {
      if (row case {'id': int id, 'file_md5': String digest}) {
        byId[id] = 'md5:${digest.trim().toLowerCase()}';
        if (row['file_path'] case String path) paths[id] = path;
      }
    }
    final result = <int, String>{};
    for (final MapEntry(:key, value: id) in _unique(byId).entries) {
      if (!remoteBookKeys.contains(key) &&
          !pdf.containsKey('$id') &&
          (hashes.isEmpty || !hashes.contains(readingDigest(key)))) {
        continue;
      }
      final path = paths[id];
      if (path == null || path.contains('\x00')) continue;
      try {
        final file = getBasePath(syncFilePath(path, 'file'));
        if (await FileSystemEntity.type(file, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        // A TXT source digest alone cannot identify the generated EPUB.
        if (await MD5Service.calculateFileMd5(file) == key.substring(4)) {
          result[id] = key;
        }
      } on FormatException {
        // Ignore invalid library paths without inspecting arbitrary files.
      } on FileSystemException {
        // Missing or temporarily unavailable originals stay local.
      }
    }
    return result;
  }

  static Map<String, dynamic> _pdfConfig(Object? raw) {
    if (raw is! Map<String, dynamic>) throw _invalid;
    try {
      final config = PdfConfig.fromJson(raw).toJson();
      // Keep old, partial PDF records readable, but don't silently turn an
      // invalid enum or out-of-range value into an override of the defaults.
      final known = config.keys.where(raw.containsKey);
      if (known.isEmpty || known.any((key) => config[key] != raw[key])) {
        throw _invalid;
      }
      return config;
    } on TypeError {
      throw _invalid;
    } on UnsupportedError {
      throw _invalid;
    }
  }

  static Map<String, dynamic> _display(Object? raw) {
    if (raw is! Map ||
        !TranslationModeEnum.values.any((mode) =>
            mode != TranslationModeEnum.off &&
            mode != TranslationModeEnum.originalOnly &&
            mode.code == raw['mode']) ||
        raw.containsKey('stacked') && raw['stacked'] is! bool) {
      throw _invalid;
    }
    return {'mode': raw['mode'], 'stacked': raw['stacked'] ?? false};
  }

  static Map<String, dynamic> _comicConfig(Object? raw) {
    if (raw is! Map) throw _invalid;
    final result = <String, dynamic>{};
    for (final field in _comic.keys.where(raw.containsKey)) {
      final value = raw[field];
      if (!switch (field) {
        'mode' => const {'ltr', 'rtl', 'strip'}.contains(value),
        'layout' => const {'single', 'split', 'pair'}.contains(value),
        'width' => value is int && value >= 60 && value <= 100,
        'trim' => value is bool,
        _ => false,
      }) {
        throw _invalid;
      }
      result[field] = value;
    }
    if (result.isEmpty) throw _invalid;
    return result;
  }

  /// Discard unknown fields before retaining or forwarding remote state.
  static Map<String, dynamic> sanitize(Map<String, dynamic> remote) {
    final result = <String, dynamic>{};
    for (final MapEntry(:key, :value) in remote.entries) {
      if (!_edition.hasMatch(key)) continue;
      if (value == null) {
        result[key] = null;
        continue;
      }
      if (value is! Map) throw _invalid;
      final book = {
        if (value.containsKey('epub')) 'epub': _display(value['epub']),
        if (value.containsKey('pdf')) 'pdf': _pdfConfig(value['pdf']),
        if (value.containsKey('comic')) 'comic': _comicConfig(value['comic']),
      };
      if (book.isEmpty) throw _invalid;
      result[key] = book;
    }
    return result;
  }

  static Map<String, dynamic> encode(
      Map<String, dynamic> local, Map<int, String> bookKeys) {
    final pdf = local[_pdf] == null ? const {} : _read(local[_pdf]);
    final result = <String, dynamic>{};
    for (final MapEntry(:key, value: id) in _unique(bookKeys).entries) {
      final hash = readingDigest(key);
      final comic = {
        for (final field in _comic.entries)
          if (local.containsKey('${field.value}$hash'))
            field.key: local['${field.value}$hash'],
      };
      final raw = local['$_epub$hash'];
      final display = raw == null ? null : _display(_read(raw));
      final book = {
        if (pdf.containsKey('$id')) 'pdf': _pdfConfig(pdf['$id']),
        if (comic.isNotEmpty) 'comic': _comicConfig(comic),
        // A session that only holds local consent is not a remote override.
        if (display != null &&
            (display['mode'] != TranslationModeEnum.bilingual.code ||
                display['stacked'] == true))
          'epub': display,
      };
      if (book.isNotEmpty) result[key] = book;
    }
    return result;
  }

  /// Missing books are untouched. A null book resets its overrides. Comic
  /// objects describe all independent overrides, including explicit false.
  static Map<String, dynamic> decode(Map<String, dynamic> remote,
      Map<String, dynamic> local, Map<int, String> bookKeys) {
    final ids = _unique(bookKeys);
    final books = sanitize({
      for (final key in remote.keys.where(ids.containsKey)) key: remote[key],
    });
    final patch = <String, dynamic>{};
    Map<String, dynamic>? pdf;
    var pdfChanged = false;
    for (final MapEntry(:key, :value) in books.entries) {
      final id = ids[key].toString();
      final hash = readingDigest(key);
      if (value == null || value.containsKey('pdf')) {
        pdf ??= local[_pdf] == null ? {} : _read(local[_pdf]);
        if (value == null) {
          if (pdf.containsKey(id)) {
            pdf.remove(id);
            pdfChanged = true;
          }
        } else {
          pdf[id] = value['pdf'];
          pdfChanged = true;
        }
      }
      if (value == null || value.containsKey('comic')) {
        for (final field in _comic.entries) {
          final name = '${field.value}$hash';
          final next = value?['comic'][field.key];
          if (local[name] != next) patch[name] = next;
        }
      }
      if (value == null || value.containsKey('epub')) {
        final name = '$_epub$hash';
        final raw = local[name];
        if (raw == null && value == null) continue;
        final session = raw == null ? <String, dynamic>{} : _read(raw);
        if (raw != null) _display(session);
        // Keep local aiOn/scope/resume unchanged. Never write the legacy
        // bookTranslationModes map: it can start a non-AI network request.
        session['mode'] =
            value?['epub']['mode'] ?? TranslationModeEnum.bilingual.code;
        session['stacked'] = value?['epub']['stacked'] ?? false;
        final next =
            value == null && session.length == 2 ? null : jsonEncode(session);
        if (raw != next) patch[name] = next;
      }
    }
    if (pdf != null && pdfChanged) {
      // Match Prefs.savePdfConfigForBook's bound without evicting other books.
      if (pdf.length > 200) throw StateError('Too many PDF book settings');
      final next = pdf.isEmpty ? null : jsonEncode(pdf);
      if (next != local[_pdf]) patch[_pdf] = next;
    }
    return patch;
  }
}
