typedef _Data = Map<String, dynamic>;

/// A durable question remembers where it was asked. The chapter text and
/// one-turn PDF image stay out of this record, as do all tool permissions.
abstract final class ReadingOrigin {
  static String? _text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  static _Data? read(Object? value, Object? bookKey) {
    if (value is! Map ||
        _text(bookKey) == null ||
        bookKey != value['bookKey'] ||
        _text(value['fileSha256']) == null) return null;
    final cfi = _text(value['currentCfi']);
    final page = value['pdfImagePage'];
    final hasPage = page is int && page > 0;
    final fromSearch = value['fromSearch'] == true;
    if (cfi == null && !hasPage && !fromSearch) return null;
    return {
      'bookKey': bookKey,
      'fileSha256': value['fileSha256'],
      if (_text(value['outlineDigest']) case final digest?)
        'outlineDigest': digest,
      'scope': _text(value['scope'])?.toLowerCase() ?? 'general',
      if (cfi != null) 'currentCfi': cfi,
      for (final key in ['chapterTitle', 'chapterHref'])
        if (_text(value[key]) case final text?) key: text,
      if (hasPage) 'pdfImagePage': page,
      if (fromSearch) 'fromSearch': true,
    };
  }

  /// A later tab can be on another page or even another edition. Only use
  /// freshly fetched chapter material when its coordinates match the saved
  /// question. A matching original position is still useful to granted tools
  /// when that tab cannot supply chapter text. Return the verified source for
  /// edits without ever copying its PDF image request into the new turn.
  static _Data? restore(_Data body, _Data? origin, String? liveFile) {
    final sameEdition = origin != null &&
        origin['bookKey'] == body['bookKey'] &&
        origin['fileSha256'] == liveFile &&
        body['fileSha256'] == liveFile;
    final page = origin?['pdfImagePage'];
    final sameChapter = sameEdition &&
        origin['currentCfi'] != null &&
        origin['currentCfi'] == _text(body['currentCfi']) &&
        origin['chapterHref'] == _text(body['chapterHref']) &&
        // A confirmed PDF image can be a different page from the one
        // displayed while asking. The latter is not a text replacement.
        (page == null || origin['currentCfi'] == 'epubcfi(/6/${page * 2})');
    if (!sameChapter || origin['fromSearch'] == true)
      body.remove('chapterText');
    for (final key in ['currentCfi', 'chapterHref', 'chapterTitle']) {
      if (sameEdition && origin[key] != null) {
        body[key] = origin[key];
      } else {
        body.remove(key);
      }
    }
    return sameEdition ? origin : null;
  }
}
