import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/font.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/load_default_font.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:path/path.dart' as p;

import 'cloud_sync_client.dart';

/// Reading preferences refer to a font/background by a hash of its name.
/// Install verified files before resolving these references. A missing file on
/// either side after agreement is a removal, not a new file to mirror back.
class ReadingAssets {
  ReadingAssets(this.client, this.store, this.root, this.check);
  final CloudSyncClient client;
  final SyncMetaStore store;
  final String root;
  final void Function() check;
  static const _images = {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'bmp',
    'heic',
    'avif'
  };
  static final _reserved =
      RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])\.', caseSensitive: false);
  static bool supported(String name, String kind) {
    final ext = p.extension(name);
    return name.isNotEmpty &&
        !name.startsWith('.') &&
        !_reserved.hasMatch(name) &&
        !name.contains(RegExp(r'[\x00-\x1f<>:"/\\|?*]')) &&
        utf8.encode(name).length <= 255 &&
        ext.isNotEmpty &&
        (kind == 'font' ? supportedFontExtensions : _images)
            .contains(ext.substring(1).toLowerCase());
  }

  Future<void> sync(void Function() uploaded, void Function() applied,
      void Function(String)? onConflict) async {
    var collision = false;
    void conflict(String kind, String name) {
      collision = true;
      onConflict?.call('$kind/$name');
    }

    for (final kind in ['font', 'bgimg']) {
      check();
      final dir = Directory(p.join(root, kind));
      await dir.create();
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException('Invalid reading asset directory');
      }
      final key = 'assets.v1.$kind';
      final old = await store.getKv(key);
      final seen = old == null
          ? <String, dynamic>{}
          : jsonDecode(old) as Map<String, dynamic>;
      final remote = {
        for (final a in await client.listAssets(kind))
          if (supported(a.name, kind)) a.name: a
      };
      final local = {
        for (final f in await dir.list(followLinks: false).toList())
          if (f is File && supported(p.basename(f.path), kind))
            p.basename(f.path): f
      };
      final names = {...local.keys, ...remote.keys};
      final folded = <String>{}, ambiguous = <String>{};
      for (final name in names) {
        if (!folded.add(name.toLowerCase())) ambiguous.add(name.toLowerCase());
      }
      seen.removeWhere((name, _) => !names.contains(name));
      for (final name in names) {
        check();
        if (ambiguous.contains(name.toLowerCase())) {
          conflict(kind, name);
          continue;
        }
        final file = local[name];
        final asset = remote[name];
        if (file == null) {
          if (seen[name] == asset!.sha256) continue;
          final path = p.join(dir.path, name);
          final bytes = await client.downloadAsset(kind, name);
          if (bytes == null ||
              bytes.length != asset.sizeBytes ||
              sha256.convert(bytes).toString() != asset.sha256) {
            throw const FormatException(
                'Reading asset changed during download');
          }
          final temp = await Directory(root).createTemp('.reading-');
          try {
            final staged = await File(p.join(temp.path, 'download'))
                .writeAsBytes(bytes, flush: true);
            check();
            if (await FileSystemEntity.type(path, followLinks: false) !=
                    FileSystemEntityType.notFound ||
                await FileSystemEntity.type(dir.path, followLinks: false) !=
                    FileSystemEntityType.directory) {
              conflict(kind, name);
              continue;
            }
            await staged.rename(path);
          } finally {
            await temp.delete(recursive: true);
          }
          applied();
          seen[name] = asset.sha256;
        } else if (asset == null) {
          if (seen[name] != null) continue;
          final bytes = await file.readAsBytes();
          // HomePage installs this in every library, even before a user
          // imports anything. Skip only the exact copy shipped on all clients.
          if (kind == 'font' &&
              name == defaultFontName &&
              listEquals(bytes, await defaultFontBytes())) {
            continue;
          }
          check();
          await client.uploadAsset(kind, name, bytes, createOnly: true);
          seen[name] = sha256.convert(bytes).toString();
          uploaded();
        } else {
          if (await file.length() != asset.sizeBytes ||
              (await sha256.bind(file.openRead()).first).toString() !=
                  asset.sha256) {
            conflict(kind, name);
            continue;
          }
          seen[name] = asset.sha256;
        }
      }
      check();
      final encoded = jsonEncode(seen);
      if (encoded != old) await store.setKv(key, encoded);
    }
    // Never resolve the same filename to two different editions of an asset.
    if (collision) {
      throw const FormatException('Conflicting reading asset names');
    }
  }
}
