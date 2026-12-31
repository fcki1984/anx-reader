/// A Tavily host denotes its standard POST endpoint. An explicit path is
/// already the complete endpoint, including any reverse-proxy prefix.
Uri? searchEndpoint(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535 ||
      RegExp(r'[\s\\]').hasMatch(url)) return null;
  return uri.path.isEmpty || uri.path == '/' ? uri.replace(path: '/search') : uri;
}

/// Keep the credential and conversation grant bound to the exact destination.
/// Only the three spellings of the standard endpoint are interchangeable.
bool sameSearchTarget(String saved, String draft) {
  if (saved == draft) return true;
  final root = RegExp(r'^(https?://[^/?#\\\s@]+)(?:/|/search)?$', caseSensitive: true);
  final origin = root.firstMatch(saved)?[1];
  return origin != null && origin == root.firstMatch(draft)?[1];
}
