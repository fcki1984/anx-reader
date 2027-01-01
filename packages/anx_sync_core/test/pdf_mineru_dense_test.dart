import 'dart:convert';

import 'package:anx_sync_core/src/pdf_mineru_result.dart';
import 'package:test/test.dart';

void main() {
  test('a valid dense page includes every line in its bounded JSON result', () {
    final bytes = utf8.encode(jsonEncode([
      for (var i = 1; i <= 10001; i++) {'text': 'row $i'}
    ]));
    final lines = decodeMineruResult(bytes);
    expect(lines, hasLength(10001));
    expect(lines.last.text, 'row 10001');
  });
}
