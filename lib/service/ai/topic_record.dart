import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:path/path.dart' as p;

/// Use the actual indexed file even if the library has stale metadata.
Future<String> topicFingerprint(Book book) async =>
    (await BookIndex.instance.ensure(book)).split(':').last;

Future<Book?> resolveTopicBook(CitationBook source) async {
  final books = await bookDao.selectNotDeleteBooks();
  for (final book in books.where(BookIndex.supports)) {
    final digest = book.md5?.trim().toLowerCase();
    if (digest != source.fingerprint && book.title != source.title) {
      continue;
    }
    try {
      if (await topicFingerprint(book) == source.fingerprint) return book;
    } catch (_) {
      // Another local copy may still be available.
    }
  }
  return null;
}

typedef TopicAnchor = ({String locator, String digest});

/// The input to a round is independent of the quotes the model chose to cite.
/// Retain only locators and hashes, including for rounds with no AI answer.
class TopicSelection {
  const TopicSelection(this.book, this.term, this.anchors);

  final CitationBook book;
  final String term;
  final List<TopicAnchor> anchors;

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

  Future<List<BookPassage>?> restore() async {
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
    return passages;
  }
}

class TopicRecord {
  TopicRecord(
      {required this.question,
      required this.a,
      required this.b,
      this.thoughts = '',
      this.chatId,
      required this.id,
      required this.savedAt});

  final String id;
  final DateTime savedAt;
  final String question;
  final TopicSelection a;
  final TopicSelection b;
  final String thoughts;
  final String? chatId;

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

  /// Do not attach a different chat to a local note after an import.
  bool includesChat(AiChatHistoryEntry entry) {
    if (chatId != entry.id ||
        entry.messages.length < 2 ||
        entry.messages.first is! HumanChatMessage ||
        entry.messages[1] is! AIChatMessage) {
      return false;
    }
    final quotes = entry.evidence[1]?.citations;
    if (quotes == null ||
        quotes.isEmpty ||
        quotes.length.isOdd ||
        quotes.length > 6) {
      return false;
    }
    final text = chatMessageDisplayContent(entry.messages.first);
    if (text != '$question\n\nA · ${a.book.title}\nB · ${b.book.title}') {
      return false;
    }
    for (final (i, c) in quotes.indexed) {
      final side = i.isEven ? a : b;
      if (c.source != side.book ||
          c.number != i + 1 ||
          !side.anchors.contains((locator: c.locator, digest: c.digest))) {
        return false;
      }
    }
    return true;
  }
}

typedef TopicRecords = ({List<TopicRecord> items, bool unreadable});

/// Per-device, immutable snapshots. A damaged or interrupted write never
/// prevents opening another snapshot. No text is added to chat sync.
class TopicRecordStore {
  static Future<Directory> _folder() async =>
      Directory(p.join(await getAnxDataBasesPath(), 'topic_readings'));

  static Future<TopicRecord?> _read(File file) async {
    try {
      final record =
          TopicRecord.fromJson(jsonDecode(await file.readAsString()));
      if (p.basename(file.path) == '${record.id}.json') return record;
    } catch (_) {
      // Skip a broken record and continue looking for a readable one.
    }
    return null;
  }

  static Future<bool> hasRecords() async {
    final folder = await _folder();
    if (!await folder.exists()) return false;
    await for (final entry in folder.list(followLinks: false)) {
      if (entry is File &&
          entry.path.endsWith('.json') &&
          await _read(entry) != null) {
        return true;
      }
    }
    return false;
  }

  static Future<TopicRecords> load() async {
    final folder = await _folder();
    final items = <TopicRecord>[];
    var unreadable = false;
    if (await folder.exists()) {
      await for (final file in folder.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.json')) continue;
        final record = await _read(file);
        if (record == null) {
          unreadable = true;
        } else {
          items.add(record);
        }
      }
    }
    items.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return (items: items, unreadable: unreadable);
  }

  static Future<void> delete(TopicRecord record) async {
    if (!TopicRecord._validId.hasMatch(record.id)) {
      throw const FormatException();
    }
    final folder = await _folder();
    final file = File(p.join(folder.path, '${record.id}.json'));
    if (await file.exists()) await file.delete();
  }
}
