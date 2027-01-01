import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import 'pdf_corrections.dart';
import 'pdf_recognition.dart';

/// The draft register is per PDF edition and page. Only an explicit save
/// promotes text to a normal correction. No draft or model proposal is indexed.
class PdfReview {
  PdfReview(this.ocr);
  final PdfRecognition ocr;
  CloudDatabase get cloud => ocr.cloud;
  String get key => ocr.key;
  String get sha => ocr.sha;
  late final _id =
      PdfCorrections.bookId(cloud.getBook(key)?.record.fileMd5 ?? '');

  static int number(Object? value) {
    if (value is! int || value < 1) throw const FormatException();
    return value;
  }

  Map<String, dynamic> _read(Map row) => {
        'page': row['page'],
        'revision': row['revision'],
        'source': row['source'],
        'status': row['status'],
        'dirty': row['dirty'] == 1,
        ...jsonDecode(row['data_json'] as String) as Map<String, dynamic>,
      };

  static Set<int> confirmedPages(CloudDatabase db, String key, String sha) =>
      PdfRecognition(db, key, sha).confirmedPages();

  List<Map<String, dynamic>> pages() {
    final confirmed = ocr.confirmedPages();
    return [
      for (final row in cloud.db.select('''
      SELECT * FROM pdf_review_pages WHERE book_key=? AND file_sha256=? ORDER BY page
    ''', [key, sha]))
        if (confirmed.contains(row['page']))
          _read(row)
        else
          _read(row)..remove('confirmation'),
    ];
  }

  Map<String, dynamic>? read(int page) {
    final row = cloud.db.select('''
      SELECT * FROM pdf_review_pages WHERE book_key=? AND file_sha256=? AND page=?
    ''', [key, sha, page]).firstOrNull;
    return row == null ? null : _read(row);
  }

  ThoughtVersions? _versions(int page) {
    final item = cloud.db.select('''
      SELECT payload_json FROM reading_data_items WHERE kind='corrections' AND item_key=?
    ''', ['$_id/$page']).firstOrNull;
    return item == null
        ? null
        : ThoughtVersions.fromJson(
            jsonDecode(item['payload_json'] as String) as Map);
  }

  static String _text(Map data) =>
      (data['lines'] as List).map((v) => v['text']).join('\n');

  /// Proofreading always names its input explicitly. The reading preference
  /// controls the active layer for reading, never the identity of this draft.
  Map? _source(int page, String token) {
    if (!ocr.current) throw const OcrChanged();
    final oldKey = 'draft.${jsonEncode(['pdf-ocr', key, sha, '$_id/$page'])}';
    if (cloud.db.select(
        'SELECT 1 FROM web_state WHERE state_key=?', [oldKey]).isNotEmpty) {
      throw const OcrChanged();
    }
    final versions = _versions(page);
    if (versions != null && !versions.deleted) {
      final item = jsonDecode(versions.visible!) as Map;
      if (versions.pending ||
          item['partial'] == true ||
          token != 'edit:${PdfCorrections.version(versions)}')
        throw const OcrChanged();
      return item;
    }
    final row = cloud.db.select('''
      SELECT revision, data_json FROM pdf_ocr_pages
      WHERE book_key=? AND file_sha256=? AND page=? AND partial=0
    ''', [key, sha, page]).firstOrNull;
    if (row != null) {
      final data = jsonDecode(row['data_json'] as String) as Map;
      if (_text(data).trim().isNotEmpty) {
        if (token != 'ocr:${row['revision']}') throw const OcrChanged();
        return data;
      }
    }
    if (token != 'native') throw const OcrChanged();
    // PDF.js extracts native lines on the client. The edition hash protects
    // them as long as no whole-page layer has appeared over the PDF.
    return null;
  }

  Map<String, dynamic>? _check(int page, Object? revision) {
    if (!ocr.current) throw const OcrChanged();
    final row = read(page);
    if ((row?['revision'] ?? '') != revision) throw const OcrChanged();
    return row;
  }

  Map<String, dynamic> _put(
      int page, String source, String status, Map<String, dynamic> data) {
    final rev = const Uuid().v4();
    final dirty = data['text'] != null && data['text'] != data['base'];
    cloud.db.execute('''
      INSERT OR REPLACE INTO pdf_review_pages
        (book_key,file_sha256,page,revision,source,data_json,dirty,status)
      VALUES(?,?,?,?,?,?,?,?)
    ''',
        [key, sha, page, rev, source, jsonEncode(data), dirty ? 1 : 0, status]);
    return {
      'page': page,
      'revision': rev,
      'source': source,
      'status': status,
      'dirty': dirty,
      ...data
    };
  }

  void discard(int page, Object? revision) {
    final old = _check(page, revision);
    if (old == null || old['confirmation'] != null) throw const OcrChanged();
    _remove(page);
  }

  void _remove(int page) {
    cloud.db.execute('''
      DELETE FROM pdf_review_pages WHERE book_key=? AND file_sha256=? AND page=?
    ''', [key, sha, page]);
  }

  static String _string(Object? value) {
    if (value is! String || value.contains('\r')) {
      throw const FormatException();
    }
    return value;
  }

  Map<String, dynamic> _input(int page, Map body) {
    final source = _string(body['source']);
    final origin = _source(page, source);
    // The verified revision already identifies the exact base for OCR and
    // saved corrections. A draft need only transmit its edited text.
    final stored = origin == null ? null : _text(origin);
    final base = _string(body.containsKey('base') ? body['base'] : stored);
    if (stored != null && stored != base) throw const OcrChanged();
    final boxes = body['boxes'];
    if (boxes != null &&
        (origin != null ||
            boxes is! List ||
            boxes.length != base.split('\n').length ||
            boxes.any((b) =>
                b is! List ||
                b.length != 4 ||
                b.any((n) => n is! num || !n.isFinite || n < 0 || n > 1) ||
                b[0] > b[2] ||
                b[1] > b[3]))) throw const FormatException();
    return {'base': base, if (boxes != null) 'boxes': boxes};
  }

  Map<String, dynamic> begin(int page, Map body) {
    final input = _input(page, body);
    final source = body['source'] as String;
    final old = _check(page, body['revision']);
    final single = body['single'] == true;
    if (old?['dirty'] == true ||
        old?['status'] == 'pending' ||
        (old?['source'] == source && old?['confirmation'] != null) ||
        (!single &&
            (source.startsWith('edit:') ||
                (old?['source'] == source && old?['status'] != 'draft'))))
      throw const OcrChanged();
    if ((input['base'] as String).trim().isEmpty) throw const FormatException();
    // A crash between dispatch and the response leaves a paid attempt visible.
    // Only a new, explicit single-page confirmation can repeat that attempt.
    // Retrying a reviewed page must not erase a human's earlier decisions
    // when the provider fails, the connection is lost or the server restarts.
    if (old != null &&
        old['source'] == source &&
        old['base'] == input['base'] &&
        old['changes'] != null) {
      input['changes'] = old['changes'];
      if (old['text'] != null) input['text'] = old['text'];
    }
    return _put(page, source, 'checking', input);
  }

  void confirm(int page, Map claim) {
    final row = _check(page, claim['revision']);
    if (row?['status'] != 'checking') throw const OcrChanged();
    _source(page, claim['source'] as String);
  }

  Map<String, dynamic> complete(
      int page, Map claim, List<Map<String, dynamic>>? changes) {
    if (changes == null) {
      _check(page, claim['revision']);
      return _put(page, claim['source'] as String, 'failed', {
        if (claim['changes'] != null) ...{
          'base': claim['base'],
          'changes': claim['changes'],
          if (claim['boxes'] != null) 'boxes': claim['boxes'],
          if (claim['text'] != null) 'text': claim['text'],
        },
      });
    }
    confirm(page, claim);
    if (changes.isEmpty)
      return _put(page, claim['source'] as String, 'checked', {});
    return _put(page, claim['source'] as String, 'pending', {
      'base': claim['base'],
      if (claim['boxes'] != null) 'boxes': claim['boxes'],
      'changes': changes,
    });
  }

  Map<String, dynamic> draft(int page, Map body) {
    final old = _check(page, body['revision']);
    final input = _input(page, body);
    final source = body['source'] as String;
    if (old != null &&
        (old['status'] == 'checking' ||
            (old['source'] == source && old['confirmation'] != null) ||
            (old['source'] != source &&
                (old['dirty'] == true || old['status'] == 'pending')) ||
            (old['source'] == source &&
                old['base'] != null &&
                old['base'] != input['base']))) {
      throw const OcrChanged();
    }
    final text = _string(body['text']);
    final lines = text.split('\n');
    final changes =
        old?['source'] == source ? (old?['changes'] as List?) : null;
    final choices = body['choices'];
    final manual = body['manual'] ?? const {};
    if (manual is! Map || manual.length > (changes?.length ?? 0))
      throw const FormatException();
    if (choices is! Map || choices.length > (changes?.length ?? 0))
      throw const FormatException();
    final revised = <Map>[];
    if (changes != null &&
        lines.length != (input['base'] as String).split('\n').length) {
      throw const FormatException();
    }
    for (final change in changes ?? const []) {
      final i = change['line'] as int;
      final choice = choices['$i'];
      if (choice != null &&
          !const ['accept', 'reject', 'manual'].contains(choice))
        throw const FormatException();
      if (choice == 'accept' && lines[i] != change['after'] ||
          choice == null && lines[i] != change['before'])
        throw const FormatException();
      final hand = manual['$i'];
      if (hand != null && (_string(hand).contains('\n') || choice == null))
        throw const FormatException();
      revised.add({
        'line': i,
        'before': change['before'],
        'after': change['after'],
        if (choice != null) 'choice': choice,
        if (hand != null) 'manual': hand
      });
    }
    final state = revised.isEmpty
        ? (old?['source'] == source && old?['status'] == 'checked'
            ? 'checked'
            : 'draft')
        : revised.any((c) => c['choice'] == null)
            ? 'pending'
            : 'reviewed';
    return _put(page, source, state, {
      ...input,
      'text': text,
      if (revised.isNotEmpty) 'changes': revised,
    });
  }

  // Confirmation is independent of AI's verdict and of the reading layers.
  // An unmodified page needs only a source token, never a copy of its text.
  void _mark(int page, String action, Map ref, Map<String, dynamic>? row) {
    final source = _string(ref['source']);
    if (row?['dirty'] == true ||
        const ['pending', 'checking'].contains(row?['status'])) {
      throw const OcrChanged();
    }
    final original = _source(page, source);
    final prior = row?['source'] == source ? row : null;
    final undo = action == 'unconfirm';
    final checked = action == 'confirmChecked';
    if (undo != (prior?['confirmation'] != null) ||
        (checked &&
            (prior?['status'] != 'checked' ||
                source.startsWith('edit:') ||
                prior?['changes'] != null))) {
      throw const OcrChanged();
    }
    final empty = action == 'confirmEmpty';
    // PDF.js extracts native lines on the device. Their edition is bound by
    // sha. A successful AI check also establishes that input was nonempty.
    final base =
        original == null ? (prior?['base'] as String?) : _text(original);
    if (!undo &&
        ((base != null && base.trim().isEmpty != empty) ||
            (empty && prior?['status'] == 'checked'))) {
      throw const OcrChanged();
    }
    if (undo && prior?['status'] == 'draft') {
      _remove(page);
      return;
    }
    // Keep rejected suggestions available across an explicit undo. Clean
    // drafts and checks carry no line decisions, so drop any redundant text.
    _put(page, source, prior?['status'] as String? ?? 'draft', {
      if (prior?['changes'] != null) ...{
        'base': prior!['base'],
        if (prior['boxes'] != null) 'boxes': prior['boxes'],
        if (prior['text'] != null) 'text': prior['text'],
        'changes': prior['changes'],
      },
      if (!undo) 'confirmation': empty ? 'empty' : 'correct',
    });
  }

  // Batch operations act only on versions the user has seen in this book.
  // Never send the text of all pages back across the wire on confirmation.
  Map<String, dynamic> batch(String action, List refs, String device) {
    if (!ocr.current) throw const OcrChanged();
    const marks = ['confirm', 'confirmEmpty', 'confirmChecked', 'unconfirm'];
    if (!['accept', 'save', 'undo', ...marks].contains(action) ||
        refs.isEmpty ||
        refs.length > 64 ||
        (!['accept', 'save', 'confirmChecked'].contains(action) &&
            refs.length != 1)) {
      throw const FormatException();
    }
    final ok = <int>[], conflicts = <int>[];
    final published = <String, dynamic>{};
    final seen = <int>{};
    for (final ref in refs) {
      if (ref is! Map) throw const FormatException();
      final p = number(ref['page']);
      if (!seen.add(p)) throw const FormatException();
      try {
        final row = _check(p, ref['revision']);
        final itemKey = '$_id/$p';
        if (marks.contains(action)) {
          _mark(p, action, ref, row);
        } else if (action == 'undo') {
          final versions = _versions(p);
          if (versions == null ||
              versions.deleted ||
              versions.pending ||
              'edit:${PdfCorrections.version(versions)}' != ref['source'] ||
              row?['dirty'] == true ||
              ['checking', 'pending'].contains(row?['status']))
            throw const OcrChanged();
          final next =
              versions.write(cloud.nextServerHlc(nodeId: device), null);
          published[itemKey] = next.toJson();
          if (row != null) _remove(p);
        } else {
          if (row == null ||
              row['status'] == 'checking' ||
              (ref.containsKey('source') && row['source'] != ref['source']))
            throw const OcrChanged();
          final source = row['source'] as String;
          final original = _source(p, source);
          final changes = (row['changes'] as List? ?? const []).cast<Map>();
          final base = row['base'] as String?;
          if (base == null) throw const OcrChanged();
          final text = (row['text'] ?? base) as String;
          final lines = text.split('\n');
          if (action == 'accept') {
            var count = 0;
            final decisions = <Map>[];
            for (final change in changes) {
              final i = change['line'] as int;
              if (change['choice'] == null && lines[i] == change['before']) {
                lines[i] = change['after'] as String;
                decisions.add({...change, 'choice': 'accept'});
                count++;
              } else {
                decisions.add(change);
              }
            }
            if (count == 0) throw const OcrChanged();
            _put(p, source, 'reviewed', {
              'base': base,
              if (row['boxes'] != null) 'boxes': row['boxes'],
              'text': lines.join('\n'),
              'changes': decisions
            });
          } else {
            if (row['dirty'] != true || text.trim().isEmpty || text == base)
              throw const OcrChanged();
            final data = _corrected(original, lines, row['boxes'] as List?);
            final raw =
                ReadingRecord.fromWeb('corrections', itemKey, jsonEncode(data));
            final stamp = cloud.nextServerHlc(nodeId: device);
            final next = _versions(p)?.write(stamp, raw) ??
                ThoughtVersions.initial(stamp, raw);
            published[itemKey] = next.toJson();
            // Saving a manual change must not silently reject another line.
            final rest =
                changes.where((change) => change['choice'] == null).toList();
            if (rest.isEmpty) {
              _remove(p);
            } else {
              _put(p, 'edit:${PdfCorrections.version(next)}', 'pending',
                  {'base': text, 'changes': rest});
            }
          }
        }
        ok.add(p);
      } on OcrChanged {
        conflicts.add(p);
      }
    }
    final seq = published.isEmpty
        ? null
        : cloud.putReadingDataRecordsInTxn(
            kind: 'corrections',
            incomingRecords: published,
            sourceDevice: device);
    return {'pages': ok, 'conflicts': conflicts, if (seq != null) 'seq': seq};
  }

  static Map<String, dynamic> _corrected(
      Map? original, List<String> lines, List? boxes) {
    final old = original?['lines'] as List?;
    return {
      'lines': [
        for (final (i, value) in lines.indexed)
          if (old != null &&
              old.length == lines.length &&
              old[i]['text'] == value)
            old[i]
          else
            {
              'text': value,
              'box': old != null && old.length == lines.length
                  ? old[i]['box']
                  : boxes != null && boxes.length == lines.length
                      ? boxes[i]
                      : [0, 0, 0, 0],
            },
      ]
    };
  }
}
