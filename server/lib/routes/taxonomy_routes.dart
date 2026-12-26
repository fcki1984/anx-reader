import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

class TaxonomyRoutes {
  TaxonomyRoutes({required this.db, required this.eventBus});

  final CloudDatabase db;
  final CloudEventBus eventBus;

  Router get router {
    final r = Router();
    r.get('/api/groups', _listGroups);
    r.post('/api/groups', _createGroup);
    r.patch('/api/groups/<groupKey>', _patchGroup);
    r.delete('/api/groups/<groupKey>', _deleteGroup);

    r.get('/api/tags', _listTags);
    r.post('/api/tags', _createTag);
    r.delete('/api/tags/<tagKey>', _deleteTag);
    r.put('/api/books/<bookKey>/tags', _setBookTags);

    r.get('/api/themes', _listThemes);
    r.post('/api/themes', _createTheme);
    r.delete('/api/themes/<themeKey>', _deleteTheme);

    r.get('/api/preferences', _getPreferences);
    r.patch('/api/preferences/<prefGroup>', _patchPreferences);

    r.get('/api/statistics', _getStatistics);
    r.patch('/api/reading-time', _patchReadingTime);
    r.delete('/api/reading-time', _deleteReadingTime);
    return r;
  }

  Response _listGroups(Request req) => jsonOk({
        'groups': db
            .listGroups(includeDeleted: req.url.queryParameters['deleted'] == '1')
            .map((g) => g.toJson())
            .toList(),
      });

  Future<Response> _createGroup(Request req) async {
    final principal = requirePrincipal(req);
    final body = await readJsonBody(req);
    final name = body['name']?.toString().trim() ?? '';
    if (name.isEmpty) {
      return jsonError(400, 'invalid_name', 'Group name is required.');
    }
    final parentKey = body['parentKey']?.toString() ?? 'group:root';
    final groupKey = SyncKeyBuilder.groupKey(
      id: DateTime.now().millisecondsSinceEpoch,
      name: name,
      parentKey: parentKey,
    );
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final (rec, seq) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      final incoming = SyncGroupRecord(
        groupKey: groupKey,
        name: name,
        parentKey: parentKey,
        manualOrder: body['manualOrder']?.toString(),
        isDeleted: false,
        createTimeIso: nowIso,
        updateTimeIso: nowIso,
        hlc: hlc,
      );
      final (merged, _, newSeq) =
          db.upsertMergedGroupInTxn(incoming, sourceDevice: principal.deviceId);
      return (merged, newSeq);
    });
    _emit(principal, seq, 'group.updated', groupKey);
    return jsonOk(rec.toJson(), status: 201);
  }

  Future<Response> _patchGroup(Request req, String rawGroupKey) async {
    final principal = requirePrincipal(req);
    final groupKey = decodePathParam(rawGroupKey);
    final existing =
        db.listGroups(includeDeleted: true).where((g) => g.groupKey == groupKey).firstOrNull;
    if (existing == null) {
      return jsonError(404, 'group_not_found', 'Group not found.');
    }
    final body = await readJsonBody(req);
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final (rec, seq) = await db.writeTxn(() {
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: existing.hlc);
      final next = existing.copyWith(
        name: body['name']?.toString().trim(),
        parentKey: body.containsKey('parentKey')
            ? body['parentKey']?.toString()
            : existing.parentKey,
        manualOrder: body.containsKey('manualOrder')
            ? body['manualOrder']?.toString()
            : existing.manualOrder,
        updateTimeIso: nowIso,
        hlc: hlc,
      );
      final (merged, _, newSeq) =
          db.upsertMergedGroupInTxn(next, sourceDevice: principal.deviceId);
      return (merged, newSeq);
    });
    _emit(principal, seq, 'group.updated', groupKey);
    return jsonOk(rec.toJson());
  }

  Future<Response> _deleteGroup(Request req, String rawGroupKey) async {
    final principal = requirePrincipal(req);
    final groupKey = decodePathParam(rawGroupKey);
    if (groupKey == 'group:root') {
      return jsonError(400, 'cannot_delete_root', 'Cannot delete root group.');
    }
    final existing =
        db.listGroups(includeDeleted: true).where((g) => g.groupKey == groupKey).firstOrNull;
    if (existing == null) {
      return jsonError(404, 'group_not_found', 'Group not found.');
    }
    final (_, seq) = await db.writeTxn(() {
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: existing.hlc);
      // Move books inside this group back to root
      for (final b in db.listBooks(groupKey: groupKey)) {
        final bookHlc = db.nextServerHlc(
          nodeId: principal.deviceId,
          observe: b.record.metaHlc,
        );
        db.upsertMergedBookInTxn(
          b.record.copyWith(groupKey: 'group:root', metaHlc: bookHlc),
          sourceDevice: principal.deviceId,
        );
      }
      final next = existing.copyWith(
        isDeleted: true,
        updateTimeIso: DateTime.now().toUtc().toIso8601String(),
        hlc: hlc,
      );
      final (merged, _, newSeq) =
          db.upsertMergedGroupInTxn(next, sourceDevice: principal.deviceId);
      return (merged, newSeq);
    });
    _emit(principal, seq, 'group.deleted', groupKey);
    return jsonOk({'ok': true, 'groupKey': groupKey});
  }

  Response _listTags(Request req) => jsonOk({
        'tags': db
            .listTags(includeDeleted: req.url.queryParameters['deleted'] == '1')
            .map((t) => t.toJson())
            .toList(),
      });

  Future<Response> _createTag(Request req) async {
    final principal = requirePrincipal(req);
    final body = await readJsonBody(req);
    final name = body['name']?.toString().trim() ?? '';
    if (name.isEmpty) {
      return jsonError(400, 'invalid_name', 'Tag name is required.');
    }
    final tagKey = SyncKeyBuilder.tagKey(name);
    final (rec, seq) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      final incoming = SyncTagRecord(
        tagKey: tagKey,
        name: name,
        colorValue: (body['colorValue'] as num?)?.toInt(),
        isDeleted: false,
        hlc: hlc,
      );
      final (merged, _, newSeq) =
          db.upsertMergedTagInTxn(incoming, sourceDevice: principal.deviceId);
      return (merged, newSeq);
    });
    _emit(principal, seq, 'tag.updated', tagKey);
    return jsonOk(rec.toJson(), status: 201);
  }

  Future<Response> _deleteTag(Request req, String rawTagKey) async {
    final principal = requirePrincipal(req);
    final tagKey = decodePathParam(rawTagKey);
    final existing =
        db.listTags(includeDeleted: true).where((t) => t.tagKey == tagKey).firstOrNull;
    if (existing == null) {
      return jsonError(404, 'tag_not_found', 'Tag not found.');
    }
    final seq = await db.writeTxn(() {
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: existing.hlc);
      final (_, _, newSeq) = db.upsertMergedTagInTxn(
        SyncTagRecord(
          tagKey: existing.tagKey,
          name: existing.name,
          colorValue: existing.colorValue,
          isDeleted: true,
          hlc: hlc,
        ),
        sourceDevice: principal.deviceId,
      );
      return newSeq;
    });
    _emit(principal, seq, 'tag.deleted', tagKey);
    return jsonOk({'ok': true});
  }

  Future<Response> _setBookTags(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final body = await readJsonBody(req);
    final desired = (body['tagKeys'] as List? ?? const [])
        .map((e) => e.toString())
        .where((s) => s.isNotEmpty)
        .toSet();
    final current = book.tagKeys.toSet();
    final seq = await db.writeTxn(() {
      var lastSeq = db.latestSeq;
      for (final tagKey in desired.difference(current)) {
        final hlc = db.nextServerHlc(nodeId: principal.deviceId);
        final (_, _, s) = db.upsertMergedBookTagInTxn(
          SyncBookTagRecord(
            key: SyncKeyBuilder.bookTagKey(bookKey, tagKey),
            bookKey: bookKey,
            tagKey: tagKey,
            isDeleted: false,
            hlc: hlc,
          ),
          sourceDevice: principal.deviceId,
        );
        lastSeq = s;
      }
      for (final tagKey in current.difference(desired)) {
        final hlc = db.nextServerHlc(nodeId: principal.deviceId);
        final (_, _, s) = db.upsertMergedBookTagInTxn(
          SyncBookTagRecord(
            key: SyncKeyBuilder.bookTagKey(bookKey, tagKey),
            bookKey: bookKey,
            tagKey: tagKey,
            isDeleted: true,
            hlc: hlc,
          ),
          sourceDevice: principal.deviceId,
        );
        lastSeq = s;
      }
      return lastSeq;
    });
    _emit(principal, seq, 'book.tags_updated', bookKey);
    return jsonOk({'ok': true, 'bookKey': bookKey, 'tagKeys': desired.toList()});
  }

  Response _listThemes(Request req) => jsonOk({
        'themes': db.listThemes().map((t) => t.toJson()).toList(),
      });

  Future<Response> _createTheme(Request req) async {
    final principal = requirePrincipal(req);
    final body = await readJsonBody(req);
    final bg = body['backgroundColor']?.toString() ?? '';
    final fg = body['textColor']?.toString() ?? '';
    final img = body['backgroundImagePath']?.toString() ?? '';
    if (bg.isEmpty || fg.isEmpty) {
      return jsonError(400, 'invalid_theme', 'backgroundColor and textColor required.');
    }
    final key = SyncKeyBuilder.themeKey(
      backgroundColor: bg,
      textColor: fg,
      backgroundImagePath: img,
    );
    final (rec, seq) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      final (merged, _, s) = db.upsertMergedThemeInTxn(
        SyncThemeRecord(
          themeKey: key,
          backgroundColor: bg,
          textColor: fg,
          backgroundImagePath: img,
          isDeleted: false,
          hlc: hlc,
        ),
        sourceDevice: principal.deviceId,
      );
      return (merged, s);
    });
    _emit(principal, seq, 'theme.updated', key);
    return jsonOk(rec.toJson(), status: 201);
  }

  Future<Response> _deleteTheme(Request req, String rawThemeKey) async {
    final principal = requirePrincipal(req);
    final key = decodePathParam(rawThemeKey);
    final existing =
        db.listThemes(includeDeleted: true).where((t) => t.themeKey == key).firstOrNull;
    if (existing == null) {
      return jsonError(404, 'theme_not_found', 'Theme not found.');
    }
    final seq = await db.writeTxn(() {
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: existing.hlc);
      final (_, _, s) = db.upsertMergedThemeInTxn(
        SyncThemeRecord(
          themeKey: existing.themeKey,
          backgroundColor: existing.backgroundColor,
          textColor: existing.textColor,
          backgroundImagePath: existing.backgroundImagePath,
          isDeleted: true,
          hlc: hlc,
        ),
        sourceDevice: principal.deviceId,
      );
      return s;
    });
    _emit(principal, seq, 'theme.deleted', key);
    return jsonOk({'ok': true});
  }

  Response _getPreferences(Request req) {
    final all = db.getAllPreferences();
    final safe = <String, dynamic>{
      for (final e in all.entries)
        if (!e.key.startsWith('_')) e.key: e.value,
    };
    return jsonOk({'preferences': safe});
  }

  Future<Response> _patchPreferences(Request req, String rawGroup) async {
    final principal = requirePrincipal(req);
    final group = decodePathParam(rawGroup);
    if (group.startsWith('_') ||
        !RegExp(r'^[a-zA-Z0-9_.-]{1,64}$').hasMatch(group)) {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final body = await readJsonBody(req);
    final seq = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      return db.upsertPreferenceInTxn(
        prefGroup: group,
        payload: body,
        hlc: hlc,
        sourceDevice: principal.deviceId,
      );
    });
    _emit(principal, seq, 'preference.updated', group);
    return jsonOk({'ok': true, 'prefGroup': group, 'seq': seq});
  }

  Response _getStatistics(Request req) {
    final today = req.url.queryParameters['today']?.trim();
    final validToday =
        (today != null && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(today))
            ? today
            : null;
    return jsonOk(db.getReadingStatistics(todayIso: validToday));
  }

  Future<Response> _patchReadingTime(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final bookKey = body['bookKey']?.toString().trim() ?? '';
    final date = body['date']?.toString().trim() ?? '';
    final seconds = (body['seconds'] as num?)?.toInt();
    if (bookKey.isEmpty ||
        !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date) ||
        seconds == null ||
        seconds < 0 ||
        seconds > 86400) {
      return jsonError(
        400,
        'invalid_reading_time',
        'bookKey, YYYY-MM-DD date, and seconds in 0..86400 are required.',
      );
    }
    if (db.getBook(bookKey) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final (seq, changed, finalSeconds) = await db.writeTxn(() {
      return db.setReadingSecondsInTxn(
        bookKey: bookKey,
        date: date,
        targetSeconds: seconds,
        sourceDevice: principal.deviceId,
      );
    });
    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'reading_time.updated',
              'bookKey': bookKey,
              'date': date,
              'seconds': finalSeconds,
            },
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    return jsonOk({
      'ok': true,
      'seq': seq,
      'bookKey': bookKey,
      'date': date,
      'seconds': finalSeconds,
    });
  }

  Future<Response> _deleteReadingTime(Request req) async {
    final principal = requirePrincipal(req);
    var bookKey = req.url.queryParameters['bookKey']?.trim() ?? '';
    var date = req.url.queryParameters['date']?.trim() ?? '';
    if (bookKey.isEmpty || date.isEmpty) {
      try {
        final body = await readJsonBody(req);
        bookKey = bookKey.isEmpty ? (body['bookKey']?.toString().trim() ?? '') : bookKey;
        date = date.isEmpty ? (body['date']?.toString().trim() ?? '') : date;
      } catch (_) {}
    }
    if (bookKey.isEmpty || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) {
      return jsonError(
        400,
        'invalid_reading_time',
        'bookKey and YYYY-MM-DD date are required.',
      );
    }
    if (db.getBook(bookKey) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final (seq, changed, _) = await db.writeTxn(() {
      return db.setReadingSecondsInTxn(
        bookKey: bookKey,
        date: date,
        targetSeconds: 0,
        sourceDevice: principal.deviceId,
      );
    });
    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'reading_time.updated',
              'bookKey': bookKey,
              'date': date,
              'seconds': 0,
            },
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    return jsonOk({
      'ok': true,
      'seq': seq,
      'bookKey': bookKey,
      'date': date,
      'seconds': 0,
    });
  }

  void _emit(dynamic principal, int seq, String type, String key) {
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId as String,
        sourceName: principal.deviceName as String,
        changes: [
          {'type': type, 'key': key},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }
}
