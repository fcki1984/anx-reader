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

/// The database already deleted this bookmark. Foliate's synchronous
/// removeAnnotation can otherwise request deletion of a different bookmark
/// on the same page. Refresh only the visible bookmark, without moving.
String removeBookmarkAnnotationCommand({
  required Object? id,
  required String cfi,
}) =>
    '''
(() => {
  'use strict';
  const bridge = window.flutter_inappwebview;
  const call = bridge.callHandler;
  let changed = false;
  bridge.callHandler = function(name, ...args) {
    if (name === 'handleBookmark' && args[0]?.remove) {
      changed = true;
      return;
    }
    if (name === 'onRelocated') {
      return call.call(this, 'onBookmarkRendered', args[0].bookmark);
    }
    return call.call(this, name, ...args);
  };
  try {
    removeAnnotation(${encodeEpubJsValue(cfi)}, ${encodeEpubJsValue(id)}, 'bookmark');
    if (changed) window.reader.reportLocation();
  } finally {
    bridge.callHandler = call;
  }
})()
''';
