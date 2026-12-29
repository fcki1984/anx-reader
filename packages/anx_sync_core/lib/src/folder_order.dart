import 'dart:convert';

import 'hlc.dart';

/// The old manualOrder list contains book keys from both shelves. An explicit
/// empty order is a reset for just one shelf, including future imports.
abstract final class FolderOrder {
  static const shelves = ['book', 'comic'];
  static String shelfOf(String format) =>
      format.toLowerCase() == 'cbz' ? 'comic' : 'book';

  static bool accepts(String? owner, String shelf) =>
      shelves.contains(shelf) && (owner == 'mixed' || owner == shelf);

  static List<String>? parseKeys(Object? value) {
    try {
      final keys = value is String ? jsonDecode(value) : value;
      if (keys is List && keys.every((k) => k is String)) {
        return keys.cast<String>().toSet().toList();
      }
    } on FormatException {
      // Invalid legacy rows must not prevent the rest of the shelf loading.
    }
    return null;
  }

  static Map<String, dynamic> decode(String? raw) {
    if (raw == null) return {};
    try {
      final map = jsonDecode(raw);
      if (map is Map) {
        return {
          for (final shelf in shelves)
            if (map[shelf] is Map && parseKeys(map[shelf]['keys']) != null)
              shelf: {
                'keys': parseKeys(map[shelf]['keys']),
                'hlc': map[shelf]['hlc']?.toString(),
              },
        };
      }
    } on FormatException {
      // A damaged extension falls back to the legacy order.
    }
    return {};
  }

  static List<String> keys(
      String? orders, String? legacy, String shelf, Iterable<String> members) {
    final active = members.toSet();
    final list = parseKeys(decode(orders)[shelf]?['keys']) ??
        parseKeys(legacy) ??
        const <String>[];
    return list.where(active.contains).toList();
  }

  static String edit(String? orders, String shelf, List<String> keys,
      [HlcTimestamp? stamp]) {
    final entries = decode(orders);
    entries[shelf] = {'keys': keys, 'hlc': stamp?.encode()};
    return jsonEncode(entries);
  }

  /// SQLite writes local edits without a clock. Stamp only those edits during
  /// snapshot extraction. A retry of the same snapshot keeps the prior clock.
  static String? stamp(String? raw, String? previous, HlcTimestamp stamp) {
    final orders = decode(raw);
    final old = decode(previous);
    for (final shelf in shelves) {
      final order = orders[shelf];
      if (order != null && order['hlc'] == null) {
        order['hlc'] =
            jsonEncode(order['keys']) == jsonEncode(old[shelf]?['keys'])
                ? old[shelf]['hlc']
                : stamp.encode();
      }
    }
    return orders.isEmpty ? previous : jsonEncode(orders);
  }

  static String? merge(String? a, String? b) {
    final first = decode(a), second = decode(b);
    final merged = <String, dynamic>{};
    for (final shelf in shelves) {
      final left = first[shelf], right = second[shelf];
      if (left == null && right == null) continue;
      merged[shelf] = left == null ||
              right != null &&
                  HlcTimestamp.parse(right['hlc']) >
                      HlcTimestamp.parse(left['hlc'])
          ? right
          : left;
    }
    return merged.isEmpty ? null : jsonEncode(merged);
  }

  /// Keep an older reader's projection usable without pinning a shelf that
  /// never had a manual order. Preserve unrelated and temporarily trashed keys.
  static String project(
      String? legacy, Set<String> members, List<String> keys) {
    final old = parseKeys(legacy) ?? const <String>[];
    var i = 0;
    final result = <String>[];
    for (final key in old) {
      if (!members.contains(key)) {
        result.add(key);
      } else if (i < keys.length) {
        result.add(keys[i++]);
      }
    }
    return jsonEncode([...result, ...keys.skip(i)]);
  }
}
