import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../search/fts_service.dart';
import 'api_helpers.dart';

class SearchRoutes {
  SearchRoutes({required this.fts});

  final FtsSearchService fts;

  Router get router {
    final r = Router();
    r.get('/api/search', _search);
    r.get('/api/search/status', _status);
    r.post('/api/search/reindex', _reindex);
    return r;
  }

  Future<Response> _search(Request req) async {
    final q = (req.url.queryParameters['q'] ?? '').trim();
    final scope = (req.url.queryParameters['scope'] ?? 'all').trim();
    final bookKey = req.url.queryParameters['bookKey']?.trim();
    final limit =
        int.tryParse(req.url.queryParameters['limit'] ?? '40') ?? 40;

    if (q.isEmpty) {
      return jsonOk({
        'query': '',
        'scope': scope,
        'hits': const <dynamic>[],
        'status': fts.getStatus(),
      });
    }

    // Lazily ensure unindexed books & fresh metadata are ready before searching.
    await fts.reindexLibrary(force: false);

    final hits = fts.search(
      query: q,
      scope: scope,
      bookKey: bookKey,
      limit: limit,
    );
    return jsonOk({
      'query': q,
      'scope': scope,
      'count': hits.length,
      'hits': hits.map((h) => h.toJson()).toList(),
      'status': fts.getStatus(),
    });
  }

  Response _status(Request req) => jsonOk(fts.getStatus());

  Future<Response> _reindex(Request req) async {
    var force = false;
    try {
      final body = await readJsonBody(req);
      force = body['force'] == true;
    } catch (_) {}
    final report = await fts.reindexLibrary(force: force);
    return jsonOk({'ok': true, ...report});
  }
}
