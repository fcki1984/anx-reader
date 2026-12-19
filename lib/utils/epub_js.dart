import 'dart:convert';

/// Encodes a value for insertion into an EPUB reader JavaScript expression.
String encodeEpubJsValue(Object? value) => jsonEncode(value);

/// Both the visible reader and the background search use Foliate's book defaults.
String epubSearchCommand(String keyword) =>
    'search(${encodeEpubJsValue(keyword.trim())})';

String addBookmarkAnnotationCommand({
  required int? id,
  required String cfi,
}) {
  return 'addAnnotation(${encodeEpubJsValue({
        'id': id,
        'type': 'bookmark',
        'value': cfi,
        'color': '#000000',
        'note': 'None',
      })})';
}
