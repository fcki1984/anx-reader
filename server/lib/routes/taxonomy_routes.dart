import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../services/preference_policy.dart';
import '../services/shared_preferences.dart';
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
    r.patch('/api/tags/<tagKey>', _patchTag);
    r.put('/api/books/<bookKey>/tags', _setBookTags);

    r.get('/api/themes', _listThemes);
    r.post('/api/themes', _createTheme);
    r.delete('/api/themes/<themeKey>', _deleteTheme);

    r.get('/api/books/<bookKey>/preferences', (Request req, String key) {
      return jsonOk(SharedPreferences(db, 'books')
          .readBook(decodePathParam(key), req.url.queryParameters['sha']));
    });
    r.patch('/api/books/<bookKey>/preferences', _patchBookPreferences);
    r.get('/api/preferences', _getPreferences);
    r.get('/api/preferences/values/<group>', (Request req, String group) {
      if (!SharedPreferences.groups.contains(group)) {
        return jsonError(400, 'invalid_group', 'Invalid preference group.');
      }
      return jsonOk(SharedPreferences(db, group).read());
    });
    r.get('/api/preferences/<group>/conflicts', _preferenceConflicts);
    r.post('/api/preferences/<group>/conflicts', _preferenceConflicts);
    r.patch('/api/preferences/<prefGroup>', _patchPreferences);

    r.get('/api/statistics', _getStatistics);
    r.get('/api/statistics/highlight', _randomHighlight);
    r.post('/api/reading-time/period', _editPeriod);
    r.patch('/api/reading-time', _patchReadingTime);
    r.delete('/api/reading-time', _deleteReadingTime);
    return r;
  }

  Response _listGroups(Request req) => jsonOk({
        'groups': db
            .listGroups(
                includeDeleted: req.url.queryParameters['deleted'] == '1')
            .map((g) => g.toJson())
            .toList(),
      });

  static Response _duplicate(SyncGroupRecord group) => jsonError(
      409, 'duplicate_folder_${group.shelf ?? "unassigned"}',
      'A folder with this name already exists.');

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
    final selected = body['books'];
    if (selected != null && selected is! Map) {
      return jsonError(400, 'invalid_group', 'Invalid book selection.');
    }
    final response = await db.writeTxn(() {
      final prior = db
          .listGroups(includeDeleted: true)
          .where((g) => g.groupKey == groupKey)
          .firstOrNull;
      if (prior != null && !prior.isDeleted) {
        return _duplicate(prior);
      }
      String? owner = body['shelf']?.toString();
      if (owner != null && !FolderOrder.shelves.contains(owner)) {
        return jsonError(400, 'invalid_shelf', 'Choose book or comic.');
      }
      final members = <SyncBookRecord>[];
      if (selected is Map) {
        for (final entry in selected.entries) {
          final row = db.getBook(entry.key as String);
          final book = row?.record;
          if (book == null ||
              book.isDeleted ||
              book.metaHlc.encode() != entry.value) {
            return jsonError(409, 'book_changed', 'Book changed.');
          }
          final shelf = FolderOrder.shelfOf(row!.format);
          owner ??= shelf;
          if (owner != shelf) {
            return jsonError(409, 'wrong_shelf', 'Choose books on one shelf.');
          }
          members.add(book);
        }
      }
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: prior?.hlc);
      final incoming = SyncGroupRecord(
        groupKey: groupKey,
        name: name,
        parentKey: parentKey,
        shelf: owner,
        manualOrder: body['manualOrder']?.toString(),
        isDeleted: false,
        createTimeIso: nowIso,
        updateTimeIso: nowIso,
        hlc: hlc,
      );
      final (merged, _, _) =
          db.upsertMergedGroupInTxn(incoming, sourceDevice: principal.deviceId);
      for (final book in members) {
        db.upsertMergedBookInTxn(
            book.copyWith(
                groupKey: groupKey,
                metaHlc: db.nextServerHlc(
                    nodeId: principal.deviceId, observe: book.metaHlc)),
            sourceDevice: principal.deviceId);
      }
      return jsonOk(merged.toJson(), status: 201);
    });
    if (response.statusCode == 201) {
      _emit(principal, db.latestSeq, 'group.updated', groupKey);
    }
    return response;
  }

  Future<Response> _patchGroup(Request req, String rawGroupKey) =>
      _changeGroup(req, decodePathParam(rawGroupKey), false);

  Future<Response> _deleteGroup(Request req, String rawGroupKey) =>
      _changeGroup(req, decodePathParam(rawGroupKey), true);

  Future<Response> _changeGroup(Request req, String key, bool remove) async {
    final principal = requirePrincipal(req);
    final device = principal.deviceId;
    final body = await readJsonBody(req);
    if (key == 'group:root')
      return jsonError(400, 'root', 'Cannot change root.');
    final response = await db
        .writeTxn(() => changeGroupInTxn(db, device, key, remove, body));
    if (response.statusCode == 200)
      _emit(principal, db.latestSeq, remove ? 'group.deleted' : 'group.updated',
          key);
    return response;
  }

  static Response changeGroupInTxn(CloudDatabase db, String device, String key,
      bool remove, Map<String, dynamic> body) {
    final now = DateTime.now().toUtc().toIso8601String();
    final groups = db.listGroups(includeDeleted: true);
    final current =
        groups.where((g) => g.groupKey == key && !g.isDeleted).firstOrNull;
    if (current == null ||
        (body['hlc'] != null && body['hlc'] != current.hlc.encode())) {
      return jsonError(409, 'group_changed', 'Folder changed. Reload first.');
    }
    final claim = body['shelf']?.toString();
    if (claim == null && current.shelf == null) {
      return jsonError(409, 'wrong_shelf', 'Assign this empty folder first.');
    }
    if (claim != null &&
        (current.shelf != null || !FolderOrder.shelves.contains(claim) ||
            body['hlc'] == null || remove ||
            body.keys.any((key) => key != 'shelf' && key != 'hlc'))) {
      return jsonError(409, 'group_changed', 'Folder already assigned.');
    }
    final orderShelf = body['orderShelf']?.toString();
    var manual = current.manualOrder;
    var orders = current.shelfOrders;
    final stamp = db.nextServerHlc(nodeId: device, observe: current.hlc);
    if (body.containsKey('manualOrder') || orderShelf != null) {
      final keys = FolderOrder.parseKeys(body['manualOrder']);
      if (keys == null || body['hlc'] == null && orderShelf != null) {
        return jsonError(400, 'invalid_order', 'Invalid folder order.');
      }
      // Membership can change without advancing the folder HLC. A reset
      // clears this shelf's override. It must not pin today's default order.
      if (orderShelf != null && !FolderOrder.accepts(current.shelf, orderShelf) ||
          orderShelf == null && (current.shelf == 'mixed' || orders != null)) {
        return jsonError(409, 'wrong_shelf', 'Update this folder one shelf at a time.');
      }
      final members = <String>{
        for (final row in db.db.select(
            'SELECT book_key, format FROM books WHERE group_key=? AND is_deleted=0',
            [key]))
          if (orderShelf == null || FolderOrder.shelfOf(row['format'] as String) == orderShelf)
            row['book_key'] as String,
      };
      if (keys.isNotEmpty &&
          (keys.length != members.length || !members.containsAll(keys))) {
        return jsonError(409, 'group_changed', 'Folder contents changed.');
      }
      if (orderShelf == null) {
        manual = jsonEncode(keys);
      } else {
        manual = FolderOrder.project(manual, members, keys);
        orders = FolderOrder.edit(orders, orderShelf, keys, stamp);
      }
    }
    final name = body['name']?.toString().trim() ?? current.name;
    if (name.isEmpty)
      return jsonError(400, 'invalid_name', 'Folder name is required.');
    final parent = body['parentKey']?.toString() ?? current.parentKey;
    final target = remove
        ? 'group:root'
        : name == current.name && parent == current.parentKey
            ? key
            : SyncKeyBuilder.groupKey(id: 1, name: name, parentKey: parent);
    // The native codec derives identity from parent and name. Move references
    // and the old tombstone together so a rename survives a native round trip.
    if (target != key) {
      if (groups.any((g) => !g.isDeleted && g.parentKey == key)) {
        return jsonError(409, 'has_children', 'Move child folders first.');
      }
      final conflict = groups.where((g) => !g.isDeleted && g.groupKey == target).firstOrNull;
      if (!remove && conflict != null) return _duplicate(conflict);
      for (final deleted in [false, true]) {
        for (final book
            in db.listBooks(groupKey: key, includeDeleted: deleted)) {
          db.upsertMergedBookInTxn(
              book.record.copyWith(
                  groupKey: target,
                  metaHlc: db.nextServerHlc(
                      nodeId: device, observe: book.record.metaHlc)),
              sourceDevice: device);
        }
      }
      db.upsertMergedGroupInTxn(
          current.copyWith(
              isDeleted: true,
              updateTimeIso: now,
              hlc: db.nextServerHlc(nodeId: device, observe: current.hlc)),
          sourceDevice: device);
      if (remove) return jsonOk({'ok': true, 'groupKey': key});
    }
    final prior = groups.where((g) => g.groupKey == target).firstOrNull;
    final record = SyncGroupRecord(
        groupKey: target,
        name: name,
        parentKey: parent,
        shelf: claim ?? current.shelf,
        manualOrder: manual,
        shelfOrders: orders,
        isDeleted: false,
        createTimeIso: current.createTimeIso,
        updateTimeIso: now,
        hlc: target == key ? stamp : db.nextServerHlc(nodeId: device, observe: prior?.hlc));
    final (saved, _, _) =
        db.upsertMergedGroupInTxn(record, sourceDevice: device);
    return jsonOk(saved.toJson());
  }

  Response _listTags(Request req) {
    // Match the exact links removed by changeTagInTxn, including trashed books.
    final usage = {
      for (final row in db.db.select('SELECT tag_key, COUNT(*) AS n, '
          'MAX(server_seq) AS revision FROM book_tags '
          'WHERE is_deleted=0 GROUP BY tag_key'))
        row['tag_key']: row,
    };
    return jsonOk({
      'tags': [
        for (final tag in db.listTags(
            includeDeleted: req.url.queryParameters['deleted'] == '1'))
          {
            ...tag.toJson(),
            'bookCount': usage[tag.tagKey]?['n'] ?? 0,
            'usageSeq': usage[tag.tagKey]?['revision'] ?? 0,
          }
      ],
    });
  }

  Future<Response> _createTag(Request req) async {
    final principal = requirePrincipal(req);
    final body = await readJsonBody(req);
    final name = body['name']?.toString().trim() ?? '';
    if (name.isEmpty) {
      return jsonError(400, 'invalid_name', 'Tag name is required.');
    }
    final tagKey = SyncKeyBuilder.tagKey(name);
    final (rec, seq) = await db.writeTxn(() {
      final prior = db
          .listTags(includeDeleted: true)
          .where((g) => g.tagKey == tagKey)
          .firstOrNull;
      if (prior != null && !prior.isDeleted) return (prior, db.latestSeq);
      final hlc =
          db.nextServerHlc(nodeId: principal.deviceId, observe: prior?.hlc);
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

  Future<Response> _deleteTag(Request req, String rawTagKey) =>
      _changeTag(req, decodePathParam(rawTagKey), true);
  Future<Response> _patchTag(Request req, String rawTagKey) =>
      _changeTag(req, decodePathParam(rawTagKey), false);

  Future<Response> _changeTag(Request req, String key, bool remove) async {
    final principal = requirePrincipal(req);
    final device = principal.deviceId;
    final body = await readJsonBody(req);
    final response =
        await db.writeTxn(() => changeTagInTxn(db, device, key, remove, body));
    if (response.statusCode == 200)
      _emit(
          principal, db.latestSeq, remove ? 'tag.deleted' : 'tag.updated', key);
    return response;
  }

  static Response changeTagInTxn(CloudDatabase db, String device, String key,
      bool remove, Map<String, dynamic> body) {
    final tags = db.listTags(includeDeleted: true);
    final current =
        tags.where((t) => t.tagKey == key && !t.isDeleted).firstOrNull;
    if (current == null ||
        (body['hlc'] != null && body['hlc'] != current.hlc.encode())) {
      return jsonError(409, 'tag_changed', 'Tag changed. Reload first.');
    }
    final name = body['name']?.toString().trim() ?? current.name;
    if (name.isEmpty)
      return jsonError(400, 'invalid_name', 'Tag name is required.');
    final target = SyncKeyBuilder.tagKey(name);
    final prior = tags.where((t) => t.tagKey == target).firstOrNull;
    if (!remove && target != key && prior != null && !prior.isDeleted) {
      return jsonError(409, 'duplicate', 'Tag already exists.');
    }
    if (remove || target != key) {
      final links = db.db.select(
          'SELECT book_key, server_seq FROM book_tags WHERE tag_key=? AND is_deleted=0 ORDER BY server_seq DESC',
          [key]);
      if (remove &&
          body.containsKey('usageSeq') &&
          (body['usageSeq'] != (links.firstOrNull?['server_seq'] ?? 0) ||
              body['bookCount'] != links.length)) {
        return jsonError(409, 'tag_changed', 'Tag assignments changed.');
      }
      for (final row in links) {
        final book = row['book_key'] as String;
        setTagInTxn(db, device, book, key, false);
        if (!remove) setTagInTxn(db, device, book, target, true);
      }
      db.upsertMergedTagInTxn(
          SyncTagRecord(
              tagKey: key,
              name: current.name,
              colorValue: current.colorValue,
              isDeleted: true,
              hlc: db.nextServerHlc(nodeId: device, observe: current.hlc)),
          sourceDevice: device);
      if (remove) return jsonOk({'ok': true});
    }
    final (saved, _, _) = db.upsertMergedTagInTxn(
        SyncTagRecord(
            tagKey: target,
            name: name,
            colorValue:
                (body['colorValue'] as num?)?.toInt() ?? current.colorValue,
            isDeleted: false,
            hlc: db.nextServerHlc(nodeId: device, observe: prior?.hlc)),
        sourceDevice: device);
    return jsonOk(saved.toJson());
  }

  static void setTagInTxn(CloudDatabase db, String device, String bookKey,
      String tagKey, bool active) {
    final key = SyncKeyBuilder.bookTagKey(bookKey, tagKey);
    final old = db.db.select(
        'SELECT hlc FROM book_tags WHERE relation_key=?', [key]).firstOrNull;
    final hlc = db.nextServerHlc(
        nodeId: device, observe: HlcTimestamp.parse(old?['hlc'] as String?));
    db.upsertMergedBookTagInTxn(
        SyncBookTagRecord(
            key: key,
            bookKey: bookKey,
            tagKey: tagKey,
            isDeleted: !active,
            hlc: hlc),
        sourceDevice: device);
  }

  Future<Response> _setBookTags(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final body = await readJsonBody(req);
    final desired =
        (body['tagKeys'] as List? ?? const []).map((e) => e.toString()).toSet();
    final seq = await db.writeTxn(() {
      final book = db.getBook(bookKey);
      if (book == null ||
          book.record.isDeleted ||
          !db.listTags().map((t) => t.tagKey).toSet().containsAll(desired))
        return null;
      final current = book.tagKeys.toSet();
      for (final key in desired.union(current)) {
        if (desired.contains(key) != current.contains(key)) {
          setTagInTxn(
              db, principal.deviceId, bookKey, key, desired.contains(key));
        }
      }
      return db.latestSeq;
    });
    if (seq == null)
      return jsonError(409, 'book_changed', 'Book or tags unavailable.');
    _emit(principal, seq, 'book.tags_updated', bookKey);
    return jsonOk(
        {'ok': true, 'bookKey': bookKey, 'tagKeys': desired.toList()});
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
      return jsonError(
          400, 'invalid_theme', 'backgroundColor and textColor required.');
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
    final existing = db
        .listThemes(includeDeleted: true)
        .where((t) => t.themeKey == key)
        .firstOrNull;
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

  Future<Response> _patchBookPreferences(Request req, String rawKey) async {
    final principal = requirePrincipal(req);
    final key = decodePathParam(rawKey);
    final sha = req.url.queryParameters['sha'];
    final preferences = SharedPreferences(db, 'books');
    try {
      final patch = await readJsonBody(req);
      final result = await db.writeTxn(() {
        final seq = preferences.writeBook(key, sha, patch, principal.deviceId);
        return (seq, preferences.readBook(key, sha));
      });
      _emit(principal, result.$1, 'preference.updated', preferences.wire);
      return jsonOk(result.$2);
    } on StateError {
      return jsonError(409, 'preference_conflict', 'Book or settings changed.');
    } on FormatException {
      return jsonError(400, 'invalid_preference', 'Unsupported book setting.');
    } on TypeError {
      return jsonError(400, 'invalid_preference', 'Invalid setting type.');
    }
  }

  Response _getPreferences(Request req) {
    final safe = PreferencePolicy.publicList(db.getAllPreferences());
    return jsonOk({'preferences': safe});
  }

  Future<Response> _preferenceConflicts(Request req, String group) async {
    final principal = requirePrincipal(req);
    if (group != 'books' && !SharedPreferences.groups.contains(group)) {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final prefs = SharedPreferences(db, group);
    final book = req.url.queryParameters['book'];
    final sha = req.url.queryParameters['sha'];
    if (req.method == 'GET') {
      return jsonOk({'items': prefs.reviews(book: book, sha: sha)});
    }
    try {
      final body = await readJsonBody(req);
      final seq = await db.writeTxn(() =>
          prefs.resolve(body, principal.deviceId, book: book, sha: sha));
      _emit(principal, seq, 'preference.updated', prefs.wire);
      return jsonOk({'ok': true, 'seq': seq});
    } on StateError {
      return jsonError(409, 'preference_conflict', 'Setting changed.');
    } on FormatException {
      return jsonError(400, 'invalid_preference', 'Invalid choice.');
    } on TypeError {
      return jsonError(400, 'invalid_preference', 'Invalid choice.');
    }
  }

  Future<Response> _patchPreferences(Request req, String rawGroup) async {
    final principal = requirePrincipal(req);
    final group = decodePathParam(rawGroup);
    if (SharedPreferences.groups.contains(group)) {
      final preferences = SharedPreferences(db, group);
      try {
        final patch = await readJsonBody(req);
        final seq = await db
            .writeTxn(() => preferences.write(patch, principal.deviceId));
        _emit(principal, seq, 'preference.updated', preferences.wire);
        return jsonOk({'ok': true, 'seq': seq, ...preferences.read()});
      } on StateError {
        return jsonError(409, 'preference_conflict',
            'Resolve the conflicting setting first.');
      } on FormatException {
        return jsonError(
            400, 'invalid_preference', 'Unsupported setting or value.');
      } on TypeError {
        return jsonError(400, 'invalid_preference', 'Invalid setting type.');
      }
    }
    if (group != 'web_appearance') {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final body = await readJsonBody(req);
    final seq = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      return db.upsertPreferenceInTxn(
        prefGroup: group,
        payload: PreferencePolicy.filter(group,
            {...?db.getPreferenceGroup(group)?['payload'] as Map?, ...body}),
        hlc: hlc,
        sourceDevice: principal.deviceId,
      );
    });
    _emit(principal, seq, 'preference.updated', group);
    return jsonOk({'ok': true, 'prefGroup': group, 'seq': seq});
  }

  bool _validDate(String date) {
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) return false;
    return DateTime.tryParse('${date}T00:00:00Z')
            ?.toIso8601String()
            .substring(0, 10) ==
        date;
  }

  Response _randomHighlight(Request req) {
    final row = db.db.select('''
      SELECT n.book_key AS bookKey, n.cfi, n.content, n.chapter
      FROM notes n INNER JOIN books b ON b.book_key = n.book_key
      WHERE n.is_deleted = 0 AND b.is_deleted = 0
        AND n.type IN ('highlight','underline','bookmark')
        AND (trim(n.content) != '' OR trim(n.chapter) != '')
      ORDER BY RANDOM() LIMIT 1
    ''').firstOrNull;
    return jsonOk(
        {'note': row == null ? null : Map<String, dynamic>.from(row)});
  }

  Response _getStatistics(Request req) {
    final today = req.url.queryParameters['today']?.trim();
    final validToday = (today != null && _validDate(today)) ? today : null;
    return jsonOk(db.getReadingStatistics(todayIso: validToday));
  }

  // Check only the selected book and dates. Two changes can restore the
  // same total while replacing the time that the user actually reviewed.
  bool _timeChanged(String key, String start, String end, Object? observed) {
    if (db.getBook(key)?.record.isDeleted != false) return true;
    if (observed == null) return false; // Older clients omit the snapshot.
    if (observed is! int || observed < 0 || observed > db.latestSeq) return true;
    for (final table in ['reading_time_counters', 'reading_time_cleared']) {
      if (db.db.select(
          'SELECT 1 FROM $table WHERE book_key = ? AND server_seq > ? '
          '${start.isEmpty ? '' : 'AND date BETWEEN ? AND ? '}LIMIT 1',
          [key, observed, if (start.isNotEmpty) ...[start, end]]).isNotEmpty) return true;
    }
    return false;
  }

  // Match native ReadingTimeEdit. Check the displayed total and clear every
  // day in one transaction. Undo adds the removed deltas exactly once, so it
  // cannot erase newer reading from another client or duplicate a retry.
  Future<Response> _editPeriod(Request req) async {
    final principal = requirePrincipal(req);
    final data = await readJsonBody(req);
    final key = data['bookKey'];
    if (key is! String || key.isEmpty || db.getBook(key) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final start = data['from'] ?? '';
    final end = data['to'] ?? '';
    final expected = data['expectedSeconds'];
    final undo = data['undo'];
    final operation = data['seq'];
    if (undo != null) {
      // The combined time of several writers can exceed the 24-hour
      // manual-entry limit. An undo cannot exceed what was cleared.
      final cleared = {
        for (final row in db.db.select(
          'SELECT date, SUM(cleared_seconds) AS total FROM reading_time_cleared '
          'WHERE book_key = ? GROUP BY date',
          [key],
        ))
          row['date'] as String: row['total'] as int,
      };
      if (operation is! int ||
          operation < 1 ||
          operation > db.latestSeq ||
          undo is! Map ||
          undo.isEmpty ||
          !undo.entries.every((e) =>
              _validDate(e.key as String) &&
              e.value is int &&
              e.value > 0 &&
              e.value <= (cleared[e.key] ?? 0))) {
        return jsonError(400, 'invalid_undo', 'Invalid duration or date.');
      }
    } else if (expected is! int ||
        expected <= 0 ||
        start is! String ||
        end is! String ||
        ((start != '' || end != '') &&
            (!_validDate(start) ||
                !_validDate(end) ||
                start.compareTo(end) > 0))) {
      return jsonError(
          400, 'invalid_period', 'Invalid period or expected duration.');
    }
    final removed = <String, int>{};
    final seq = await db.writeTxn(() {
      if (undo is Map) {
        if (db.getBook(key)?.record.isDeleted != false) return null;
        for (final item in undo.entries) {
          db.addReadingSecondsDeltaInTxn(
              deviceId: principal.deviceId,
              bookKey: key,
              date: item.key,
              deltaSeconds: item.value,
              idempotencyKey: 'time-undo:$operation:$key:${item.key}');
        }
      } else {
        if (_timeChanged(key, start, end, data['observedSeq'])) return null;
        for (final row in db.getReadingStatistics()['entries'] as List) {
          final date = row['date'] as String;
          if (row['bookKey'] != key ||
              (start != '' &&
                  (date.compareTo(start) < 0 || date.compareTo(end) > 0)))
            continue;
          removed[date] = row['seconds'] as int;
        }
        if (removed.values.fold<int>(0, (sum, v) => sum + v) != expected)
          return null;
        for (final date in removed.keys) {
          db.setReadingSecondsInTxn(
              bookKey: key,
              date: date,
              targetSeconds: 0,
              sourceDevice: principal.deviceId);
        }
      }
      return db.latestSeq;
    });
    if (seq == null)
      return jsonError(
          409, 'reading_time_changed', 'Reading time has changed.');
    final total = db.bookReadingTotals({key})[key] ?? 0;
    _emit(principal, seq, 'reading_time.updated', key, totalReadingSeconds: total);
    return jsonOk({
      'seq': seq,
      'totalReadingSeconds': total,
      if (undo == null) 'removed': removed,
    });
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
    final seconds = body['seconds'];
    if (bookKey.isEmpty ||
        !_validDate(date) ||
        seconds is! int ||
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
    final result = await db.writeTxn(() {
      if (_timeChanged(bookKey, date, date, body['observedSeq'])) return null;
      return db.setReadingSecondsInTxn(
        bookKey: bookKey,
        date: date,
        targetSeconds: seconds,
        sourceDevice: principal.deviceId,
      );
    });
    if (result == null) {
      return jsonError(409, 'reading_time_changed', 'Reading time has changed.');
    }
    final (seq, changed, finalSeconds) = result;
    final total = db.bookReadingTotals({bookKey})[bookKey] ?? 0;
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
              'totalReadingSeconds': total,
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
      'totalReadingSeconds': total,
    });
  }

  Future<Response> _deleteReadingTime(Request req) async {
    final principal = requirePrincipal(req);
    var bookKey = req.url.queryParameters['bookKey']?.trim() ?? '';
    var date = req.url.queryParameters['date']?.trim() ?? '';
    if (bookKey.isEmpty || date.isEmpty) {
      try {
        final body = await readJsonBody(req);
        bookKey = bookKey.isEmpty
            ? (body['bookKey']?.toString().trim() ?? '')
            : bookKey;
        date = date.isEmpty ? (body['date']?.toString().trim() ?? '') : date;
      } catch (_) {}
    }
    if (bookKey.isEmpty || !_validDate(date)) {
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
    final total = db.bookReadingTotals({bookKey})[bookKey] ?? 0;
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
              'totalReadingSeconds': total,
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
      'totalReadingSeconds': total,
    });
  }

  void _emit(dynamic principal, int seq, String type, String key,
      {int? totalReadingSeconds}) {
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId as String,
        sourceName: principal.deviceName as String,
        changes: [
          {
            'type': type,
            'key': key,
            if (totalReadingSeconds != null) ...{
              'bookKey': key,
              'totalReadingSeconds': totalReadingSeconds,
            },
          },
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }
}
