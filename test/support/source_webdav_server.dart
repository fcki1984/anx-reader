import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:path/path.dart' as p;

/// Deliberately incompatible server behaviours for conditional writes.
enum DavMode {
  normal,
  noTag,
  weakTag,
  unquotedTag,
  frozenTag,
  ignoreCreate,
  ignoreUpdate,
  rejectUpdate,
}

typedef DavRequest = ({
  String method,
  String path,
  String? match,
  String? noneMatch,
  int status,
});

/// A loopback-only DAV endpoint. Hooks run after the request body arrives but
/// before evaluating preconditions, so another real client can win a race.
class SourceWebDavServer {
  SourceWebDavServer._(this._http) {
    _http.listen(_handle);
  }

  static Future<SourceWebDavServer> start() async => SourceWebDavServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _http;
  String get url => 'http://127.0.0.1:${_http.port}/dav';
  Future<void> close() async => _http.close(force: true);

  final files = <String, List<int>>{};
  final _directories = <String>{'.'};
  final _tags = <String, String>{};
  final requests = <DavRequest>[];
  int _revision = 0;
  DavMode mode = DavMode.normal;
  Future<void> Function()? beforeSourcePut;
  Future<void> Function()? beforeSourceProps;

  Map<String, dynamic> document(String path) =>
      jsonDecode(utf8.decode(files[path]!)) as Map<String, dynamic>;

  String? _tag(String path) {
    final tag = _tags[path];
    if (tag == null || mode == DavMode.noTag) return null;
    return switch (mode) {
      DavMode.weakTag => 'W/$tag',
      DavMode.unquotedTag => tag.replaceAll('"', ''),
      DavMode.frozenTag => '"fixed"',
      _ => tag,
    };
  }

  String _relative(Uri uri) {
    final path = uri.path.replaceFirst(RegExp(r'^/dav/?'), '');
    return p.posix.normalize(path);
  }

  Future<void> _handle(HttpRequest request) async {
    final path = _relative(request.uri);
    final headers = request.headers;
    final match = headers.value(HttpHeaders.ifMatchHeader);
    final noneMatch = headers.value(HttpHeaders.ifNoneMatchHeader);
    final body = await request.fold<List<int>>([], (a, b) => a..addAll(b));
    final response = request.response;
    if (path == SettingsSource.path) {
      if (request.method == 'PUT') {
        final hook = beforeSourcePut;
        beforeSourcePut = null;
        await hook?.call();
      } else if (request.method == 'PROPFIND') {
        final hook = beforeSourceProps;
        beforeSourceProps = null;
        await hook?.call();
      }
    }
    final exists = files.containsKey(path);
    switch (request.method) {
      case 'OPTIONS':
        response.headers.set('DAV', '1, 2');
      case 'MKCOL':
        response.statusCode = !_directories.contains(p.posix.dirname(path))
            ? 409
            : _directories.add(path)
                ? 201
                : 405;
      case 'GET':
        if (!exists) {
          response.statusCode = 404;
          break;
        }
        if (_tag(path) case final tag?) response.headers.set('ETag', tag);
        response.headers.contentType = ContentType.binary;
        response.add(files[path]!);
      case 'PROPFIND':
        if (!exists && !_directories.contains(path)) {
          response.statusCode = 404;
          break;
        }
        final children = headers.value('Depth') == '1'
            ? [..._directories, ...files.keys]
                .where((e) => e != path && p.posix.dirname(e) == path)
            : const <String>[];
        response.statusCode = 207;
        response.headers.contentType =
            ContentType('application', 'xml', charset: 'utf-8');
        response.write('<d:multistatus xmlns:d="DAV:">');
        for (final item in [path, ...children]) {
          final directory = _directories.contains(item);
          final tag = _tag(item);
          response.write(
              '<d:response><d:href>/dav/$item${directory ? '/' : ''}</d:href>'
              '<d:propstat><d:prop>'
              '<d:resourcetype>${directory ? "<d:collection/>" : ""}</d:resourcetype>'
              '<d:getcontentlength>${files[item]?.length ?? 0}</d:getcontentlength>'
              '${tag == null ? "" : "<d:getetag>$tag</d:getetag>"}'
              '<d:getlastmodified>Wed, 01 Jan 2025 12:00:00 GMT</d:getlastmodified>'
              '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>');
        }
        response.write('</d:multistatus>');
      case 'PUT':
        if (!_directories.contains(p.posix.dirname(path))) {
          response.statusCode = 409;
        } else if (noneMatch == '*' && exists && mode != DavMode.ignoreCreate ||
            match != null &&
                mode != DavMode.ignoreUpdate &&
                (match != _tag(path) || mode == DavMode.rejectUpdate)) {
          response.statusCode = 412;
        } else {
          files[path] = body;
          _tags[path] = '"revision-${++_revision}"';
          response.statusCode = exists ? 204 : 201;
          if (_tag(path) case final tag?) response.headers.set('ETag', tag);
        }
      case 'MOVE':
        final to = _relative(Uri.parse(headers.value('Destination')!));
        if (!exists) {
          response.statusCode = 404;
        } else {
          files[to] = files.remove(path)!;
          _tags[to] = _tags.remove(path)!;
          response.statusCode = 201;
        }
      case 'DELETE':
        files.remove(path);
        _tags.remove(path);
        response.statusCode = exists ? 204 : 404;
      default:
        response.statusCode = 405;
    }
    requests.add((
      method: request.method,
      path: path,
      match: match,
      noneMatch: noneMatch,
      status: response.statusCode,
    ));
    await response.close();
  }
}
