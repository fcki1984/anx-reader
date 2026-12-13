import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/thematic_reading.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

typedef TopicAnchor = ({String locator, String digest});

/// The input to a round is independent of the quotes the model chose to cite.
/// Retain only locators and hashes, including for rounds with no AI answer.
class TopicSelection {
  const TopicSelection(this.book, this.term, this.anchors);

  final CitationBook book;
  final String term;
  final List<TopicAnchor> anchors;

  factory TopicSelection.capture(TopicSource source, String term) =>
      TopicSelection(source.book, term, [
        for (final passage in source.passages)
          (locator: passage.locator, digest: BookCitation.hash(passage))
      ]);

  Map<String, Object> toJson() => {
        'title': book.title,
        'fingerprint': book.fingerprint,
        'term': term,
        'anchors': [
          for (final a in anchors) {'locator': a.locator, 'digest': a.digest}
        ]
      };

  factory TopicSelection.fromJson(Object? value) {
    if (value
        case {
          'title': String title,
          'fingerprint': String fingerprint,
          'term': String term,
          'anchors': List references,
        }
        when title.isNotEmpty &&
            RegExp(r'^[a-f0-9]{32}$').hasMatch(fingerprint) &&
            references.length <= 4) {
      final anchors = <TopicAnchor>[];
      for (final ref in references) {
        if (ref case {'locator': String locator, 'digest': String digest}
            when locator.isNotEmpty &&
                locator.length <= 8192 &&
                RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
          anchors.add((locator: locator, digest: digest));
        } else {
          throw const FormatException('Invalid selection');
        }
      }
      return TopicSelection(
          (title: title, fingerprint: fingerprint), term, anchors);
    }
    throw const FormatException('Invalid book');
  }

  Future<({Book book, TopicSource source})?> restore() async {
    final match = await resolveTopicBook(book);
    if (match == null) return null;
    final passages = <BookPassage>[];
    for (final a in anchors) {
      final passage =
          await BookIndex.instance.resolve(match, a.locator, a.digest);
      if (passage != null &&
          BookCitation.hash(passage) == a.digest &&
          passage.locator == a.locator) {
        passages.add(passage);
      }
    }
    if (await topicFingerprint(match) != book.fingerprint) return null;
    return (book: match, source: (book: book, passages: passages));
  }
}

class TopicRecord {
  TopicRecord(
      {required this.question,
      required this.a,
      required this.b,
      this.thoughts = '',
      this.chatId,
      String? id,
      DateTime? savedAt})
      : id = id ?? const Uuid().v4(),
        savedAt = savedAt ?? DateTime.now();

  final String id;
  final DateTime savedAt;
  final String question;
  final TopicSelection a;
  final TopicSelection b;
  final String thoughts;
  final String? chatId;

  Map<String, Object> toJson() => {
        'version': 1,
        'id': id,
        'time': savedAt.millisecondsSinceEpoch,
        'question': question,
        'a': a.toJson(),
        'b': b.toJson(),
        'thoughts': thoughts,
        if (chatId != null) 'chat': chatId!,
      };

  static final _validId =
      RegExp(r'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$');

  factory TopicRecord.fromJson(Object? data) {
    if (data
        case {
          'version': 1,
          'id': String id,
          'time': int time,
          'question': String question,
          'a': final a,
          'b': final b,
          'thoughts': String thoughts,
        }
        when _validId.hasMatch(id) &&
            question.trim().isNotEmpty &&
            time >= 0 &&
            time < 8640000000000000) {
      final left = TopicSelection.fromJson(a);
      final right = TopicSelection.fromJson(b);
      if (left.book.fingerprint != right.book.fingerprint) {
        return TopicRecord(
            id: id,
            savedAt: DateTime.fromMillisecondsSinceEpoch(time),
            question: question,
            a: left,
            b: right,
            thoughts: thoughts,
            chatId: data['chat'] is String ? data['chat'] as String : null);
      }
    }
    throw const FormatException('Invalid reading record');
  }

  /// Legacy and synced chats have only the actually cited subset. Verify the
  /// original pair and its user message before offering to continue it.
  static TopicRecord? fromChat(AiChatHistoryEntry entry) {
    final quotes = entry.evidence[1]?.citations;
    if (entry.messages.length < 2 ||
        quotes == null ||
        quotes.isEmpty ||
        quotes.length.isOdd ||
        quotes.length > 6) return null;
    final left = quotes.first.source;
    final right = quotes[1].source;
    if (left == null || right == null || left.fingerprint == right.fingerprint)
      return null;
    final text = chatMessageDisplayContent(entry.messages.first);
    final suffix = '\n\nA · ${left.title}\nB · ${right.title}';
    if (!text.endsWith(suffix)) return null;
    final question = text.substring(0, text.length - suffix.length).trim();
    if (question.isEmpty) return null;
    final anchors = [<TopicAnchor>{}, <TopicAnchor>{}];
    for (final (i, c) in quotes.indexed) {
      if (c.source != (i.isEven ? left : right) || c.number != i + 1)
        return null;
      anchors[i % 2].add((locator: c.locator, digest: c.digest));
    }
    return TopicRecord(
        question: question,
        a: TopicSelection(left, '', anchors.first.toList()),
        b: TopicSelection(right, '', anchors.last.toList()),
        chatId: entry.id);
  }

  bool includesChat(TopicRecord cited) =>
      chatId != null &&
      chatId == cited.chatId &&
      question == cited.question &&
      a.book == cited.a.book &&
      b.book == cited.b.book &&
      cited.a.anchors.every(a.anchors.contains) &&
      cited.b.anchors.every(b.anchors.contains);
}

typedef TopicRecords = ({List<TopicRecord> items, bool unreadable});

/// Per-device, immutable snapshots. A damaged or interrupted write never
/// prevents opening another snapshot. No text is added to chat sync.
class TopicRecordStore {
  static Future<Directory> _folder() async =>
      Directory(p.join(await getAnxDataBasesPath(), 'topic_readings'));

  static Future<void> save(TopicRecord record) async {
    final data = record.toJson();
    TopicRecord.fromJson(data);
    final folder = await _folder();
    await folder.create(recursive: true);
    final file = File(p.join(folder.path, '${record.id}.json'));
    if (await file.exists()) throw StateError('Reading already saved');
    final pending = File('${file.path}.tmp');
    await pending.writeAsString(jsonEncode(data), flush: true);
    await pending.rename(file.path);
  }

  static Future<TopicRecords> load() async {
    final folder = await _folder();
    final items = <TopicRecord>[];
    var unreadable = false;
    if (await folder.exists()) {
      await for (final file in folder.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.json')) continue;
        try {
          final record =
              TopicRecord.fromJson(jsonDecode(await file.readAsString()));
          if (p.basename(file.path) == '${record.id}.json') {
            items.add(record);
          } else {
            unreadable = true;
          }
        } catch (_) {
          unreadable = true;
        }
      }
    }
    items.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return (items: items, unreadable: unreadable);
  }

  static Future<void> delete(TopicRecord record) async {
    if (!TopicRecord._validId.hasMatch(record.id))
      throw const FormatException();
    final folder = await _folder();
    final file = File(p.join(folder.path, '${record.id}.json'));
    if (await file.exists()) await file.delete();
  }
}
