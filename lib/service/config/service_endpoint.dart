import 'dart:io';

/// Service addresses must not contain embedded account details. Version
/// parameters are used by some compatible gateways.
Uri? serviceEndpoint(String raw, {bool allowQuery = false}) {
  final text = raw.trim();
  if (text.length > 2048 || RegExp(r'[\s\\\x00-\x1f\x7f]').hasMatch(text)) {
    return null;
  }
  final uri = Uri.tryParse(text);
  if (uri == null ||
      !{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.host.contains('%') ||
      uri.userInfo.isNotEmpty ||
      uri.port < 1 ||
      uri.port > 65535 ||
      uri.hasFragment ||
      (!allowQuery && uri.hasQuery)) {
    return null;
  }
  return uri;
}

bool validAzureRegion(String region) =>
    RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9-]{0,62}$').hasMatch(region);

bool validAliyunEndpoint(String url) => const {
      'https://nls-gateway.aliyuncs.com/stream/v1/tts',
      'https://nls-gateway-cn-shanghai.aliyuncs.com/stream/v1/tts',
      'https://nls-gateway-cn-beijing.aliyuncs.com/stream/v1/tts',
      'https://nls-gateway-cn-shenzhen.aliyuncs.com/stream/v1/tts',
    }.contains(url);

/// Only non-credential parameters known to be used by compatible gateways
/// are safe to store with an address or include in a settings export.
bool validServiceAddress(String raw) {
  final uri = serviceEndpoint(raw, allowQuery: true);
  if (uri == null) return false;
  return !uri.hasQuery ||
      RegExp(r'^(?:(?:api-version|v|tenant)=[a-zA-Z0-9._-]+)(?:&(?:api-version|v|tenant)=[a-zA-Z0-9._-]+)*$')
          .hasMatch(uri.query);
}

Uri? tavilyEndpoint(String raw) {
  final uri = serviceEndpoint(raw);
  if (uri == null ||
      (uri.scheme != 'https' &&
          uri.host != 'localhost' &&
          InternetAddress.tryParse(uri.host)?.isLoopback != true)) {
    return null;
  }
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return uri.replace(path: path.endsWith('/search') ? path : '$path/search');
}
