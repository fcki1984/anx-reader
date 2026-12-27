import 'dart:convert';
import 'package:anx_sync_core/chat_transcript.dart' show chatImagePlaceholder;
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import '../services/conversation_codec.dart';

/// Read all devices before applying deletes. A missing row on one device
/// cannot clear a branch that another device still has.
class LegacyConversations {
  final rows = <String, Document>{};
  final _deletes = <String, int>{};
  final _clears = <String, Set<String>>{};
  final _seen = <String, Set<String>>{};
  final _checkpoints = <String>{};
  int images = 0, missingImages = 0;
  int get deleted => _deletes.length;
  int cleared = 0;

  void read(dynamic raw,
      {Map<int, String>? localBooks, Directory? imageDir, String? device}) {
    final doc = raw is List ? {'conversations': raw} : raw as Document;
    if (device != null &&
        doc['deviceId'] != null &&
        doc['deviceId'] != device) {
      throw const FormatException('Wrong conversation owner');
    }
    for (final e in Map<String, int>.from(doc['tombstones'] ?? {}).entries) {
      if (e.key.isEmpty || e.value <= 0)
        throw const FormatException('Invalid deletion');
      if (e.value > (_deletes[e.key] ?? 0)) _deletes[e.key] = e.value;
    }
    for (final (key, values) in [
      ('ordinaryClears', _clears),
      ('deletedMessages', _seen)
    ]) {
      for (final e in (doc[key] as Map? ?? {}).entries) {
        (values[e.key] ??= <String>{}).addAll(List<String>.from(e.value));
      }
    }
    final entries = doc['conversations'] ??
        doc['entries'] ??
        doc['sessions'] ??
        doc['history'];
    final items = entries is Map
        ? [
            for (final e in entries.entries) {'id': e.key, ...(e.value as Map)}
          ]
        : entries as List;
    for (final item in items) {
      final row = Document.from(item as Map);
      final id = row['id'] as String;
      if (id.isEmpty || row['updatedAt'] is! int || row['messages'] is! List) {
        throw const FormatException('Invalid conversation');
      }
      // Inspect the device snapshot before converting older text and images.
      final checkpoint = device != null &&
          doc['schemaVersion'] == 2 &&
          doc['deviceId'] == device &&
          doc['conversations'] is List &&
          _plainCheckpoint(row);
      final local = row.remove('bookId');
      if (local != null && row['bookKey'] == null) {
        if (localBooks?[local] == null)
          throw const FormatException('Unresolved conversation book');
        row['bookKey'] = localBooks![local];
      }
      for (final m in row['messages']) {
        if (m['type'] == 'human') {
          if (m['content'] is String)
            m['content'] = {'type': 'text', 'content': m['content']};
          _content(m['content'], imageDir);
        } else {
          if (!const {'ai', 'system', 'tool', 'custom'}.contains(m['type']) ||
              m['content'] is! String ||
              m['type'] == 'tool' && m['toolCallId'] is! String ||
              m['type'] == 'custom' && m['role'] is! String)
            throw const FormatException('Invalid message');
          for (final call in m['toolCalls'] as List? ?? const []) {
            if (call['name'] is! String ||
                call['id'] is! String ||
                call['argumentsRaw'] is! String ||
                call['arguments'] != null && call['arguments'] is! Map)
              throw const FormatException('Invalid tool call');
          }
        }
      }
      if (row['attachmentHashes'] != null && row['attachmentHashes'] is! Map) {
        throw const FormatException('Invalid attachment hashes');
      }
      ConversationCodec.messageVersions(row);
      final previous = rows[id];
      final merged = previous == null ? row : _merge(previous, row);
      rows[id] = merged;
      if (previous == null && checkpoint) {
        _checkpoints.add(id);
      } else if (!checkpoint || !identical(previous, merged)) {
        // A divergent copy could have changed the last turn or its parent.
        _checkpoints.remove(id);
      }
    }
  }

  // 2.0.17 saves an empty AI placeholder before receiving the first token,
  // then checkpoints the same reply. Do not infer this for a tool or branch.
  static bool _plainCheckpoint(Document row) {
    final messages = row['messages'] as List;
    if (row['completed'] != false ||
        row['createdAt'] is! int ||
        row['serviceId'] is! String ||
        row['model'] is! String ||
        messages.isEmpty ||
        messages.length.isOdd ||
        const [
          'messageParents',
          'interruption',
          '_webMeta',
          'attachmentHashes',
          'evidence',
          'bookId'
        ].any(row.containsKey)) return false;
    for (final (i, m) in messages.indexed) {
      if (m is! Map) return false;
      final c = m['content'];
      if (i.isEven) {
        if (m['type'] != 'human' ||
            m.length != 2 ||
            c is! Map ||
            c.length != 2 ||
            c['type'] != 'text' ||
            c['content'] is! String ||
            c['content'].trim().isEmpty ||
            c['content'] == chatImagePlaceholder) return false;
      } else if (m['type'] != 'ai' ||
          m.length != 3 ||
          c is! String ||
          m['toolCalls'] is! List ||
          m['toolCalls'].isNotEmpty) {
        return false;
      }
    }
    return true;
  }

  void _content(Map c, Directory? imageDir) {
    switch (c['type']) {
      case 'text':
        if (c['content'] is! String)
          throw const FormatException('Invalid text');
      case 'multi_modal':
        for (final part in c['parts'] as List) {
          _content(part, imageDir);
        }
      case 'image':
        final data = c['data'] as String;
        const prefix = 'anx-img-cache://';
        if (!data.startsWith(prefix)) return;
        final name = data.substring(prefix.length);
        final match =
            RegExp(r'^img_([a-f0-9]{16})\.(jpg|png)$').firstMatch(name);
        if (match == null)
          throw const FormatException('Invalid image reference');
        final file =
            imageDir == null ? null : File(p.join(imageDir.path, name));
        if (file == null || !file.existsSync()) {
          c
            ..clear()
            ..['type'] = 'text'
            ..['content'] = chatImagePlaceholder;
          missingImages++;
          return;
        }
        final bytes = file.readAsBytesSync();
        if (!sha256.convert(bytes).toString().startsWith(match[1]!))
          throw const FormatException('Image digest mismatch');
        c['data'] = base64Encode(bytes);
        images++;
      default:
        throw const FormatException('Unknown content');
    }
  }

  void finish() {
    rows.removeWhere((id, row) {
      if (_deletes.containsKey(id)) return true;
      if (row['pinned'] != true &&
          row['archived'] != true &&
          _clears[id]?.contains(ConversationCodec.cleanupVersion(row)) ==
              true) {
        cleared++;
        return true;
      }
      return false;
    });
  }

  // Keep the source fingerprint unmodified. Only a fresh, offline import has
  // no active generation job. The live sync and web checkpoint rules stand.
  Document bundle(int baseRevision, {bool importing = false}) => {
        'baseRevision': baseRevision,
        'conversations': [
          for (final row in rows.values)
            if (importing && _checkpoints.contains(row['id']))
              {
                '_webMeta': [
                  for (int i = 1; i < row['messages'].length; i++) null,
                  {'interruption': 'interrupted'},
                ],
                // Match AiChatHistoryEntry.toJson order so a native echo
                // compares byte-for-byte equal and retains the original HLC.
                for (final field in row.entries) ...{
                  field.key: field.value,
                  if (field.key == 'completed') 'interruption': 'interrupted',
                },
              }
            else
              row,
        ],
        'tombstones': _deletes,
        'deletedMessages': {
          for (final id in _deletes.keys)
            id: (_seen[id] ?? <String>{}).toList()..sort()
        },
        'ordinaryClears': {
          for (final e in _clears.entries) e.key: e.value.toList()..sort()
        },
      };
  bool get hasHistory =>
      rows.isNotEmpty || _deletes.isNotEmpty || _clears.isNotEmpty;

  // Match the native message tree by content and parent, carrying per-message
  // metadata with its message when two offline replies become siblings.
  Document _merge(Document a, Document b) {
    if (a['bookKey'] != null &&
        b['bookKey'] != null &&
        a['bookKey'] != b['bookKey']) {
      throw const FormatException('Same conversation id in different books');
    }
    if (jsonEncode(a) == jsonEncode(b)) return a;
    final latest = (a['updatedAt'] as int) > (b['updatedAt'] as int) ||
            a['updatedAt'] == b['updatedAt'] && a['completed'] == true
        ? a
        : b;
    final out = {
      ...latest,
      if (a['bookKey'] != null || b['bookKey'] != null)
        'bookKey': a['bookKey'] ?? b['bookKey']
    };
    String comparable(dynamic value) =>
        value is List ? value.join('\n') : value?.toString() ?? '';
    final revisions = <String, int>{};
    for (final field in [
      'customTitle',
      'generatedTitle',
      'customTags',
      'generatedTags',
      'archived',
      'pinned'
    ]) {
      final left = a['fieldUpdates']?[field] as int? ?? 0;
      final right = b['fieldUpdates']?[field] as int? ?? 0;
      final useA = left != right
          ? left > right
          : comparable(a[field]).compareTo(comparable(b[field])) >= 0;
      if (left > 0 || right > 0) revisions[field] = useA ? left : right;
      final value = (useA ? a : b)[field];
      if (value == null) {
        out.remove(field);
      } else {
        out[field] = value;
      }
    }
    if (revisions.isNotEmpty) out['fieldUpdates'] = revisions;
    final messages = <String, Map>{}, children = <String, Set<String>>{};
    final extra = <String, Document>{
      for (final k in ['attachmentHashes', 'evidence', 'sentAt', 'usage']) k: {}
    };
    final drafts = <String>{}, finished = <String>{};
    for (final row in [a, b]) {
      final ids = ConversationCodec.messageVersions(row);
      if (ids.toSet().length != ids.length)
        throw const FormatException('Ambiguous duplicate message');
      for (final (i, id) in ids.indexed) {
        final parent = row['messageParents']?['$i'] ?? i - 1;
        (children[parent < 0 ? '' : ids[parent]] ??= <String>{}).add(id);
        final m = row['messages'][i] as Map;
        messages.putIfAbsent(id, () => m);
        if (m['type'] == 'ai') {
          if (row['completed'] == false && i == ids.length - 1) {
            drafts.add(id);
          } else {
            finished.add(id);
          }
        }
        for (final e in extra.entries) {
          final value = row[e.key]?['$i'];
          if (value == null) continue;
          final prior = e.value[id];
          if (prior == null ||
              e.key == 'sentAt' && (value as int) < (prior as int) ||
              e.key == 'evidence' &&
                  jsonEncode(value).compareTo(jsonEncode(prior)) < 0)
            e.value[id] = value;
        }
      }
    }
    drafts.removeAll(finished);
    final parents = <String, int>{}, ids = <String>[];
    final stack = [('', -1)];
    while (stack.isNotEmpty) {
      final (id, parent) = stack.removeLast();
      if (id.isNotEmpty) {
        if (parent != ids.length - 1) parents['${ids.length}'] = parent;
        ids.add(id);
      }
      final next = children[id] ?? <String>{};
      for (final child in (next.toList()..sort()).reversed) {
        if (drafts.contains(child) &&
            next.any((sibling) =>
                sibling != child &&
                messages[sibling]!['type'] == 'ai' &&
                (messages[sibling]!['content'] as String)
                    .startsWith(messages[child]!['content']) &&
                (finished.contains(sibling) ||
                    messages[sibling]!['content'] !=
                        messages[child]!['content']))) continue;
        stack.add((child, ids.length - 1));
      }
    }
    out['messages'] = [for (final id in ids) messages[id]];
    out.remove('messageParents');
    if (parents.isNotEmpty) out['messageParents'] = parents;
    for (final e in extra.entries) {
      out.remove(e.key);
      final values = {
        for (final (i, id) in ids.indexed)
          if (e.value.containsKey(id)) '$i': e.value[id]
      };
      if (values.isNotEmpty) out[e.key] = values;
    }
    return out;
  }
}
