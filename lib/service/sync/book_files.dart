import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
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
/// absolute path or a parent reference from a remote record for local I/O.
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

/// Pins one [CloudSyncClient] session across local file verification and
/// upload/download operations.
class SyncFileSession {
  SyncFileSession(this.client);

  final CloudSyncClient client;

  bool get isCurrent =>
      Prefs().cloudSyncEnabled &&
      identical(client, SyncClientFactory.currentClient);

  void check() {
    if (!isCurrent) throw StateError('Cloud sync account changed');
  }

  static String _digestKey(Book book, String? scope) {
    final key = jsonEncode([
      scope,
      book.id,
      syncFilePath(book.filePath, 'file'),
      book.md5,
    ]);
    return 'localReadingCache.releasedBook.${sha256.convert(utf8.encode(key))}';
  }

  // A local import can restore a released file while signed out or offline.
  static String? releasedDigest(Book book, String scope) =>
      Prefs().prefs.getString(_digestKey(book, scope));

  String _sessionDigestKey(Book book) =>
      _digestKey(book, CloudSyncClient.computeAccountScope(client.config));

  Future<void> rememberCopy(Book book, String digest) async {
    check();
    if (!await Prefs().prefs.setString(_sessionDigestKey(book), digest)) {
      throw const FileSystemException('Could not retain book checksum');
    }
  }

  /// Verifies a local or downloaded book file against its recorded SHA-256 or
  /// MD5 checksum (including TXT-to-EPUB conversions).
  Future<String?> verifyCopy(Book book, File file) async {
    final released = Prefs().prefs.getString(_sessionDigestKey(book));
    if (released != null) {
      final actual = (await sha256.bind(file.openRead()).first).toString();
      if (actual != released) {
        throw const FormatException('Released book checksum mismatch');
      }
      return actual;
    }
    final expected = book.md5?.trim().toLowerCase();
    if (expected == null || !RegExp(r'^[a-f0-9]{32}$').hasMatch(expected)) {
      return (await sha256.bind(file.openRead()).first).toString();
    }
    final actualMd5 = (await md5.bind(file.openRead()).first).toString();
    if (actualMd5 == expected) {
      return (await sha256.bind(file.openRead()).first).toString();
    }
    final source = book.filePath.toLowerCase().endsWith('.epub')
        ? await _textSource(file.path)
        : null;
    if (source != expected) {
      if (source != null) throw const UnverifiedTextConversion();
      throw const FormatException('Book checksum mismatch');
    }
    return (await sha256.bind(file.openRead()).first).toString();
  }
}

/// Checks whether a local [file] matches the [book]'s MD5 or TXT source marker.
Future<bool> matchesLibraryEdition(Book book, File file) =>
    matchesEditionDigest(book.md5, file);

Future<bool> matchesEditionDigest(String? sourceMd5, File file) async {
  final expected = sourceMd5?.trim().toLowerCase();
  if (expected == null || !RegExp(r'^[a-f0-9]{32}$').hasMatch(expected)) {
    return false;
  }
  if ((await md5.bind(file.openRead()).first).toString() == expected) {
    return true;
  }
  return file.path.toLowerCase().endsWith('.epub') &&
      await _textSource(file.path) == expected;
}

/// Returns true only for a local TXT-converted EPUB carrying a source marker.
Future<bool> isConvertedTxt(Book book) async {
  if (!book.filePath.toLowerCase().endsWith('.epub')) return false;
  try {
    final marker = await _textSource(book.fileFullPath);
    return marker != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(marker);
  } on FileSystemException {
    return false;
  }
}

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
