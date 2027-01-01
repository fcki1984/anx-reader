import 'dart:convert';

import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import '../search/fts_service.dart';
import '../services/chat_references.dart';
import '../services/chat_selection.dart';
import '../services/conversation_codec.dart';
import 'api_helpers.dart';

// The reader receives JSON numbers, so Dart must observe the same exact
// integer boundary as Number.isSafeInteger in the browser.
bool _safeIndex(int index) => index > 0 && index <= 9007199254740991;

// Match the markers rendered by replyBlocks.ts. The saved answer and its
// numbered evidence stay authoritative, including after a branch is edited.
Set<int> usedPassageNumbers(Document answer) {
  final ids = <int>{};
  final plain = StringBuffer();
  String? fence;
  var interactive = false;
  final delimiter = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
  for (final line in (answer['content'] as String).split('\n')) {
    final edge = delimiter.firstMatch(line);
    if (fence == null && edge != null) {
      fence = edge[1]!;
      interactive = fence == '```' &&
          const {'pick', 'compare', 'mindmap', 'cards'}
              .contains(edge[2]!.trim());
    } else if (fence != null &&
        edge != null &&
        edge[1]!.startsWith(fence) &&
        edge[2]!.trim().isEmpty) {
      fence = null;
    } else if (fence == null || interactive) {
      plain.writeln(line);
    }
  }
  final prose = plain.toString().replaceAll(RegExp(r'(`+)[^`]*?\1'), ' ');
  final marker = RegExp(
      r'(?<![!\\])\[\s*(?:(sources?|来源|來源|出处|出處)(?:\s*[:：]\s*|\s+))?([1-9][^\[\]\n]*)\](?!\(|:)',
      caseSensitive: false);
  for (final m in marker.allMatches(prose)) {
    final group = m[1] == null
        ? m[2]!
        : m[2]!.replaceAll(RegExp(r'[（(][^()（）]+[）)]'), ' ');
    final values = group.split(RegExp('[,，、]')).map((n) => n.trim());
    if (!values.every(RegExp(r'^[1-9]\d*$').hasMatch)) continue;
    for (final value in values) {
      final number = int.tryParse(value);
      if (number != null && _safeIndex(number)) ids.add(number);
    }
  }
  final view = answer['visualization'];
  if (view is Map) {
    for (final v
        in [view, ...?view['additionalViews'] as List?].whereType<Map>()) {
      // At save time the tool supplies a validated text-only fallback.
      // Its public summary has available=false, but still shows its sources.
      final textOnly = v['text'] is String &&
          (v['text'] as String).trim().isNotEmpty &&
          v['title'] is String &&
          (v['title'] as String).trim().isNotEmpty;
      if ((textOnly ||
              v['available'] == true ||
              (v['available'] == null && v['html'] is String)) &&
          v['sources'] is List) {
        ids.addAll((v['sources'] as List).whereType<int>().where(_safeIndex));
      }
    }
  }
  return ids;
}

// Match saved indices, not list positions. A duplicated number cannot
// identify which source was cited. Check each candidate only once.
Map<int, Map?> _citedSources(List candidates, Set<int> numbers) {
  final refs = <int, Map?>{};
  for (final source in candidates.whereType<Map>()) {
    final index = source['index'];
    if (index is! int || !numbers.contains(index)) continue;
    refs[index] = refs.containsKey(index) ? null : source;
  }
  return refs;
}

bool _epubRange(String locator) =>
    locator.startsWith('epubcfi(') &&
    locator.contains('!') &&
    locator.contains(',');

Future<String?> _indexedRange(FtsSearchService fts, Map source) async {
  final entity = source['entityKey'], anchor = source['anchor'];
  if (entity is! String || anchor is! String || source['format'] != 'epub')
    return null;
  final hit = fts.selectedPassage(
      source['bookKey'], source['fileSha256'], entity, anchor,
      paragraph: source['text'] != null);
  if (hit == null || hit.preview != (source['text'] ?? source['excerpt']))
    return null;
  final range = await fts.selectedLocator(hit);
  return range != null && _epubRange(range) ? range : null;
}

// A rebuild may invalidate a search anchor. Keep the range of each cited
// block on its answer, without changing the lookup used by citation preview.
Future<List<Document>> retainDiscussionRanges(FtsSearchService fts,
    String reply, List<Document> citations, Document? visualization) async {
  if (!citations.any((c) => c['format'] == 'epub' && c['anchor'] != null))
    return citations;
  final used = _citedSources(citations,
      usedPassageNumbers({'content': reply, 'visualization': visualization}));
  final saved = <Document>[];
  for (final c in citations) {
    String? range;
    if (identical(used[c['index']], c) && !_epubRange(c['locator'] ?? '')) {
      try {
        range = await _indexedRange(fts, c);
      } on Object {
        // An unavailable source must not prevent the answer being saved.
      }
    }
    saved.add(range == null ? c : {...c, 'discussionLocator': range});
  }
  return saved;
}

String _question(Document question) {
  var prompt = chatInstruction(question['content']);
  final quote = ChatSelection.quotedText(question);
  if (quote != null && prompt.startsWith('「$quote」')) {
    prompt = prompt.substring(quote.length + 2).trim();
  }
  return String.fromCharCodes(
      (prompt.isEmpty ? quote ?? '' : prompt).runes.take(96));
}

Future<List<Document>> discussionQuestions(
    Document session, Future<Object?> Function(Map source) locate) async {
  final messages = (session['messages'] as List).cast<Document>();
  final parents = <int>[], turns = <int>[];
  final siblings = <int, int>{};
  final questions = <int, Document>{};
  for (final (i, m) in messages.indexed) {
    final parent = (m['parent'] ?? i - 1) as int;
    if (parent >= i || parent < -1) return [];
    final visible = parent >= 0 && messages[parent]['internal'] == true
        ? parents[parent]
        : parent;
    parents.add(visible);
    final user = m['role'] == 'user';
    turns.add((visible < 0 ? 0 : turns[visible]) + (user ? 1 : 0));
    if (m['internal'] == true) continue;
    final version = siblings.update(visible, (v) => v + 1, ifAbsent: () => 1);
    final locators = <Object>{};
    if (user) {
      for (final source
          in (m['selections'] as List? ?? [m['selection']]).whereType<Map>()) {
        if (await locate(source) case final value?) locators.add(value);
      }
      questions[i] = {
        'sessionId': session['id'],
        'title': session['customTitle'] ?? session['title'],
        if (session['archived'] == true) 'archived': true,
        'messageId': m['id'],
        'turn': turns[i],
        'version': version,
        'snippet': _question(m),
        'locators': locators.toList(),
        'answers': <Document>[],
      };
    } else if (questions[visible] case final question?) {
      if (m['citations'] is List) {
        final sources = _citedSources(m['citations'], usedPassageNumbers(m));
        for (final source in sources.values.whereType<Map>()) {
          if (await locate(source) case final value?) locators.add(value);
        }
      }
      if (locators.isNotEmpty || question['locators'].isNotEmpty) {
        question['answers'].add({
          'answerId': m['id'],
          'version': version,
          'locators': locators.toList()
        });
      }
    }
  }
  return questions.values
      .where((q) => q['locators'].isNotEmpty || q['answers'].isNotEmpty)
      .toList();
}

// Return a compact projection for this edition only. The reader intersects
// actual CFI paths or PDF coordinates locally when the selection changes.
Future<Response> passageDiscussions(
    Request request, CloudDatabase db, FtsSearchService fts) async {
  final params = request.url.queryParameters;
  final key = params['bookKey'], sha = params['fileSha256'];
  if (key == null || key.isEmpty || sha == null || sha.isEmpty) {
    return jsonError(400, 'missing_edition', '请选择书籍版本。');
  }
  final book = db.getBook(key);
  Response changed() => jsonError(409, 'edition_changed', '原文或讨论已变化，请重新选择。');
  if (book == null || book.record.isDeleted || book.fileSha256 != sha)
    return changed();
  final pdf = book.format.toLowerCase() == 'pdf';
  final page = int.tryParse(params['page'] ?? '');
  final revision = db.historyRevision;
  final results = <Document>[];
  final cache = <String, Future<Object?>>{};
  Future<Object?> resolve(Map source) async {
    final locator =
        (source['discussionLocator'] ?? source['locator']) as String? ?? '';
    if (!pdf && _epubRange(locator)) return locator;
    // OCR boxes are coordinates on the original page. Edits can invalidate
    // text offsets, but do not move an image region in this same edition.
    if (pdf && locator.startsWith('pdf-rect:v1:')) return locator;
    int? oldPage;
    if (pdf && locator.startsWith('pdf-sel:v1:')) {
      if (source['pdfRevision'] == null ||
          source['pdfRevision'] == fts.currentPassageSource(key)?.revision) {
        return locator;
      }
      final saved =
          RegExp(r'^pdf-sel:v1:p=(\d+)&s=\d+&e=\d+$').firstMatch(locator);
      if (saved == null) return null;
      oldPage = int.tryParse(saved[1]!);
    }
    if (!pdf) {
      final range = await _indexedRange(fts, source);
      if (range != null) return range;
    }
    // A verified range can identify even a single glyph. Without one,
    // a lone character is not enough context to infer the original passage.
    final text = source['text'] ?? source['excerpt'];
    if (text is! String ||
        RegExp(r'[\p{L}\p{N}]', unicode: true).allMatches(text).take(2).length <
            2) return null;
    // A clipped preview, title, page number or repeated sentence is not
    // sufficient evidence. For PDF.js the text layer has its own offsets.
    if (text.startsWith('…') || text.endsWith('…')) return null;
    if (pdf) {
      if (page == null || page < 1) return null;
      final section = source['sectionIndex'];
      if (section != null && section != page - 1) return null;
      if (oldPage != null || locator.isNotEmpty || section != null) {
        return oldPage == page ||
                locator == 'epubcfi(/6/${page * 2})' ||
                (locator.isEmpty && section == page - 1)
            ? {'page': page, 'text': text}
            : null;
      }
    }
    final exact = await fts.passagePage(text, book: key, exact: true, limit: 2);
    if (!exact.complete || exact.total != 1 || exact.hits.length != 1)
      return null;
    final hit = exact.hits.single;
    if (hit.fileSha256 != sha ||
        source['sectionIndex'] != null &&
            source['sectionIndex'] != hit.sectionIndex ||
        locator.isNotEmpty && locator != hit.locator) return null;
    if (pdf) {
      return hit.sectionIndex + 1 == page ? {'page': page, 'text': text} : null;
    }
    return fts.selectedLocator(hit, matchOnly: true);
  }

  Future<Object?> locate(Map source) async {
    if (source['bookKey'] != key || source['fileSha256'] != sha) return null;
    final signature = jsonEncode([
      for (final k in [
        'locator',
        'discussionLocator',
        'pdfRevision',
        'format',
        'text',
        'excerpt',
        'entityKey',
        'anchor',
        'sectionIndex'
      ])
        source[k]
    ]);
    try {
      return await cache.putIfAbsent(signature, () => resolve(source));
    } on Object {
      return null;
    }
  }

  final rows = db.db.select('''
    SELECT payload_json, server_seq FROM ai_sessions
    WHERE is_deleted=0 AND instr(payload_json,?)>0 ORDER BY server_seq DESC
  ''', [sha]);
  for (final row in rows) {
    try {
      final view = ConversationCodec.web(
          jsonDecode(row['payload_json']), row['server_seq']);
      results.addAll(await discussionQuestions(view, locate));
    } on Object {
      // Unreadable legacy rows must not suppress valid discussions.
    }
  }
  final current = db.getBook(key);
  if (current == null ||
      current.record.isDeleted ||
      current.fileSha256 != sha ||
      revision != db.historyRevision) return changed();
  return jsonOk({'questions': results});
}
