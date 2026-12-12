import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';

/// One snapshot per book in the device's single-writer directory. The regular
/// device manifest advertises digests, so idle sync needs no extra requests.
class BookMemorySync {
  static final _md5 = RegExp(r'^[0-9a-f]{32}$');
  static final _device = RegExp(r'^[a-zA-Z0-9_-]+$');

  static Future<Map<String, String>> run({
    required BookMemory memory,
    required SyncClientBase client,
    required String localDeviceId,
    required Map<String, Map<String, String>> remoteHashes,
    required Set<String> bookKeys,
    void Function(Object error)? onFailure,
    void Function()? onUploaded,
  }) async {
    final books = bookKeys.where(_md5.hasMatch).toSet();
    if (books.isEmpty) return {};
    for (final device in remoteHashes.entries) {
      final id = device.key;
      if (id == localDeviceId || !_device.hasMatch(id)) continue;
      final received = await memory.receipts(id);
      for (final item in device.value.entries) {
        final key = item.key;
        if (!books.contains(key) || received[key]?.digest == item.value) {
          continue;
        }
        try {
          final bytes = await client.readBytes(
            'anx/sync_v2/devices/$id/book_memory/$key.json',
          );
          // A peer may still be publishing a newer manifest. Retry next cycle.
          if (bytes == null || sha256.convert(bytes).toString() != item.value) {
            onFailure
                ?.call(const FormatException('Missing or invalid book memory'));
            continue;
          }
          await memory.merge(key, _decode(bytes, key));
          await memory.recordTransfer(id, key, item.value);
        } catch (e) {
          onFailure?.call(e);
          AnxLog.warning(
              'SyncV2: book memory download skipped for $id/$key (${e.runtimeType})');
        }
      }
    }

    final published = <String, String>{};
    final revisions = await memory.revisions();
    final sent = await memory.receipts(localDeviceId);
    final directory = 'anx/sync_v2/devices/$localDeviceId/book_memory';
    var created = false;
    for (final key in revisions.keys.where(books.contains).toList()..sort()) {
      final previous = sent[key];
      if (previous != null) {
        published[key] = previous.digest;
        if (previous.revision == revisions[key]) continue;
      }
      try {
        final snapshot = await memory.snapshot(key);
        final bytes = Uint8List.fromList(utf8.encode(jsonEncode({
          'version': 1,
          'bookKey': key,
          'entries': {
            for (final item in snapshot.entries.entries)
              item.key: {
                'updatedAt': item.value.updatedAt,
                'value': item.value.value,
              },
          },
        })));
        final digest = sha256.convert(bytes).toString();
        if (!created) {
          await client.mkdirAll(directory);
          created = true;
        }
        await client.writeBytesAtomic('$directory/$key.json', bytes);
        onUploaded?.call();
        await memory.recordTransfer(
          localDeviceId,
          key,
          digest,
          revision: snapshot.revision,
        );
        published[key] = digest;
      } catch (e) {
        onFailure?.call(e);
        AnxLog.warning(
            'SyncV2: book memory upload skipped for $key (${e.runtimeType})');
      }
    }
    return published;
  }

  static Map<String, MemoryEntry> _decode(Uint8List bytes, String bookKey) {
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map ||
        json['version'] != 1 ||
        json['bookKey'] != bookKey ||
        json['entries'] is! Map) {
      throw const FormatException('Invalid book memory snapshot');
    }
    final entries = <String, MemoryEntry>{};
    for (final item in (json['entries'] as Map).entries) {
      final key = item.key;
      final payload = item.value;
      if (key is! String || key.isEmpty || payload is! Map) continue;
      final timestamp = payload['updatedAt'];
      final value = payload['value'];
      if (timestamp is! int ||
          timestamp <= 0 ||
          timestamp >= 0x7fffffffffffffff ||
          value is! String ||
          value.trim().isEmpty) {
        continue;
      }
      entries[key] = (updatedAt: timestamp, value: value);
    }
    return entries;
  }
}
