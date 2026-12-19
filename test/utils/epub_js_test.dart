import 'dart:convert';

import 'package:anx_reader/utils/epub_js.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('book and conversation search share the same literal query', () {
    for (final query in ["O'Brien", "don't", '“这里”', 'quoted "text"', 'a\nb']) {
      expect(epubSearchCommand('  $query  '), 'search(${jsonEncode(query)})');
    }
  });

  test('custom CSS is encoded as one unchanged JavaScript string value', () {
    const css = '/* backtick: ` slash: \\ template: \${name}\n */\n'
        'p { color: rgb(1, 2, 3) !important; }';

    final encoded = encodeEpubJsValue(css);

    expect(jsonDecode(encoded), css);
    expect(encoded, isNot(contains('\n')));
  });

  test('bookmark CFI with quote and control characters stays one value', () {
    const cfi = "epubcfi(/6/4[chapter'part]!/4/2/1:0)\\tail\n\${name}";
    final command = addBookmarkAnnotationCommand(id: 7, cfi: cfi);
    const prefix = 'addAnnotation(';

    expect(command.startsWith(prefix), isTrue);
    expect(command.endsWith(')'), isTrue);
    final annotation =
        jsonDecode(command.substring(prefix.length, command.length - 1))
            as Map<String, dynamic>;
    expect(annotation['id'], 7);
    expect(annotation['type'], 'bookmark');
    expect(annotation['value'], cfi);
  });
}
