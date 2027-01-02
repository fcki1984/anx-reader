import 'dart:convert';
import 'package:anx_sync_core/chat_transcript.dart';
import 'package:anx_sync_core/web_citation_limits.dart';
import 'package:crypto/crypto.dart';
import 'package:mime/mime.dart';
import 'package:uuid/uuid.dart';

import 'chat_references.dart';
import 'chat_selection.dart';
import 'reading_origin.dart';
import 'reading_visualization.dart';
import 'tool_receipts.dart';

export 'public_chat_deltas.dart';

/// The native transcript carries branch, attachment and tool metadata. Keep it
/// as the durable format. Only the chosen path is sent to the model.
typedef Document = Map<String, dynamic>;

class ConversationConflict implements Exception {
  const ConversationConflict();
}

abstract final class ConversationCodec {
  static List _messages(Document doc) => doc['messages'] as List? ?? const [];
  // The write-only upload is stored as a native multi-part message. Browser
  // responses contain short-lived attachment coordinates, never base64.
  static ({String mime, String data}) checkedImage(Object? value) {
    if (value is! String || value.isEmpty || value.length > 8 * 1024 * 1024) {
      throw const FormatException('Invalid image size');
    }
    final bytes = base64Decode(value);
    final mime = lookupMimeType('', headerBytes: bytes);
    if (!const ['image/png', 'image/jpeg', 'image/webp'].contains(mime)) {
      throw const FormatException('Invalid image content');
    }
    return (mime: mime!, data: base64Encode(bytes));
  }

  static Document _nativeMessage(Map message) {
    if (message['type'] != null) return Document.from(message);
    final text = message['content'];
    if (text is! String) throw const ConversationConflict();
    if (message['upload'] != null) {
      if (message['role'] != 'user') throw const ConversationConflict();
      final image = checkedImage(message['upload']);
      return {
        'content': {
          'type': 'multi_modal',
          'parts': [
            {'type': 'text', 'content': text},
            {
              'type': 'image',
              'data': image.data,
              'mimeType': image.mime,
              'detail': 'auto'
            }
          ]
        },
        'type': 'human'
      };
    }
    return switch (message['role']) {
      'user' => {
          'content': {'type': 'text', 'content': text},
          'type': 'human'
        },
      'assistant' => {'content': text, 'toolCalls': [], 'type': 'ai'},
      'system' => {'content': text, 'type': 'system'},
      _ => throw const ConversationConflict(),
    };
  }

  /// Accept pre-takeover web rows without rewriting the original on read.
  static Document native(Document row) {
    final old = _messages(row);
    if (row['updatedAt'] is int && old.every((m) => m['type'] != null)) {
      return row;
    }
    final updated = row['updatedAtMs'] ?? row['createdAtMs'];
    if (updated is! int) throw const ConversationConflict();
    return {
      ...row,
      'createdAt': row['createdAtMs'] ?? updated,
      'updatedAt': updated,
      'generatedTitle': row['generatedTitle'] ?? row['title'],
      'completed': old.isNotEmpty && old.last['role'] == 'assistant',
      'messages': [for (final m in old) _nativeMessage(m as Map)],
      '_webMeta': [
        for (final m in old)
          {
            for (final k in [
              'id',
              'timestampMs',
              'citations',
              'model',
              'interruption'
            ])
              if (m[k] != null) k: m[k],
          }
      ]
    };
  }

  // Exchange only a validated model choice. Web-only receipts and metadata
  // stay on the server. Legacy rows contain just the last actual model.
  static Document? _modelChoice(Document data) {
    final messages = _messages(data);
    final extra = data['_webMeta'] as List? ?? const [];
    final id = data['serviceId'], model = data['model'];
    if (id is! String || id.isEmpty || model is! String || model.isEmpty) {
      return null;
    }
    for (var i = messages.length - 1; i >= 0; --i) {
      final message = messages[i];
      final meta = i < extra.length ? extra[i] : null;
      final route = meta is Map ? meta['_route'] : null;
      // The server can accept a question before an answer exists. A private
      // receipt on that question supersedes the last successful answer.
      final question = message['type'] == 'human' && route is Map;
      if (!question &&
          (message['type'] != 'ai' ||
              (message['toolCalls'] as List?)?.isNotEmpty == true &&
                  publicText(message) == '')) {
        continue;
      }
      final choice = route is Map
          ? {...route, 'model': question ? route['model'] : meta['model']}
          : data['modelChoice'];
      if (choice is! Map || choice['id'] != id || choice['model'] != model) {
        return null;
      }
      final mode = choice['mode'], endpoint = choice['endpoint'];
      if (mode != 'scene' &&
          !(mode == 'explicit' &&
              endpoint is String &&
              RegExp(r'^[a-f0-9]{64}:(openai|responses|anthropic|gemini)$')
                  .hasMatch(endpoint))) return null;
      return {
        'id': id,
        'model': model,
        'mode': mode,
        if (mode == 'explicit') 'endpoint': endpoint,
      };
    }
    return null;
  }

  // The web excerpt is a snapshot, not an offset in a native index. Never
  // substitute a similarly titled book or a native index locator for it.
  static Document forClient(Document row) {
    final data = native(row);
    final evidence = Document.from(data['evidence'] as Map? ?? {});
    final extra = data['_webMeta'] as List? ?? const [];
    final messages = _messages(data);
    for (final (i, meta) in extra.indexed) {
      if (i >= messages.length ||
          messages[i]['type'] != 'ai' ||
          meta is! Map ||
          meta['citations'] is! List) continue;
      // Older clients echoed back only the first 160 web snapshots. Recover
      // the original numbering from the metadata aligned with this answer,
      // but never replace an independently verified native citation.
      final existing = evidence['$i'];
      if (existing != null &&
          (existing is! Map ||
              existing['citations'] is! List ||
              !(existing['citations'] as List)
                  .every((c) => c is Map && c['snapshot'] is String))) continue;
      final citations = <Document>[];
      final used = <int>{};
      // Only the native export is constrained by older clients' decoder.
      // Keep every Web citation and its original number in _webMeta.
      var remaining = WebCitationLimits.totalExcerpt;
      for (final c in (meta['citations'] as List).whereType<Map>()) {
        final key = c['bookKey'];
        final title = c['bookTitle'];
        final text = c['excerpt'];
        final index = c['index'];
        if (index is! int ||
            index < 1 ||
            index > WebCitationLimits.count ||
            key is! String ||
            !RegExp(r'^md5:[a-f0-9]{32}$').hasMatch(key) ||
            title is! String ||
            title.isEmpty ||
            text is! String ||
            text.isEmpty ||
            text.length > WebCitationLimits.excerpt ||
            text.length > remaining ||
            !used.add(index)) continue;
        remaining -= text.length;
        final digest = sha256.convert(utf8.encode(text)).toString();
        citations.add({
          'source': {'fingerprint': key.substring(4), 'title': title},
          'number': index,
          'locator': 'anx-web:$digest',
          'digest': digest,
          'snapshot': text,
          'chapter': c['chapter']?.toString() ?? '',
          'start': 0,
          'end': text.length
        });
      }
      if (citations.isNotEmpty)
        evidence['$i'] = {
          'scope': data['scope'] == 'current_chapter' ? 'chapter' : 'whole',
          'citations': citations
        };
    }
    final choice = _modelChoice(data);
    return {
      for (final entry in data.entries)
        if (entry.key != 'modelChoice' && entry.key != '_contextSummaries')
          entry.key: entry.value,
      if (choice != null) 'modelChoice': choice,
      if (evidence.isNotEmpty) 'evidence': evidence,
    };
  }

  // The text is resolved lazily from the matching edition. Never use an
  // unverified locator as a jump target or send all excerpts on list refresh.
  static List<Document> _references(Document data, int revision, int position) {
    final evidence = data['evidence'];
    if (evidence is! Map) return [];
    final turn = evidence['$position'];
    if (turn is! Map || turn['citations'] is! List) return [];
    return [
      for (final c in (turn['citations'] as List).whereType<Map>())
        if (c['number'] is int && c['chapter'] is String)
          {
            'index': c['number'],
            'chapter': c['chapter'],
            'bookTitle': (c['source'] is Map
                    ? c['source']['title']
                    : data['bookTitle']) ??
                '原文',
            'bookKey': '',
            'locator': '',
            'excerpt': '',
            'nativeRef': {
              'sessionId': data['id'],
              'revision': revision,
              'position': position,
              'number': c['number']
            }
          }
    ];
  }

  static List<Map> parts(Map message) {
    if (message['type'] != 'human') return [];
    final body = message['content'];
    if (body is! Map) return [];
    if (body['type'] == 'multi_modal')
      return (body['parts'] as List? ?? const []).whereType<Map>().toList();
    return [body];
  }

  static String? publicText(Map message) {
    if (message['type'] == 'ai' && message['content'] is String) {
      final text = message['content'] as String;
      final open = text.lastIndexOf('<think>');
      return chatAnswerForContext(
          open > text.lastIndexOf('</think>') ? text.substring(0, open) : text);
    }
    if (message['type'] == 'tool' || message['type'] == 'system') return '';
    final fragments = parts(message);
    if (fragments.isEmpty ||
        fragments.any((p) =>
            p['type'] != 'image' &&
            (p['type'] != 'text' || p['content'] is! String))) return null;
    return fragments
        .where(
            (p) => p['type'] == 'text' && p['content'] != chatImagePlaceholder)
        .map((p) => p['content'])
        .join('\n');
  }

  static Iterable<String> searchableText(Document row) sync* {
    final data = native(row);
    yield* (data['customTags'] ?? data['generatedTags'] ?? const <String>[])
        .cast<String>();
    for (final m in _messages(data).whereType<Map>()) {
      final text = publicText(m);
      if (text != null && text.isNotEmpty) yield text;
    }
  }

  static List<Document> branch(Document session, {int? tip}) {
    final all = _messages(session);
    final parents = <int, int>{
      for (final (i, m) in all.indexed)
        if (m['parent'] is int) i: m['parent']
    };
    return [
      for (final i
          in activePath(all.length, parents, tip: tip ?? session['activeTip']))
        if (all[i]['internal'] != true) Document.from(all[i])
    ];
  }

  // A checkpoint is a view of the original path through a completed answer.
  // Keep the older boundaries so editing an earlier question or switching
  // branches cannot silently discard the summary for the original branch.
  static Map<String, Document> _summaries(Document session) {
    final values = session['_contextSummaries'] ?? session['contextSummaries'];
    return {
      for (final entry in [
        if (values is List) ...values,
        session['contextSummary'],
      ])
        if (entry case {'throughId': String id, 'text': String text}
            when id.isNotEmpty && text.trim().isNotEmpty)
          id: {'throughId': id, 'text': text}
    };
  }

  static bool _validFrontier(Map m) =>
      m['role'] == 'assistant' &&
      m['internal'] != true &&
      m['interruption'] == null &&
      m['content'] is String &&
      (m['content'] as String).trim().isNotEmpty;

  static Document? summaryForPath(Document session, List<Document> path) {
    final summaries = _summaries(session);
    if (summaries.isEmpty) return null;
    for (final row in path.reversed) {
      final match = summaries[row['id']];
      if (match != null && _validFrontier(row)) return match;
    }
    return null;
  }

  /// Reconstruct the path from the committed question, never a browser's
  /// flattened view of siblings, old images or tool output.
  static List<Map<String, String>> prompt(Document session,
      {int? tip,
      bool compressed = true,
      bool includeCurrentImage = false,
      Map<String, int>? questionPositions,
      ChatPins? pins,
      void Function(String)? onSummary}) {
    final all = branch(session, tip: tip);
    final summary = compressed ? summaryForPath(session, all) : null;
    final boundary = summary != null
        ? all.indexWhere(
            (m) => m['id'] == summary['throughId'] && m['role'] == 'assistant')
        : -1;
    final result = <Map<String, String>>[];
    for (final (index, m) in all.indexed) {
      var text = m['content'] as String;
      if (m['role'] == 'user') {
        pins?.observe(text, index <= boundary ? -1 : result.length);
      }
      if (index <= boundary) continue;
      if (m['missingImage'] == true ||
          (m['images'] != null &&
              (!includeCurrentImage || !identical(m, all.last))))
        text = '${text.trim()}\n[Image omitted]'.trim();
      // A synced native image may not include a text part.
      if (text.trim().isEmpty &&
          includeCurrentImage &&
          m['images'] != null &&
          identical(m, all.last)) {
        text = '已附图片';
      }
      if (text.trim().isEmpty) continue;
      if (result.isEmpty && boundary >= 0) {
        final checkpoint = '上文摘要\n${summary!['text']}';
        onSummary?.call(checkpoint);
        text = '$checkpoint\n\n当前问题\n$text';
      }
      if (m['role'] == 'user' && m['id'] is String) {
        questionPositions?[m['id']] = result.length;
      }
      result.add({'role': m['role'], 'content': text});
    }
    return result;
  }

  static Document web(Document row, int revision) {
    final data = native(row);
    final messages = _messages(data);
    final extra = data['_webMeta'] as List? ?? const [];
    // A web question is committed before streaming starts. Only a
    // checkpoint containing a partial answer must wait for its author.
    final stopped = messages.isNotEmpty &&
        extra.length == messages.length &&
        extra.last is Map &&
        const ['stopped', 'interrupted'].contains(extra.last['interruption']) &&
        extra.last['interruption'] == data['interruption'];
    final parents = data['messageParents'] as Map? ?? {};
    var readOnly = !stopped &&
        data['completed'] == false &&
        messages.isNotEmpty &&
        (messages.last['type'] == 'ai' || data['interruption'] != null);
    final children = <int>{};
    final leaves = <int>[];
    for (int i = 0; i < messages.length; ++i) {
      final parent = parents['$i'] ?? i - 1;
      if (parent is! int || parent < -1 || parent >= i) {
        readOnly = true;
      } else {
        children.add(parent);
      }
    }
    for (int i = 0; i < messages.length; i++) {
      if (!children.contains(i)) leaves.add(i);
    }
    if (leaves.length > 1 &&
        leaves.every((i) => messages[i]['type'] != 'ai') &&
        !(extra.length == messages.length &&
            extra.last is Map &&
            extra.last['id'] != null &&
            data['completed'] == false)) readOnly = true;
    final usedIds = <String>{
      for (final meta in extra)
        if (meta is Map && meta['id'] is String) meta['id']
    };
    final displayed = <Document>[];
    final modelChoice = _modelChoice(data);
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i] as Map;
      final human = m['type'] == 'human';
      final text = publicText(m);
      if (text == null) readOnly = true;
      final images = parts(m).where((p) => p['type'] == 'image').toList();
      final missing = parts(m).any(
          (p) => p['type'] == 'text' && p['content'] == chatImagePlaceholder);
      final toolStep = m['type'] == 'tool' ||
          m['type'] == 'system' ||
          (m['type'] == 'ai' &&
              text == '' &&
              (m['toolCalls'] as List?)?.isNotEmpty == true);
      final meta = i < extra.length && extra[i] is Map
          ? Document.from(extra[i] as Map)
          : <String, dynamic>{};
      meta.remove('_route');
      final savedOrigin = meta.remove('_readingOrigin');
      meta.remove('readingOrigin');
      final savedSelection = meta.remove('_selection');
      meta.remove('selection');
      meta.remove('selections');
      meta.remove('selectionUnavailable');
      meta.remove('legacySelectionText');
      if (human) {
        final origin = ReadingOrigin.read(savedOrigin, data['bookKey']);
        if (origin != null) meta['readingOrigin'] = origin;
        final source =
            ChatSelection.read(savedSelection, text, data['bookKey']);
        final sources =
            ChatSelection.readMany(savedSelection, text, data['bookKey']);
        if (source != null) meta['selection'] = source;
        if (sources != null) meta['selections'] = sources;
        if ((data['bookKey'] ?? '') == '' && savedSelection is List && sources == null) {
          // A damaged search snapshot must not be retried as an unbound
          // question, bypassing its edition and PDF revision checks.
          meta['selectionUnavailable'] = true;
        }
        if (source != null || sources != null) meta['quotedSelection'] = true;
      } else if (m['type'] == 'ai' && !toolStep) {
        final parent = parents['$i'] ?? i - 1;
        if (parent is int && parent >= 0 && parent < displayed.length) {
          final question = displayed[parent];
          if (question['role'] == 'user') {
            if (meta['quotedSelection'] == true &&
                question['selection'] != null) {
              meta['selection'] = question['selection'];
            } else if (meta['quotedSelection'] == true &&
                question['selections'] != null) {
              meta['selections'] = question['selections'];
            } else if (parent < extra.length &&
                extra[parent] is Map &&
                extra[parent]['_selection'] != null) {
              // Never treat a damaged versioned record as a legacy quote.
              // Its shortened citation does not identify a safe target.
              meta.remove('quotedSelection');
            } else if (meta['quotedSelection'] != true) {
              final legacy = ChatSelection.legacyText(
                  question['content'], meta['citations'], data['bookKey']);
              if (legacy != null) meta['legacySelectionText'] = legacy;
            }
          }
        }
      }
      final savedSteps = meta.remove('toolSteps');
      final steps = messageToolReceipts(m, savedSteps,
          allowLegacy: i >= extra.length || extra[i] == null);
      if (steps.isNotEmpty) meta['toolSteps'] = steps;
      // A model can return the exact text of an old local fallback.
      // Keep the stored interruption state; any saved answer can be retried.
      meta.remove('visualization');
      if (visualizationSummary(data, i) case final view?) {
        meta['visualization'] = view;
      }
      // Proposals carry a private plan. Only send fields needed for review.
      final proposals = meta.remove('proposals');
      if (m['type'] == 'ai' && proposals is List) {
        meta['proposals'] = [
          for (final p in proposals.whereType<Map>())
            {
              for (final key in const [
                'id',
                'tool',
                'state',
                'title',
                'sessionId',
                'bookKey',
                'before',
                'after',
                'shelfBatch',
                'originals',
                'rule'
              ])
                if (p[key] != null) key: p[key],
            }
        ];
      }
      if (m['type'] == 'ai' &&
          meta['citations'] == null &&
          data['evidence'] != null) {
        final refs = _references(data, revision, i);
        if (refs.isNotEmpty) meta['citations'] = refs;
      }
      var fallback = '${row['id']}_$i';
      while (!usedIds.add(fallback)) {
        fallback += '~';
      }
      displayed.add({
        'id': fallback,
        ...meta,
        if (data['sentAt']?['$i'] is int) 'timestampMs': data['sentAt']['$i'],
        if (data['usage']?['$i'] is Map) 'usage': data['usage']['$i'],
        if (toolStep) 'internal': true,
        if (parents['$i'] != null) 'parent': parents['$i'],
        if (images.isNotEmpty)
          'images': [
            for (final (n, _) in images.indexed)
              {
                'sessionId': row['id'],
                'revision': revision,
                'position': i,
                'part': n
              }
          ],
        if (missing) 'missingImage': true,
        'role': human ? 'user' : 'assistant',
        'content': text ?? '请使用原生客户端查看此消息',
      });
    }
    final records = _summaries(data);
    final summaries = <Document>[
      if (records.isNotEmpty)
        for (final row in displayed)
          if (_validFrontier(row) && records[row['id']] != null)
            records[row['id']]!,
    ];
    Document? current;
    if (summaries.isNotEmpty && !readOnly) {
      final path = branch({
        'messages': displayed,
        if (leaves.contains(data['activeTip'])) 'activeTip': data['activeTip'],
      });
      current = summaryForPath({'contextSummaries': summaries}, path);
    }
    return {
      for (final k in [
        'id',
        'customTitle',
        'bookKey',
        'roleId',
        'scope',
        'pinned',
        'archived',
      ])
        if (data[k] != null) k: data[k],
      if (current != null) 'contextSummary': current,
      if (summaries.length > (current == null ? 0 : 1))
        'contextSummaries': summaries,
      if (messages.isNotEmpty) ...{
        if (data['serviceId'] is String) 'serviceId': data['serviceId'],
        if (data['model'] is String) 'model': data['model'],
        if (modelChoice != null) 'modelSelection': modelChoice['mode'],
        if (modelChoice?['endpoint'] != null)
          'modelEndpoint': modelChoice!['endpoint'],
      },
      'title': data['generatedTitle'] ?? data['title'],
      'createdAtMs': data['createdAt'],
      'updatedAtMs': data['updatedAt'],
      if (leaves.length > 1) 'leaves': leaves,
      if (leaves.contains(data['activeTip'])) 'activeTip': data['activeTip'],
      if (data['customTags'] != null) 'customTags': data['customTags'],
      if (data['generatedTags'] != null) 'generatedTags': data['generatedTags'],
      'messages': displayed,
      'revision': revision,
      'readOnly': readOnly,
    };
  }

  static int _checkedTip(Document session, Object? tip) {
    final all = _messages(session);
    final leaves = session['leaves'] as List? ?? [all.length - 1];
    if (tip is! int ||
        tip < 0 ||
        !leaves.contains(tip) ||
        all[tip]['internal'] == true) {
      throw const ConversationConflict();
    }
    return tip;
  }

  // Older native transcripts embed editable previews in the reply envelope.
  // Their opaque local receipt must stay with the original session. Retain
  // ordinary read receipts, the answer and any historical visualization.
  static Document _cloneMessage(Map message) {
    final copy = Document.from(message);
    if (message['type'] != 'ai') return copy;
    for (final key in const ['content', 'reasoningContent']) {
      final text = message[key];
      if (text is! String || !text.contains('<tool-step')) continue;
      copy[key] =
          text.replaceAllMapped(RegExp(r'<tool-step\s+[^>]*?/>'), (tag) {
        final step = parseReasoningContent(tag[0]!).toolSteps.firstOrNull;
        if (step == null ||
            step.status == 'pending' ||
            const {'create_book_note', 'bookshelf_organize', 'apply_book_tags'}
                .contains(step.name)) {
          return '';
        }
        return tag[0]!;
      });
    }
    return copy;
  }

  /// Keep the displayed name, order, branches and attachments. A restored
  /// conversation is a fresh identity, so use the same validated transcript
  /// as a clone and do not revive any outstanding tool approvals or drafts.
  static Document restored(Document data, int revision, String id, int now) {
    final session = web(data, revision);
    if (session['readOnly'] == true) throw const ConversationConflict();
    final messages = _messages(session);
    final copy = messages.isEmpty
        ? <String, dynamic>{'id': id, 'messages': [], 'updatedAt': now}
        : clone(data, revision, id, session['activeTip'] ?? messages.length - 1,
            now);
    copy.remove('customTitle');
    copy.remove('fieldUpdates');
    for (final key in const [
      'createdAt',
      'bookKey',
      'bookTitle',
      'customTitle',
      'generatedTitle',
      'title',
      'pinned',
      'archived',
      'generatedTags',
      'customTags',
      'roleId',
      'scope',
      'fieldUpdates'
    ]) {
      if (data.containsKey(key)) copy[key] = data[key];
    }
    return copy;
  }

  /// Clone durable transcript data only. Browser coordinates are derived from
  /// the new session and revision, never copied from the old presentation.
  static Document clone(
      Document source, int revision, String id, int tip, int now) {
    final data = native(source);
    final session = web(data, revision);
    final publicMessages = _messages(session);
    if (session['readOnly'] == true) throw const ConversationConflict();
    _checkedTip(session, tip);
    final original =
        data['customTitle'] ?? data['generatedTitle'] ?? data['title'] ?? '新对话';
    final extra = data['_webMeta'] as List? ?? const [];
    return {
      'id': id,
      'createdAt': now,
      'updatedAt': now,
      'customTitle': '$original（副本）',
      'activeTip': tip,
      'fieldUpdates': {'customTitle': now * 1000, 'activeTip': now * 1000},
      'messages': [
        for (final message in _messages(data)) _cloneMessage(message)
      ],
      for (final key in const [
        'bookKey',
        'bookTitle',
        'messageParents',
        'branchIds',
        'attachmentHashes',
        'evidence',
        'usage',
        '_memoryAnchors',
        'sentAt',
        'completed',
        'interruption',
        'generatedTitle',
        'generatedTags',
        'customTags',
        'roleId',
        'scope',
        'contextSummary',
        '_contextSummaries',
        'model',
        'modelChoice',
        'serviceId'
      ])
        if (data[key] != null) key: data[key],
      if (extra.isNotEmpty)
        '_webMeta': [
          for (final (index, m) in extra.indexed)
            if (m is Map)
              {
                for (final key in const [
                  'id',
                  'timestampMs',
                  'citations',
                  'model',
                  'interruption',
                  'visualization',
                  'quotedSelection',
                  '_selection',
                  'memoryCount',
                  '_route'
                ])
                  if (m[key] != null) key: m[key],
                if (index < publicMessages.length &&
                    publicMessages[index]['readingOrigin'] != null)
                  '_readingOrigin': publicMessages[index]['readingOrigin'],
                // A clone is a new write. Copy only the revalidated timeline,
                // never private fields from an old or imported receipt.
                if (m['toolSteps'] is List &&
                    index < publicMessages.length &&
                    publicMessages[index]['toolSteps'] is List)
                  'toolSteps': [
                    for (final step in publicMessages[index]['toolSteps'])
                      if (step['status'] != 'pending' &&
                          step['requiresConfirmation'] != true)
                        step,
                  ]
              }
            else
              null,
        ],
    };
  }

  // Regenerate any visible answer. Only an unanswered leaf may be retried
  // by question ID. Skip internal tool records on the way to its question.
  static int questionForRetry(Document session, Object? answerId) {
    final messages = _messages(session);
    if (session['readOnly'] == true ||
        answerId is! String ||
        messages.isEmpty) {
      throw const ConversationConflict();
    }
    final leaves = session['leaves'] as List? ?? [messages.length - 1];
    final index = messages.indexWhere((m) => m['id'] == answerId);
    if (index < 0 ||
        messages[index]['internal'] == true ||
        (messages[index]['role'] == 'user' && !leaves.contains(index))) {
      throw const ConversationConflict();
    }
    var cursor = index;
    while (cursor >= 0) {
      final m = messages[cursor];
      if (m['internal'] != true) {
        if (m['role'] == 'user') {
          if (m['missingImage'] == true ||
              (m['images'] as List? ?? const []).length > 1) {
            throw const ConversationConflict();
          }
          return cursor;
        }
        if (cursor != index || m['role'] != 'assistant')
          throw const ConversationConflict();
      }
      final previous = m['parent'] ?? cursor - 1;
      if (previous is! int || previous < -1 || previous >= cursor)
        throw const ConversationConflict();
      cursor = previous;
    }
    throw const ConversationConflict();
  }

  /// The web API may append and update metadata. It cannot replace messages,
  /// including after a compression or a delayed response to a deleted chat.
  static Document append(Document? old, Document next, int revision) {
    if ((next['revision'] ?? 0) != revision) throw const ConversationConflict();
    final previous = old == null ? null : web(old, revision);
    final sent = _messages(next);
    final before = previous == null ? const [] : _messages(previous);
    if (sent.length < before.length || previous?['readOnly'] == true) {
      throw const ConversationConflict();
    }
    for (var i = 0; i < before.length; i++) {
      if (sent[i] is! Map ||
          ['id', 'role', 'content'].any((k) => sent[i][k] != before[i][k])) {
        throw const ConversationConflict();
      }
    }
    final base = old == null ? <String, dynamic>{} : native(old);
    if (previous != null &&
        next.containsKey('bookKey') &&
        (previous['bookKey'] ?? '') != (next['bookKey'] ?? '')) {
      throw const ConversationConflict();
    }
    final updated = next['updatedAtMs'] as int;
    final changes = Document.from(base['fieldUpdates'] as Map? ?? {});
    if (next.containsKey('customTags')) {
      if (next['customTags'] is! List) throw const ConversationConflict();
      next = {
        ...next,
        'customTags': normalizeChatTags(List<String>.from(next['customTags']))
      };
    }
    for (final key in ['pinned', 'archived', 'customTitle', 'customTags']) {
      if (next.containsKey(key) &&
          jsonEncode(next[key]) != jsonEncode(base[key])) {
        changes[key] = updated * 1000;
      }
    }
    final parents = Document.from(base['messageParents'] as Map? ?? {});
    final branchIds = Document.from(base['branchIds'] as Map? ?? {});
    final added = sent.length > before.length;
    if (next.containsKey('_retry')) {
      // Only an authenticated stream can set this (the PUT drops private keys).
      if (previous == null ||
          sent.length != before.length + 1 ||
          sent.last is! Map ||
          sent.last['role'] != 'assistant') {
        throw const ConversationConflict();
      }
      final parent = questionForRetry(previous, next['_retry']);
      if (parent != before.length - 1) parents['${before.length}'] = parent;
      if (before[parent]['id'] != next['_retry']) {
        branchIds['${before.length}'] = const Uuid().v4();
      }
    } else if (next['editMessageId'] != null) {
      if (previous == null ||
          sent.length != before.length + 1 ||
          sent.last is! Map ||
          sent.last['role'] != 'user') {
        throw const ConversationConflict();
      }
      final tip = _checkedTip(previous, next['continueFrom']);
      final source = before.indexWhere(
          (m) => m['id'] == next['editMessageId'] && m['role'] == 'user');
      if (source < 0 ||
          !branch(previous, tip: tip)
              .any((m) => m['id'] == next['editMessageId'])) {
        throw const ConversationConflict();
      }
      parents['${before.length}'] = before[source]['parent'] ?? source - 1;
      branchIds['${before.length}'] = const Uuid().v4();
    } else if (added && previous?['leaves'] != null) {
      final tip = _checkedTip(previous!, next['continueFrom']);
      if (tip != before.length - 1) parents['${before.length}'] = tip;
    }
    final activeTip =
        added ? sent.length - 1 : next['activeTip'] ?? previous?['activeTip'];
    if (!added && activeTip != null) {
      if (previous == null) throw const ConversationConflict();
      _checkedTip(previous, activeTip);
    }
    final saveTip = activeTip != null &&
        (parents.isNotEmpty || previous?['activeTip'] != null);
    if (saveTip && (added || activeTip != previous?['activeTip'])) {
      final last = changes['activeTip'] as int? ?? 0;
      changes['activeTip'] = updated * 1000 > last ? updated * 1000 : last + 1;
    }
    for (final m in sent.skip(before.length)) {
      if (m is! Map ||
          !const ['user', 'assistant'].contains(m['role']) ||
          m.containsKey('type') ||
          m['internal'] == true ||
          m['content'] is! String) {
        throw const ConversationConflict();
      }
    }
    final combined = <dynamic>[...before, ...sent.skip(before.length)];
    // Editing a previous question appends a new question. Reuse one existing
    // image only on explicit request, without a second browser upload.
    if (combined.length == before.length + 1 &&
        combined.last['reuseImageOf'] != null) {
      final last = combined.last as Map;
      final index = before.indexWhere((m) =>
          m['id'] == last['reuseImageOf'] &&
          m['role'] == 'user' &&
          m['missingImage'] != true);
      if (index < 0 ||
          last['upload'] != null ||
          last['role'] != 'user' ||
          next['editMessageId'] != last['reuseImageOf']) {
        throw const ConversationConflict();
      }
      final images =
          parts(_messages(base)[index]).where((p) => p['type'] == 'image');
      if (images.length != 1) throw const ConversationConflict();
      combined.last = {
        ...last,
        'upload': checkedImage(images.single['data']).data
      };
    }
    // Normalize only newly appended questions. Never rewrite saved history.
    for (var i = before.length; i < combined.length; i++) {
      final message = combined[i] as Map;
      if (message['role'] == 'user' &&
          (message['content'] as String).trim().isEmpty) {
        if (message['upload'] == null) {
          throw const FormatException('Empty question without image');
        }
        combined[i] = {...message, 'content': '已附图片'};
      }
    }
    final ids = <String>{};
    for (final message in combined) {
      if (message is! Map ||
          message['id'] is! String ||
          !ids.add(message['id'] as String)) {
        throw const ConversationConflict();
      }
    }
    final normalized = native({
      for (final k in [
        'id',
        'bookKey',
        'title',
        'createdAtMs',
        'updatedAtMs',
        'customTags',
        'scope',
        'roleId',
        'customTitle',
        'pinned',
        'archived'
      ])
        if (next.containsKey(k)) k: next[k],
      // Computed preview references carry a revision and expire on append.
      'messages': [
        for (final m in combined)
          if (m['citations'] is List &&
              (m['citations'] as List)
                  .whereType<Map>()
                  .any((c) => c.containsKey('nativeRef')))
            (Document.from(m)..remove('citations'))
          else
            m
      ],
    });
    final meta = normalized['_webMeta'] as List;
    final oldMeta = base['_webMeta'] as List? ?? const [];
    // Only the server can attach actionable results. Never accept copies from
    // a browser, even on a session title edit or a concurrent branch append.
    for (var i = 0; i < before.length; i++) {
      if (i >= oldMeta.length || oldMeta[i] is! Map) {
        // A title edit creates web metadata for legacy native messages. Keep
        // their already sanitized summaries, never a copy sent by the browser.
        if (before[i]['toolSteps'] != null) {
          meta[i]['toolSteps'] = before[i]['toolSteps'];
        }
        continue;
      }
      for (final key in [
        'proposals',
        'visualization',
        'toolSteps',
        'quotedSelection',
        '_selection',
        'memoryCount',
        '_route'
      ]) {
        if (oldMeta[i][key] != null) meta[i][key] = oldMeta[i][key];
      }
      if (before[i]['readingOrigin'] != null) {
        meta[i]['_readingOrigin'] = before[i]['readingOrigin'];
      }
    }
    // Supplied by the authenticated stream only. A title/role edit or a
    // browser PUT may echo public fields but cannot assign the destination.
    if (added && next['_modelSelection'] != null) {
      meta.last['_route'] = {
        'id': next['_service'],
        'mode': next['_modelSelection'],
        if (combined.last['role'] == 'user') 'model': next['_model'],
        if (next['_modelEndpoint'] != null) 'endpoint': next['_modelEndpoint'],
      };
    }
    if (added &&
        (next['_selection'] is Document || next['_selection'] is List ||
            next['_readingOrigin'] is Document)) {
      // Atomic Web submissions pin this when the question commits, even if
      // the model subsequently fails. Older clients commit in two requests.
      final question = combined.last['role'] == 'user'
          ? combined.length - 1
          : parents['${combined.length - 1}'] ?? combined.length - 2;
      if (question is! int ||
          question < 0 ||
          question >= combined.length ||
          combined[question]['role'] != 'user') {
        throw const ConversationConflict();
      }
      final selected = next['_selection'];
      final text = combined[question]['content'] as String;
      if (selected is Document) {
        meta[question]['_selection'] ??= ChatSelection.store(selected, text);
      } else if (selected is List) {
        meta[question]['_selection'] ??= ChatSelection.storeMany(selected, text);
      }
      final origin = ReadingOrigin.read(
          next['_readingOrigin'], next['bookKey'] ?? base['bookKey']);
      if (origin != null) meta[question]['_readingOrigin'] ??= origin;
    }
    if (added && combined.last['role'] == 'assistant') {
      if (next['_memoryCount'] is int) {
        meta.last['memoryCount'] = next['_memoryCount'];
      }
      if (next['_quotedSelection'] == true) {
        meta.last['quotedSelection'] = true;
      }
      if (next['_toolSteps'] is List) {
        final steps = messageToolReceipts(
            const {'type': 'ai'}, next['_toolSteps'],
            allowLegacy: false);
        if (steps.isNotEmpty) meta.last['toolSteps'] = steps;
      }
      if (next['_proposals'] is List)
        meta.last['proposals'] = next['_proposals'];
      if (next['_visualization'] is Map)
        meta.last['visualization'] = next['_visualization'];
    }
    final sentAt = Document.from(base['sentAt'] as Map? ?? {});
    for (final (i, m) in combined.indexed) {
      if (m['role'] == 'user' && m['timestampMs'] is int)
        sentAt['$i'] ??= m['timestampMs'];
    }
    // Only previous server checkpoints and this one requested checkpoint
    // are eligible. Ignore any browser-supplied archive, including on PUT.
    final previousSummaries = _summaries(base);
    final submitted = _summaries({'contextSummary': next['contextSummary']});
    final clear =
        next.containsKey('contextSummary') && next['contextSummary'] == null;
    final checkpoints = <String, Document>{...previousSummaries, ...submitted};
    Document? currentSummary;
    if (checkpoints.isNotEmpty) {
      final valid = <String>{
        for (final row in combined.whereType<Map>())
          if (_validFrontier(row)) row['id'] as String,
      };
      checkpoints.removeWhere((id, _) => !valid.contains(id));
      // Reconstruct from the server-validated edge list, never supplied
      // parent fields. A clear applies only to checkpoints on this path.
      final path = activePath(
          combined.length,
          {
            for (final edge in parents.entries)
              int.parse(edge.key): edge.value as int
          },
          tip: activeTip);
      // A deliberate rebuild can end earlier than the previous checkpoint.
      // Keep neither a superseded later result on this same path nor a
      // browser's stale archive in preference to the freshly chosen one.
      final requested = submitted.keys.firstOrNull;
      if (!added &&
          requested != null &&
          checkpoints.containsKey(requested) &&
          requested != previous?['contextSummary']?['throughId']) {
        final through = path.indexWhere((i) => combined[i]['id'] == requested);
        if (through >= 0) {
          for (final i in path.skip(through + 1)) {
            checkpoints.remove(combined[i]['id']);
          }
        }
      }
      for (final index in path.reversed) {
        final id = combined[index]['id'];
        if (clear) {
          checkpoints.remove(id);
        } else {
          currentSummary ??= checkpoints[id];
        }
      }
    }
    final interruption =
        combined.isNotEmpty && combined.last['role'] == 'assistant'
            ? combined.last['interruption']
            : null;
    return {
      for (final entry in base.entries)
        if (!const {
              'interruption',
              'contextSummary',
              'contextSummaries',
              '_contextSummaries'
            }.contains(entry.key) &&
            !(entry.key == 'modelChoice' &&
                added &&
                (combined.last['role'] == 'assistant' ||
                    next['_modelSelection'] != null)))
          entry.key: entry.value,
      ...normalized,
      // Session metadata updates must not turn a hand-written title into
      // the generated title, or erase the latter on partial updates.
      if (base['generatedTitle'] != null)
        'generatedTitle': base['generatedTitle'],
      if (const ['stopped', 'interrupted'].contains(interruption)) ...{
        'completed': false,
        'interruption': interruption
      },
      'createdAt': base['createdAt'] ?? normalized['createdAt'],
      'fieldUpdates': changes,
      if (parents.isNotEmpty) 'messageParents': parents,
      if (branchIds.isNotEmpty) 'branchIds': branchIds,
      if (saveTip) 'activeTip': activeTip,
      if (sentAt.isNotEmpty) 'sentAt': sentAt,
      if (next['_answerUsage'] is Map && combined.length > before.length)
        'usage': {
          ...?base['usage'] as Map?,
          '${combined.length - 1}': next['_answerUsage']
        },
      if (next['_model'] != null) 'model': next['_model'],
      if (next['_service'] != null) 'serviceId': next['_service'],
      if (next['customTitle'] == null && next.containsKey('customTitle'))
        'customTitle': null,
      if (currentSummary != null) 'contextSummary': currentSummary,
      if (checkpoints.length > (currentSummary == null ? 0 : 1))
        '_contextSummaries': checkpoints.values.toList(),
      'messages': [
        ..._messages(base),
        ..._messages(normalized).skip(before.length)
      ],
    };
  }

  // The client reserializes messages via ChatMessage.toMap() before hashing.
  // Earlier web-only rows stored the same keys in a different order.
  static Object _versionMessage(Map m) {
    final content = m['content'];
    if (m['type'] == 'human' && content is Map && content['type'] == 'text') {
      return {
        'content': {'type': 'text', 'content': content['content']},
        'type': 'human'
      };
    }
    if (m['type'] == 'human' && content is Map) {
      Map canonical(Map p) => switch (p['type']) {
            'image' => {
                'type': 'image',
                'data': p['data'],
                'mimeType': p['mimeType'],
                'detail': p['detail'] ?? 'auto'
              },
            'multi_modal' => {
                'type': 'multi_modal',
                'parts': [for (final part in p['parts']) canonical(part)]
              },
            _ => {'type': 'text', 'content': p['content']}
          };
      return {'content': canonical(content), 'type': 'human'};
    }
    if (m['type'] == 'tool')
      return {
        'content': content,
        'toolCallId': m['toolCallId'],
        'type': 'tool'
      };
    if (m['type'] == 'ai') {
      return {
        'content': content,
        if ((m['reasoningContent'] as String?)?.isNotEmpty == true)
          'reasoningContent': m['reasoningContent'],
        'toolCalls': m['toolCalls'] ?? const [],
        'type': 'ai',
      };
    }
    if (m['type'] == 'system') return {'content': content, 'type': 'system'};
    return m;
  }

  // Same ordered serialization as AiChatHistoryEntry.messageVersions.
  static List<String> messageVersions(Document row) {
    final data = native(row);
    final versions = <String>[];
    final parents = data['messageParents'] as Map? ?? const {};
    final branches = data['branchIds'] as Map? ?? const {};
    final attachments = data['attachmentHashes'] as Map? ?? const {};
    String hash(String s) => sha256.convert(utf8.encode(s)).toString();
    for (final (i, m) in _messages(data).indexed) {
      final index = parents['$i'] ?? i - 1;
      if (index is! int || index < -1 || index >= i)
        throw const ConversationConflict();
      final parent = index < 0 ? data['id'] : versions[index];
      final body =
          attachments['$i'] ?? hash(jsonEncode(_versionMessage(m as Map)));
      final branch = branches['$i'];
      versions.add(
          hash(branch == null ? '$parent/$body' : '$parent/$body/$branch'));
    }
    return versions;
  }

  /// Mirrors AiChatHistoryEntry.cleanupVersion. A missing entry in a partial
  /// upload is not consent to clear a later revision, even with a fresh cursor.
  static String cleanupVersion(Document row) {
    final data = native(row);
    final fields = Document.from(data['fieldUpdates'] as Map? ?? {});
    String? title(String key) {
      final text = data[key]?.toString().trim();
      return text == null || text.isEmpty ? null : text;
    }

    return sha256
        .convert(utf8.encode(jsonEncode([
          data['id'],
          data['createdAt'],
          data['updatedAt'],
          data['completed'] == true,
          title('customTitle'),
          title('generatedTitle'),
          data['customTags'],
          data['generatedTags'] ?? const [],
          data['pinned'] == true,
          data['archived'] == true,
          {for (final key in fields.keys.toList()..sort()) key: fields[key]},
          messageVersions(data)..sort(),
        ])))
        .toString();
  }

  /// Use the parent and content to align a message across branch reordering.
  /// A repeated phrase in a different branch is not the same source.
  static List<int> _messageKeys(
      Document row, Map<(int, String), int> byParent) {
    final ids = <int>[];
    final parents = row['messageParents'] as Map? ?? const {};
    final attachments = row['attachmentHashes'] as Map? ?? const {};
    final messages = _messages(row);
    for (var i = 0; i < messages.length; i++) {
      final parent = parents[i.toString()] ?? i - 1;
      final m = messages[i];
      if (parent is! int || parent < -1 || parent >= i || m is! Map) {
        throw const ConversationConflict();
      }
      final signature = jsonEncode([
        m['type'],
        row['branchIds']?['$i'],
        attachments[i.toString()] ??
            sha256
                .convert(utf8.encode(jsonEncode(_versionMessage(m))))
                .toString(),
      ]);
      ids.add(byParent.putIfAbsent(
          (parent == -1 ? -1 : ids[parent], signature), () => byParent.length));
    }
    return ids;
  }

  /// Keep web citations on their original replies even when two offline
  /// follow-ups are inserted in a different order by the native merger.
  static Document mergeNative(Document previous, Document incoming) {
    final old = native(previous);
    final before = _messages(old);
    final after = List.of(_messages(incoming));
    if (incoming['messages'] is! List || after.length < before.length) {
      throw const ConversationConflict();
    }
    final extra = old['_webMeta'] as List? ?? const [];
    final keys = <(int, String), int>{};
    // Older clients can echo a branched transcript without its new optional
    // fields. Realign unambiguous rows and retain their original identities.
    // Ambiguous duplicates are still rejected by the subtree check below.
    final restoreIds = old['branchIds'] is Map && incoming['branchIds'] == null;
    final from = _messageKeys(
        restoreIds ? (Document.of(old)..remove('branchIds')) : old, keys);
    final to = _messageKeys(incoming, keys);
    final candidates = <int, List<int>>{};
    for (final (i, key) in to.indexed) {
      (candidates[key] ??= []).add(i);
    }
    // Duplicate siblings have the same ancestor/content hash. Match their
    // descendants too. Never guess based on DFS order or copy a citation twice.
    List<String> subtrees(Document doc, List<int> ids) {
      final edges = doc['messageParents'] as Map? ?? const {};
      final children = List.generate(ids.length, (_) => <String>[]);
      final hashes = List.filled(ids.length, '');
      for (var i = ids.length - 1; i >= 0; i--) {
        hashes[i] = sha256
            .convert(utf8.encode(jsonEncode([ids[i], children[i]..sort()])))
            .toString();
        final parent = edges['$i'] ?? i - 1;
        if (parent >= 0) children[parent].add(hashes[i]);
      }
      return hashes;
    }

    List<String>? oldTrees, newTrees;
    final aligned = <int, dynamic>{};
    final branches = <String, String>{};
    int? selected;
    var prefix = (incoming['messageParents'] as Map?)?.isNotEmpty != true;
    final used = <int>{};
    for (final (i, key) in from.indexed) {
      var matches = candidates[key] ?? const <int>[];
      if (matches.length > 1) {
        prefix = false;
        oldTrees ??= subtrees(old, from);
        newTrees ??= subtrees(incoming, to);
        matches = [
          for (final j in matches)
            if (newTrees[j] == oldTrees[i]) j
        ];
        if (matches.length != 1) throw const ConversationConflict();
      }
      if (matches.isEmpty) {
        prefix = false;
        if (i == from.length - 1 &&
            old['completed'] == false &&
            before[i]['type'] == 'ai') continue;
        throw const ConversationConflict();
      }
      final j = matches.single;
      if (!used.add(j)) throw const ConversationConflict();
      if (restoreIds && old['branchIds']['$i'] is String) {
        branches['$j'] = old['branchIds']['$i'];
      }
      if (old['activeTip'] == i) selected = j;
      if (i != j) prefix = false;
      // A peer may hold only a placeholder or have recompressed the same
      // image for its cache. A matched immutable message keeps its original.
      if (parts(before[i]).any((p) => p['type'] == 'image')) {
        after[j] = before[i];
      }
      if (i < extra.length) aligned[j] = extra[i];
    }
    // A summary is usable only on paths that contain its original answer.
    // Every match above also verified the complete parent chain.
    final summary = old['contextSummary'];
    final summaryArchive = _summaries(old);
    final boundarySurvived = summary is Map &&
        summary['throughId'] is String &&
        aligned.entries.any((e) =>
            e.value is Map &&
            e.value['id'] == summary['throughId'] &&
            after[e.key]['type'] == 'ai');
    // A rename or an older client echoing the same transcript cannot
    // change the original model pin. A native continuation supplies its own.
    final sameTurn = before.length == after.length &&
        used.length == before.length &&
        old['serviceId'] == incoming['serviceId'] &&
        old['model'] == incoming['model'];
    final nativeChoice = sameTurn
        ? old['modelChoice']
        : _modelChoice(Document.of(incoming)..remove('_webMeta'));
    return {
      if (old['_memoryAnchors'] is Map) '_memoryAnchors': old['_memoryAnchors'],
      if (old['scope'] != null) 'scope': old['scope'],
      if (incoming['roleId'] is String)
        'roleId': incoming['roleId']
      else if (old['roleId'] != null)
        'roleId': old['roleId'],
      if ((prefix || boundarySurvived) && old['contextSummary'] != null)
        'contextSummary': old['contextSummary'],
      if (old['_contextSummaries'] is List)
        '_contextSummaries': [
          for (final entry in aligned.entries)
            if (entry.value is Map &&
                after[entry.key]['type'] == 'ai' &&
                summaryArchive[entry.value['id']] != null)
              summaryArchive[entry.value['id']],
        ],
      if (extra.isNotEmpty)
        '_webMeta':
            prefix ? extra : [for (var j = 0; j < to.length; j++) aligned[j]],
      for (final entry in incoming.entries)
        if (!{
          'scope',
          'roleId',
          '_webMeta',
          '_memoryAnchors',
          'contextSummary',
          'contextSummaries',
          '_contextSummaries',
          'skillId',
          'modelChoice'
        }.contains(entry.key))
          entry.key: entry.value,
      if (nativeChoice != null) 'modelChoice': nativeChoice,
      if (branches.isNotEmpty) 'branchIds': branches,
      if (selected != null &&
          incoming['activeTip'] == null &&
          after.length == before.length)
        'activeTip': selected,
      'messages': after,
    };
  }
}
