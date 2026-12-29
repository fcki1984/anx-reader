import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:uuid/uuid.dart';

import 'ocr_types.dart';

enum OcrEngine { local, mineru, vision }

typedef OcrConfig = ({String url, String token, OcrEngine engine});

/// Only machine-created files count toward the amount that can be cleared.
typedef OcrCacheEntry = ({
  String? title,
  String id,
  int pages,
  int bytes,
  Future<void> Function() clear,
});

class OcrPage {
  const OcrPage(
      {required this.lines,
      required this.corrected,
      this.partial = false,
      OcrPage? crop})
      : _crop = crop;

  final List<OcrLine> lines;
  final bool corrected;
  final bool partial;

  // A synced crop may coexist with a full machine result on this device.
  // This association is for reading only and is never persisted or synced.
  final OcrPage? _crop;
  OcrPage? get crop => partial ? this : _crop;

  String get text => lines.map((line) => line.text).join('\n');

  /// A crop is an additional search target, never a substitute for a page.
  bool replaces(String native) =>
      !partial &&
      (corrected || native.trim().isEmpty) &&
      text.trim().isNotEmpty;
}

/// Only file identities are retained. The first lookup reads this book's page
/// files off the UI isolate. Later writes invalidate only the affected pages.
class _PageFiles {
  final dirty = <int>{};
  Map<int, String>? _known;
  Future<Map<int, String>>? _pending;

  Future<Map<int, String>> snapshot(String directory) async {
    while (true) {
      if (_pending case final pending?) {
        await pending;
        continue;
      }
      final current = _known;
      if (current != null && dirty.isEmpty) return current;
      await (_pending = _load(directory));
    }
  }

  Future<Map<int, String>> _load(String directory) async {
    final pages = _known == null ? null : dirty.toList();
    dirty.clear();
    try {
      final changed = pages == null && !await Directory(directory).exists()
          ? const <int, String>{}
          : await _scan(directory, pages);
      final result = {...?_known};
      if (pages != null) {
        for (final page in pages) {
          result.remove(page);
        }
      }
      return _known = Map.unmodifiable(result..addAll(changed));
    } catch (_) {
      if (pages != null) dirty.addAll(pages);
      rethrow;
    } finally {
      _pending = null;
    }
  }

  Future<Set<int>> available(String directory) async {
    // Opening the reader or starting narration only needs the filenames.
    // Share an active index scan, otherwise leave all content reads lazy.
    final files = _known != null || _pending != null
        ? await snapshot(directory)
        : await _scan(directory, null, namesOnly: true);
    return files.keys.toSet();
  }

  static Future<Map<int, String>> _scan(String directory, List<int>? pages,
          {bool namesOnly = false}) =>
      Isolate.run(() {
        final found = <int, String>{};
        for (final kind in ['edits', 'cache']) {
          final dir = Directory(p.join(directory, kind));
          if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
              FileSystemEntityType.directory) continue;
          final files = pages == null
              ? dir.listSync(followLinks: false).whereType<File>()
              : pages.map((n) => File(p.join(dir.path, '$n.json')));
          for (final file in files) {
            if (p.extension(file.path) != '.json') continue;
            final n = int.tryParse(p.basenameWithoutExtension(file.path));
            if (n == null || n < 1) continue;
            if (pages != null &&
                FileSystemEntity.typeSync(file.path, followLinks: false) !=
                    FileSystemEntityType.file) continue;
            try {
              found[n] = namesOnly
                  ? kind
                  : '${found[n] ?? ''}$kind:${sha256.convert(file.readAsBytesSync())}';
            } on PathNotFoundException {
              // A simultaneous cache clear or remote delete wins.
            }
          }
        }
        return found;
      });
}

/// Only manually corrected pages participate in reading-data sync.
/// Corrections live separately so that even a late OCR result or concurrent
/// cache eviction can never replace a user's edits.
class OcrStore {
  OcrStore(String bookKey,
      {this.bookTitle,
      Future<Directory> Function() supportDirectory = LibraryWorkspace.support})
      : _bookId = sha256.convert(utf8.encode(bookKey)).toString(),
        _supportDirectory = supportDirectory {
    if (bookKey.trim().isEmpty) throw ArgumentError('Missing book key');
  }

  final String _bookId;
  final String? bookTitle;
  final Future<Directory> Function() _supportDirectory;
  static final editRevision = ValueNotifier<int>(0);
  // Separate from editRevision: an incoming sync change or a new machine
  // result must refresh local readers without scheduling an upload.
  static final textChanges =
      ValueNotifier<({String id, int? page, int serial})?>(null);
  static final _files = <String, _PageFiles>{};

  bool ownsChange(String id) => id == _bookId;

  static void _changed(String directory, int? page) {
    if (page == null) {
      _files.remove(directory);
    } else {
      _files[directory]?.dirty.add(page);
    }
    textChanges.value = (
      id: p.basename(directory),
      page: page,
      serial: (textChanges.value?.serial ?? 0) + 1
    );
  }

  Future<Set<int>> availablePages() async {
    final directory = await _book;
    return _files.putIfAbsent(directory, _PageFiles.new).available(directory);
  }

  Future<Map<int, String>> indexPages() async {
    final directory = await _book;
    while (true) {
      final files = _files.putIfAbsent(directory, _PageFiles.new);
      final snapshot = await files.snapshot(directory);
      if (_files[directory] == files) return snapshot;
    }
  }

  // Keep the comparison and atomic rename/delete together. A local save
  // queued during a sync write must be the last one applied.
  static Future<void> _editTail = Future.value();
  static Future<void> _edit(Future<void> Function() action) {
    final result = _editTail.then((_) => action());
    _editTail = result.catchError((_) {});
    return result;
  }

  static Future<String> _root(Future<Directory> Function() support) async {
    final parent = await support();
    final root = Directory(p.join(parent.path, 'pdf_ocr'));
    if (!await root.exists()) {
      // createTemp uses owner-only permissions on POSIX. Retain the directory
      // under a stable name so other OS users cannot read OCR text or tokens.
      await parent.create(recursive: true);
      final stage = await parent.createTemp('.ocr-');
      try {
        await stage.rename(root.path);
      } on FileSystemException {
        await stage.delete();
        if (!await root.exists()) rethrow; // Another reader may have won.
      }
    }
    return root.path;
  }

  Future<String> get _book async =>
      p.join(await _root(_supportDirectory), _bookId);

  static Future<void> _write(File file, Object value,
      {void Function()? beforeCommit}) async {
    await file.parent.create(recursive: true);
    final stage = File('${file.path}.${const Uuid().v4()}.tmp');
    try {
      await stage.writeAsString(jsonEncode(value), flush: true);
      beforeCommit?.call();
      await stage.rename(file.path);
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  static Future<Map<String, dynamic>?> _read(File file) async {
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is Map<String, dynamic>) return value;
      throw const FormatException('Invalid OCR record');
    } on PathNotFoundException {
      return null;
    }
  }

  static Future<void> saveConfig({
    required String url,
    required String token,
    required OcrEngine engine,
    Future<Directory> Function() supportDirectory = LibraryWorkspace.support,
  }) async {
    final path = p.join(await _root(supportDirectory), 'settings.json');
    await _write(File(path), {
      'url': url.trim(),
      'token': token.trim(),
      'remote': engine == OcrEngine.mineru,
      if (engine == OcrEngine.vision) 'vision': true
    });
  }

  static Future<OcrConfig> readConfig({
    Future<Directory> Function() supportDirectory = LibraryWorkspace.support,
  }) async {
    final path = p.join(await _root(supportDirectory), 'settings.json');
    try {
      final config = await _read(File(path));
      if (config == null) {
        return (url: 'https://mineru.net', token: '', engine: OcrEngine.local);
      }
      if (config case {'url': String url, 'token': String token}) {
        return (
          url: url,
          token: token,
          engine: config['vision'] == true
              ? OcrEngine.vision
              : config['remote'] == true
                  ? OcrEngine.mineru
                  : OcrEngine.local
        );
      }
    } on FormatException {
      // A damaged record must never route a private job to the public API.
    }
    return (url: '', token: '', engine: OcrEngine.local);
  }

  Future<void> saveJob(Map<String, dynamic>? job) async {
    final file = File(p.join(await _book, 'job.json'));
    if (job != null) {
      await _write(file, job);
    } else if (await file.exists()) {
      await file.delete();
    }
  }

  Future<Map<String, dynamic>?> readJob() async {
    try {
      return await _read(File(p.join(await _book, 'job.json')));
    } on FormatException {
      // A damaged checkpoint should not block access to saved corrections.
      return null;
    }
  }

  Future<void> clearMachineCache() async =>
      _clear(Directory(p.join(await _book, 'cache')));

  static Future<void> _clear(Directory cache) async {
    if (await cache.exists()) {
      await cache.delete(recursive: true);
      _changed(cache.parent.path, null);
    }
  }

  /// Legacy cache directories contain only a digest, so join them with the
  /// local library in memory. Deleted books remain clearable without a PDF.
  static Future<List<OcrCacheEntry>> caches({
    required Map<String, String> titlesByHash,
    Future<Directory> Function() supportDirectory = LibraryWorkspace.support,
  }) async {
    final titles = {
      for (final entry in titlesByHash.entries)
        sha256.convert(utf8.encode(entry.key)).toString(): entry.value,
    };
    final root = Directory(await _root(supportDirectory));
    final entries = <OcrCacheEntry>[];
    await for (final directory in root.list(followLinks: false)) {
      final id = p.basename(directory.path);
      if (directory is! Directory || !RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) {
        continue;
      }
      final cache = Directory(p.join(directory.path, 'cache'));
      if (await FileSystemEntity.type(cache.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      var pages = 0;
      var bytes = 0;
      await for (final file in cache.list(followLinks: false)) {
        if (file is! File ||
            !RegExp(r'^\d+\.json$').hasMatch(p.basename(file.path))) {
          continue;
        }
        pages++;
        bytes += await file.length();
      }
      if (pages == 0) continue;
      String? title = titles[id];
      if (title == null) {
        try {
          final info = await _read(File(p.join(cache.path, 'title.json')));
          if (info?['title'] case String name) title = name;
        } on FormatException {
          // A damaged display label need not prevent cache management.
        }
      }
      entries.add((
        title: title,
        id: id,
        pages: pages,
        bytes: bytes,
        clear: () => _clear(cache)
      ));
    }
    return entries..sort((a, b) => b.bytes.compareTo(a.bytes));
  }

  static List<double> _box(Rect box) =>
      [box.left, box.top, box.right, box.bottom];

  static Rect _rect(Object? box) {
    if (box case [num left, num top, num right, num bottom]) {
      final rect = Rect.fromLTRB(
          left.toDouble(), top.toDouble(), right.toDouble(), bottom.toDouble());
      if (rect.isFinite) return rect;
    }
    throw const FormatException('Invalid OCR geometry');
  }

  Future<void> save(int page, List<OcrLine> lines,
      {bool corrected = false, bool partial = false}) async {
    final book = await _book;
    final file =
        File(p.join(book, corrected ? 'edits' : 'cache', '$page.json'));
    if (corrected) {
      await _edit(() => _write(file, _encode(lines, partial)));
      _changed(book, page);
      editRevision.value++;
      return;
    }
    if (bookTitle != null) {
      final label = File(p.join(file.parent.path, 'title.json'));
      if (!await label.exists()) await _write(label, {'title': bookTitle});
    }
    await _write(file, _encode(lines, partial));
    _changed(book, page);
  }

  static Map<String, dynamic> _encode(List<OcrLine> lines, bool partial) => {
        if (partial) 'partial': true,
        'lines': [
          for (final line in lines)
            {
              'text': line.text,
              'box': _box(line.box),
              if (line.charBoxes.isNotEmpty)
                'charBoxes': line.charBoxes.map(_box).toList(),
            },
        ],
      };

  /// A crop does not count as a complete page in a later batch. Keep
  /// previously recognized lines outside the box and never replace edits.
  Future<void> saveArea(int page, Rect area, List<OcrLine> lines) async {
    final cached = await read(page);
    if (cached?.corrected == true) return;
    if (lines.isEmpty) throw const FormatException('Empty OCR region');
    Rect project(Rect r) => r.isEmpty
        ? Rect.zero
        : Rect.fromLTWH(
            area.left + r.left * area.width,
            area.top + r.top * area.height,
            r.width * area.width,
            r.height * area.height);
    final merged = <OcrLine>[
      for (final line in cached?.lines ?? const <OcrLine>[])
        if (line.box.isEmpty || !area.contains(line.box.center)) line,
      for (final line in lines)
        OcrLine(
            text: line.text,
            box: project(line.box),
            charBoxes: line.charBoxes.map(project).toList()),
    ]..sort((a, b) {
        final byTop = a.box.top.compareTo(b.box.top);
        return byTop != 0 ? byTop : a.box.left.compareTo(b.box.left);
      });
    await save(page, merged, partial: cached?.partial ?? true);
  }

  /// Keep manual edits as the editor's only source. A reader also needs
  /// local text outside a crop when the original has no text layer.
  Future<OcrPage?> readForReading(int page) async {
    final saved = await read(page);
    if (saved == null ||
        !saved.corrected ||
        (!saved.partial && saved.text.trim().isNotEmpty)) return saved;
    try {
      final raw = await _read(File(p.join(await _book, 'cache', '$page.json')));
      if (raw == null) return saved;
      final cached = _decode(raw, false);
      if (cached.partial || cached.text.trim().isEmpty) return saved;
      return OcrPage(lines: cached.lines, corrected: false, crop: saved.crop);
    } on FormatException {
      return saved;
    }
  }

  Future<OcrPage?> read(int page) async {
    final book = await _book;
    for (final corrected in [true, false]) {
      final file =
          File(p.join(book, corrected ? 'edits' : 'cache', '$page.json'));
      try {
        final data = await _read(file);
        if (data == null) continue;
        return _decode(data, corrected);
      } on FormatException {
        // Only a machine result can be regenerated without loss.
        if (corrected) rethrow;
      }
    }
    return null;
  }

  static OcrPage _decode(Map<String, dynamic> data, bool corrected) {
    final lines = <OcrLine>[];
    if (data['lines'] is! List) throw const FormatException();
    for (final line in data['lines'] as List) {
      if (line case {'text': String text, 'box': final box}) {
        final chars = line['charBoxes'];
        lines.add(OcrLine(
          text: text,
          box: _rect(box),
          charBoxes: chars is List ? chars.map(_rect).toList() : const [],
        ));
      } else {
        throw const FormatException('Invalid OCR line');
      }
    }
    return OcrPage(
        lines: lines, corrected: corrected, partial: data['partial'] == true);
  }

  static final _idPattern = RegExp(r'^[a-f0-9]{64}/[1-9][0-9]{0,8}$');
  static String canonicalEdit(String id, String raw) {
    if (!_idPattern.hasMatch(id)) {
      throw const FormatException('Invalid PDF or page');
    }
    final page = _decode(jsonDecode(raw), true);
    return jsonEncode(_encode(page.lines, page.partial));
  }

  /// Read only the edits directory. Never enumerate provider files or jobs.
  static Future<Map<String, String>> edits(
      {Future<Directory> Function() support = LibraryWorkspace.support}) async {
    final root = Directory(await _root(support));
    final result = <String, String>{};
    await for (final book in root.list(followLinks: false)) {
      if (book is! Directory ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(p.basename(book.path))) {
        continue;
      }
      final dir = Directory(p.join(book.path, 'edits'));
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      await for (final file in dir.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.json')) continue;
        final id =
            '${p.basename(book.path)}/${p.basenameWithoutExtension(file.path)}';
        result[id] = canonicalEdit(id, await file.readAsString());
      }
    }
    return result;
  }

  static Future<void> applyEdit(String id, String? raw,
      {Future<Directory> Function() support = LibraryWorkspace.support,
      void Function(String? current)? checkCurrent}) async {
    if (!_idPattern.hasMatch(id)) {
      throw const FormatException('Invalid PDF or page');
    }
    final parts = id.split('/');
    final root = await _root(support);
    final dir = p.join(root, parts.first, 'edits');
    final file = File(p.join(dir, '${parts.last}.json'));
    for (final path in [p.join(root, parts.first), dir, file.path]) {
      if (await FileSystemEntity.isLink(path)) {
        throw const FormatException('Unexpected OCR link');
      }
    }
    await _edit(() async {
      final exists = await file.exists();
      final current = exists && checkCurrent != null
          ? canonicalEdit(id, await file.readAsString())
          : null;
      if (raw == null) {
        checkCurrent?.call(current);
        if (!exists) return;
        await file.delete();
      } else if (raw == current) {
        checkCurrent?.call(current);
        return;
      } else {
        await _write(file, jsonDecode(canonicalEdit(id, raw)),
            beforeCommit: () => checkCurrent?.call(current));
      }
      _changed(p.join(root, parts.first), int.parse(parts.last));
    });
  }
}
