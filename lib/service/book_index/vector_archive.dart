part of 'passage_store.dart';

/// The format is little-endian Float32, in extraction order. The first hash
/// binds the revision, encoder and edition. Each row has a positional text
/// digest. The final hash covers the entire preceding payload. No local IDs,
/// titles, text, file paths or credentials are serialized.
class VectorArchive {
  static const maxBytes = 64 * 1024 * 1024;
  static const version = 1;

  static int size(int count, int dimensions) =>
      64 + count * (32 + 4 * dimensions);
  static List<int> _header(String key, String model, int width) => sha256
      .convert(utf8.encode(jsonEncode(
          ['anx-vectors', version, key.split(':').last, model, width])))
      .bytes;
  static List<int> _anchor(Row row) => sha256
      .convert(utf8.encode(jsonEncode([row['locator'], row['body']])))
      .bytes;

  static void _check(bool ok) {
    if (!ok) throw const FormatException('Incompatible vector index');
  }

  static void _match(Uint8List bytes, int start, List<int> expected) {
    for (var i = 0; i < expected.length; i++) {
      _check(bytes[start + i] == expected[i]);
    }
  }

  static void _validateVector(Uint8List bytes, int width) {
    _check(bytes.length == width * 4 && Endian.host == Endian.little);
    var norm = 0.0;
    for (final v in Float32List.sublistView(bytes)) {
      norm += v * v;
    }
    _check((norm - 1).abs() < .001);
  }
}

extension VectorTransfer on PassageStore {
  Uint8List packVectors(String key, String model, int width) {
    final count = _db.select(
        'SELECT count(*) AS n FROM passages WHERE book_key=?',
        [key]).single['n'] as int;
    final size = VectorArchive.size(count, width);
    VectorArchive._check(
        count > 0 && width > 0 && size <= VectorArchive.maxBytes);
    final data = Uint8List(size);
    data.setAll(0, VectorArchive._header(key, model, width));
    var offset = 32;
    final q = _db.prepare('''
      SELECT locator,body,embedding FROM passages JOIN vectors
      ON passage_id=passages.id AND model=? WHERE book_key=? ORDER BY passages.id
    ''');
    try {
      final rows = q.selectCursor([model, key]);
      while (rows.moveNext()) {
        final row = rows.current;
        final vector = row['embedding'] as Uint8List;
        VectorArchive._validateVector(vector, width);
        data.setAll(offset, VectorArchive._anchor(row));
        data.setAll(offset + 32, vector);
        offset += 32 + vector.length;
      }
    } finally {
      q.dispose();
    }
    VectorArchive._check(offset == size - 32);
    data.setAll(
        offset, sha256.convert(Uint8List.sublistView(data, 0, offset)).bytes);
    return data;
  }

  /// A mismatched final anchor must roll back even the first insertion.
  /// Already cached vectors belong to the same model and are left intact.
  int unpackVectors(String key, String model, int width, Uint8List data) {
    VectorArchive._check(
        width > 0 && data.length > 64 && data.length <= VectorArchive.maxBytes);
    final end = data.length - 32;
    VectorArchive._match(data, 0, VectorArchive._header(key, model, width));
    VectorArchive._match(
        data, end, sha256.convert(Uint8List.sublistView(data, 0, end)).bytes);
    var added = 0;
    _write(() {
      final q = _db.prepare(
          'SELECT id,locator,body FROM passages WHERE book_key=? ORDER BY id');
      final insert = _db.prepare(
          'INSERT OR IGNORE INTO vectors(passage_id,model,embedding) VALUES(?,?,?)');
      try {
        final rows = q.selectCursor([key]);
        var offset = 32;
        while (rows.moveNext()) {
          final row = rows.current;
          final next = offset + 32 + width * 4;
          VectorArchive._check(next <= end);
          VectorArchive._match(data, offset, VectorArchive._anchor(row));
          final vector = Uint8List.sublistView(data, offset + 32, next);
          VectorArchive._validateVector(vector, width);
          insert.execute([row['id'], model, vector]);
          added += _db.updatedRows;
          offset = next;
        }
        VectorArchive._check(offset == end);
      } finally {
        insert.dispose();
        q.dispose();
      }
    });
    return added;
  }
}
