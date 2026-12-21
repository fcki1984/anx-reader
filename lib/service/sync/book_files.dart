import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

String syncFileName(String path) =>
    p.posix.basename(path.replaceAll('\\', '/'));

class UnverifiedTextConversion extends FormatException {
  const UnverifiedTextConversion() : super('Unverified TXT conversion');
}

/// Library rows store direct children of file/ and cover/. Never use an
/// absolute path or a parent reference from a remote snapshot for local I/O.
String syncFilePath(String path, String folder) {
  final relative = path.replaceAll('\\', '/');
  final name = syncFileName(relative);
  if (relative != '$folder/$name' ||
      name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains(':')) {
    throw const FormatException('Invalid library file path');
  }
  return relative;
}

/// The factory binds one client to one login. Pin that same session across
/// the local work between requests, including checks before a rename/delete.
class SyncFileSession {
  SyncFileSession(this.client);

  final SyncClientBase client;

  bool get isCurrent =>
      Prefs().webdavStatus &&
      identical(client, SyncClientFactory.currentClient);

  void check() {
    if (!isCurrent) throw StateError('File sync account changed');
  }

  // This device can verify the exact bytes it released, even for an old
  // book without an MD5 or an EPUB converted from a TXT source.
  String _digestKey(Book book) {
    final key = jsonEncode([
      Prefs().webdavAccountId(client.config),
      book.id,
      syncFilePath(book.filePath, 'file'),
      book.md5,
    ]);
    return 'localReadingCache.releasedBook.${sha256.convert(utf8.encode(key))}';
  }

  Future<void> rememberCopy(Book book, String digest) async {
    check();
    if (!await Prefs().prefs.setString(_digestKey(book), digest)) {
      throw const FileSystemException('Could not retain book checksum');
    }
  }

  // The key couples a TXT's original MD5 with its stored path. Two imports
  // of the same text can have different chapters and generated EPUB bytes.
  String _conversionPath(Book book) {
    final key = jsonEncode([
      syncFilePath(book.filePath, 'file'),
      book.md5!.trim().toLowerCase(),
    ]);
    return 'anx/data/txt/${sha256.convert(utf8.encode(key))}.sha256';
  }

  /// Publish before the conditional book PUT. An interrupted attempt can
  /// reuse a matching receipt, but must never overwrite a different one.
  Future<void> publishConversion(Book book, String digest) async {
    check();
    final path = _conversionPath(book);
    await client.mkdirAll('anx/data/txt');
    try {
      await client.writeBytes(path, Uint8List.fromList(ascii.encode(digest)),
          ifNoneMatchAny: true);
    } on SyncPreconditionFailedException {
      await _verifyConversion(path, digest);
    }
    check();
  }

  Future<void> _verifyConversion(String path, String digest) async {
    final saved = await client.readBytes(path);
    check();
    if (saved == null || saved.length != 64 || ascii.decode(saved) != digest) {
      throw const UnverifiedTextConversion();
    }
  }

  /// Returns an additional checksum only for a TXT keyed by its source MD5.
  Future<String?> verifyCopy(Book book, File file,
      {bool downloaded = false}) async {
    final released = Prefs().prefs.getString(_digestKey(book));
    if (released != null) {
      final actual = await sha256.bind(file.openRead()).first;
      if (actual.toString() != released) {
        throw const FormatException('Released book checksum mismatch');
      }
      if (downloaded) return null;
    }
    final expected = book.md5?.trim().toLowerCase();
    if (expected == null || !RegExp(r'^[a-f0-9]{32}$').hasMatch(expected)) {
      return null; // Legacy rows may lack a usable digest.
    }
    final actual = await md5.bind(file.openRead()).first;
    if (actual.toString() == expected) return null;
    // A converter template or name alone cannot identify a TXT edition.
    final source = book.filePath.toLowerCase().endsWith('.epub')
        ? await _textSource(file.path)
        : null;
    if (source != expected) {
      if (released != null) return null;
      if (source != null) throw const UnverifiedTextConversion();
      throw const FormatException('Book checksum mismatch');
    }
    final digest =
        released ?? (await sha256.bind(file.openRead()).first).toString();
    if (downloaded) await _verifyConversion(_conversionPath(book), digest);
    return digest;
  }
}

/// A synced path alone does not establish that the current copy belongs to
/// a deleted edition. TXT imports retain the checksum of their source.
Future<bool> matchesLibraryEdition(Book book, File file) async {
  final expected = book.md5?.trim().toLowerCase();
  if (expected == null || !RegExp(r'^[a-f0-9]{32}$').hasMatch(expected)) {
    return false;
  }
  if ((await md5.bind(file.openRead()).first).toString() == expected) {
    return true;
  }
  return book.filePath.toLowerCase().endsWith('.epub') &&
      await _textSource(file.path) == expected;
}

/// Show TXT provenance only for a local conversion with a source marker.
/// A released file or an older template alone cannot establish its origin.
Future<bool> isConvertedTxt(Book book) async {
  if (!book.filePath.toLowerCase().endsWith('.epub')) return false;
  try {
    final marker = await _textSource(book.fileFullPath);
    return marker != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(marker);
  } on FileSystemException {
    return false;
  }
}

// An old conversion can be recognized for recovery instructions, but an
// empty source marker is never a successful checksum match.
Future<String?> _textSource(String path) => Isolate.run(() {
      final input = InputFileStream(path);
      try {
        final archive = ZipDecoder().decodeStream(input);
        final marker = archive.findFile('META-INF/anx-txt.md5');
        if (archive.findFile('OEBPS/content.opf') == null ||
            archive.findFile('OEBPS/xhtml/0.xhtml') == null) {
          return null;
        }
        if (marker != null && marker.size == 32) {
          return ascii.decode(marker.content);
        }
        final css = archive.findFile('OEBPS/style.css');
        const style = 'body {\n\n}\n';
        return css != null &&
                css.size == style.length &&
                ascii.decode(css.content) == style
            ? ''
            : null;
      } catch (_) {
        return null;
      } finally {
        input.closeSync();
      }
    });
