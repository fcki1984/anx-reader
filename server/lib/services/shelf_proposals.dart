part of 'reading_proposals.dart';

// Older signatures repeated the full manual order for every moved book.
// Stream the identical JSON into the digest when confirming those drafts.
String _legacyShelfHash(Object data) {
  late Digest digest;
  final sink = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback((out) => digest = out.single));
  JsonUtf8Encoder().startChunkedConversion(sink)
    ..add(data)
    ..close();
  return digest.toString();
}

/// One read-only snapshot per tool call, also shared by independent drafts.
class _ShelfDisplay {
  _ShelfDisplay(this.db);
  final CloudDatabase db;
  late final _ambiguous = {
    for (final row in db.db.select('''
      SELECT title, trim(author) AS author_name, upper(format) AS kind
      FROM books WHERE is_deleted=0
      GROUP BY title, trim(author), upper(format) HAVING count(*)>1
    ''')) (row['title'], row['author_name'], row['kind']),
  };
  late final _nested = {
    for (final row in db.db.select('''
      SELECT name FROM groups WHERE is_deleted=0
        AND parent_key IS NOT NULL AND parent_key NOT IN ('','group:root')
    ''')) (row['name'] as String).trim().toLowerCase(),
  };

  String folder(String name, [SyncGroupRecord? source]) {
    final quoted = jsonEncode(name);
    if (!_nested.contains(name.trim().toLowerCase())) return quoted;
    final parent = source?.parentKey;
    return parent == null || parent.isEmpty || parent == _root
        ? '$quoted（根目录下的文件夹）'
        : '$quoted（子文件夹）';
  }

  String book(CloudBookRow row) {
    final b = row.record;
    final author = b.author.trim(), format = row.format.toUpperCase();
    return [
      jsonEncode(b.title),
      if (author.isNotEmpty) jsonEncode(author),
      format,
      if (_ambiguous.contains((b.title, author, format)))
        '版本 ${_hash(b.bookKey).substring(0, 8)}',
    ].join(' · ');
  }
}

/// Build a shelf preview without using even a temporary database write.
/// The same calculation runs inside the existing confirmation transaction.
class _ShelfPlan {
  _ShelfPlan(this.proposal);
  final _Proposal proposal;
  CloudDatabase get db => proposal.db;
  bool get batch => proposal.args['atomic'] == true;
  late final List<Json> changes =
      batch ? (proposal.args['changes'] as List).cast<Json>() : [proposal.args];
  final _lines = <String>[];
  final _versions = <Object?>[];
  final _apply = <void Function(String)>[];
  final _books = <String>{};
  bool _createIfMissing = false;
  bool _createFolderIfMissing = false;
  bool _movingWithinCabinet = false;

  _Plan build() {
    if (proposal.scope != null &&
        (batch || proposal.action != 'addToCabinet')) {
      throw _invalid;
    }
    var label = '标签';
    switch (proposal.tool) {
      case 'bookshelf_organize':
        final cabinets = changes
            .where((c) => const {
                  'createCabinet',
                  'createCabinetFolder',
                  'addToCabinet'
                }.contains(c['action']))
            .toList();
        final folders = cabinets.length != changes.length;
        if (folders) _folders();
        if (cabinets.isNotEmpty) _cabinets(cabinets);
        label = cabinets.isEmpty
            ? '文件夹'
            : folders
                ? '书架'
                : '书柜';
      case 'apply_book_tags':
        _tags();
      default:
        throw _invalid;
    }
    if (_lines.isEmpty) throw const _AlreadySet(wholePlan: true);
    final title = batch
        ? '整批整理$label（${_lines.length} 项）'
        : switch (proposal.action) {
            'createCabinetFolder' => '新建柜内文件夹',
            'addToCabinet' => _movingWithinCabinet ? '柜内移动' : '加入书柜',
            _ => '新建$label',
          };
    final plan =
        proposal.preview(title, '', _lines.join('\n'), _versions, (device) {
      for (final apply in _apply) {
        apply(device);
      }
    });
    if (batch) plan.preview['shelfBatch'] = true;
    if (_createIfMissing) plan.preview['_createIfMissing'] = true;
    if (_createFolderIfMissing) plan.preview['_createFolderIfMissing'] = true;
    return plan;
  }

  _Proposal _item(Json change) =>
      _Proposal(db, {...proposal.draft, 'args': change},
          display: proposal.display);
  String _name(dynamic text) {
    final name = _required(text);
    if (RegExp(r'[\r\n\u2028\u2029]').hasMatch(name)) throw _invalid;
    return name;
  }

  String _quote(String text) => jsonEncode(text);
  String _folder(String name, [SyncGroupRecord? source]) => proposal.modernShelf
      ? proposal.display.folder(name, source)
      : _quote(name);
  String _label(CloudBookRow row) {
    if (proposal.modernShelf) return proposal.display.book(row);
    final b = row.record;
    return '${_quote(b.title)} · ${_quote(b.author)} · ${row.format.toUpperCase()} · ${_quote(b.bookKey)}';
  }

  CloudBookRow _book(Json change) {
    final row = _item(change).book();
    final b = row.record;
    if (!_books.add(b.bookKey)) throw _invalid;
    _versions.add([
      b.bookKey,
      b.metaHlc.encode(),
      b.deleteHlc.encode(),
      b.filePath,
      b.fileMd5,
      row.fileSha256,
      b.groupKey
    ]);
    return row;
  }

  void _folders() {
    final all = {
      for (final g in db.listGroups(includeDeleted: true)) g.groupKey: g
    };
    String key(String name) => SyncKeyBuilder.groupKey(id: 1, name: name);
    final removed = <String>{}, targets = <String>{}, renamed = <String>{};
    final destinations = <String, String>{};
    final created = <String>{};
    final owner = {
      for (final g in all.values)
        if (!g.isDeleted) g.groupKey: g.shelf,
    };
    final seen = <String>{};
    void remember(String key) {
      if (seen.add(key)) _versions.add([key, all[key]?.toJson()]);
    }

    // Name-derived cloud keys change on rename. Use only final names below.
    for (final change in changes.where((c) => c['action'] == 'rename')) {
      final source = key(_name(change['name'])),
          next = _name(change['newName']);
      final target = key(next);
      if (!renamed.add(source) ||
          !targets.add(target) ||
          source != target &&
              (!removed.add(source) || all[target]?.isDeleted == false))
        throw _invalid;
      final plan = _item(change).organize();
      owner[target] = owner[source];
      _lines.add(
          '重命名文件夹 ${_folder(all[source]!.name)} → ${_folder(next)}（${owner[source] == "mixed" ? "同时影响书籍和漫画，" : ""}影响 ${_members(source).length} 本，含最近删除）');
      if (proposal.modernShelf) {
        // The rename's own signature already covers its source and members.
        seen.add(source);
        _versions.add(plan.preview['version']);
        remember(target);
      } else {
        _versions.add([plan.preview['version'], all[target]?.toJson()]);
      }
      _apply.add(plan.apply);
    }
    for (final change in changes.where((c) => c['action'] == 'createFolder')) {
      _item(change).only('action name shelf');
      final name = _name(change['name']);
      final to = key(name), shelf = change['shelf'] as String? ?? 'book';
      if (removed.contains(to) ||
          !FolderOrder.accepts(owner.putIfAbsent(to, () => shelf), shelf)) {
        throw _invalid;
      }
      final prior = all[to];
      if (proposal.modernShelf) {
        remember(to);
      } else {
        _versions.add(prior?.toJson());
      }
      if (!targets.add(to) || prior?.isDeleted == false) continue;
      _lines.add('新建文件夹 ${_folder(name)}（${_shelfLabel(shelf)}）');
      _apply.add(
          (device) => proposal.createFolder(device, to, name, shelf, prior));
    }
    for (final change in changes
        .where((c) => c['action'] == 'move' || c['action'] == 'ungroup')) {
      final row = _book(change);
      final book = row.record;
      final moving = change['action'] == 'move';
      _item(change).checkMove(row);
      final name = moving ? _name(change['name']) : '';
      final to = moving ? key(name) : _root;
      if (removed.contains(to)) throw _invalid;
      final from = all[book.groupKey], target = all[to];
      if (moving) {
        final shelf = FolderOrder.shelfOf(row.format);
        if (!FolderOrder.accepts(owner.putIfAbsent(to, () => shelf), shelf)) {
          throw _invalid;
        }
      }
      if (book.groupKey != _root && (from == null || from.isDeleted))
        throw _invalid;
      if (proposal.modernShelf) {
        remember(book.groupKey);
        remember(to);
      } else {
        _versions.add([from?.toJson(), target?.toJson()]);
      }
      // Repeating a mixed plan can include books already in the right folder.
      // Keep them in the version check, but leave their metadata untouched.
      if (book.groupKey == to) continue;
      if (moving &&
          (target == null || target.isDeleted) &&
          !targets.contains(to) &&
          created.add(to)) {
        _lines.add('新建文件夹 ${_folder(name)}');
        _apply.add((device) => proposal.createFolder(
            device, to, name, FolderOrder.shelfOf(row.format), target));
      }
      final before =
          book.groupKey == _root ? '书架根目录' : _folder(from!.name, from);
      final after = moving
          ? _folder(target != null && !target.isDeleted ? target.name : name)
          : '书架根目录';
      _lines.add('移动 ${_label(row)} · $before → $after');
      destinations[book.bookKey] = to;
      _apply.add((device) {
        // A preceding rename may already have moved this book. Do not
        // reload every group's manual order to apply one validated move.
        final current = db.getBook(book.bookKey);
        if (current == null ||
            current.record.isDeleted ||
            !db.acceptsGroup(to, current.format)) throw _invalid;
        if (current.record.groupKey != to) {
          proposal.moveBook(device, current.record, to);
        }
      });
    }
    for (final change in changes.where((c) => c['action'] == 'deleteEmpty')) {
      _item(change).only('action name');
      final source = key(_name(change['name']));
      final folder = all[source];
      final members = _members(source);
      if (folder == null ||
          folder.isDeleted ||
          folder.shelf == null ||
          !removed.add(source) ||
          targets.contains(source) ||
          destinations.containsValue(source) ||
          members.any((k) => !destinations.containsKey(k)) ||
          all.values.any((g) => !g.isDeleted && g.parentKey == source))
        throw _invalid;
      if (proposal.modernShelf) {
        remember(source);
        _versions.add(members);
      } else {
        _versions.add([folder.toJson(), members]);
      }
      _lines
          .add('删除${members.isEmpty ? "空" : "移空后的"}文件夹 ${_folder(folder.name)}'
              '${folder.shelf == "mixed" ? "（同时影响书籍和漫画）" : ""}');
      // Recheck emptiness including trash and child folders after all moves.
      _apply.add((device) => _item(change).organize().apply(device));
    }
  }

  String _shelfLabel(String shelf) => shelf == 'comic' ? '漫画架' : '书籍架';

  void _cabinets(Iterable<Json> entries) {
    final targets = <(String, String), (String, String)>{};
    final folders = <(String, String), (String, String)>{};
    final placements = <(String, String), String?>{};
    final start = _apply.length;
    // A folder placement also satisfies a plain add for this cabinet.
    // Resolve the more specific request first, regardless of input order.
    final ordered = entries
        .where((e) => e.containsKey('folderName'))
        .followedBy(entries.where((e) => !e.containsKey('folderName')));
    for (final change in ordered) {
      final item = _item(change);
      final add = change['action'] == 'addToCabinet';
      final createFolder = change['action'] == 'createCabinetFolder';
      item.only(add
          ? 'action name shelf bookKey folderName'
          : createFolder
              ? 'action name shelf folderName'
              : 'action name shelf');
      final folderName = createFolder || change.containsKey('folderName')
          ? _name(change['folderName'])
          : null;
      final name = _name(change['name']);
      if (ShelfCabinets.reservedNames.contains(name)) throw _invalid;
      final row = add ? item.book() : null;
      final shelf = row == null
          ? change['shelf'] as String? ?? 'book'
          : FolderOrder.shelfOf(row.format);
      if (change['shelf'] != null && change['shelf'] != shelf) throw _invalid;
      final key = name.toLowerCase();
      final (id, display) = targets.putIfAbsent((shelf, key), () {
        final existing = db.db.select(
            'SELECT id,name FROM shelf_cabinets WHERE shelf=? AND name_key=?',
            [shelf, key]).firstOrNull;
        // Independent additions may be confirmed in any order. If the
        // cabinet already existed at preview time, pin its exact identity.
        _createIfMissing = !batch &&
            (add || createFolder) &&
            (existing == null || proposal.draft['_createIfMissing'] == true);
        _versions.add(_createIfMissing ? null : existing?['id']);
        if (existing != null) {
          return (
            existing['id'] as String,
            _createIfMissing ? name : existing['name'] as String
          );
        }
        final id = _uuid.v4();
        if (!_createIfMissing) {
          _lines.add('新建书柜 ${_quote(name)}（${_shelfLabel(shelf)}）');
        }
        _apply.add((_) => db.db.execute(
            'INSERT INTO shelf_cabinets (id,shelf,name,name_key) VALUES (?,?,?,?)',
            [id, shelf, name, key]));
        return (id, name);
      });
      final cabinet =
          '${_quote(display)}（${_shelfLabel(shelf)}${_createIfMissing ? "，缺少时新建" : ""}）';
      final folder = folderName == null
          ? null
          : folders.putIfAbsent((id, folderName.toLowerCase()), () {
              final key = folderName.toLowerCase();
              final existing = db.db.select(
                  'SELECT id,name FROM shelf_series WHERE cabinet_id=? AND name_key=?',
                  [id, key]).firstOrNull;
              _createFolderIfMissing = !batch &&
                  add &&
                  (existing == null ||
                      proposal.draft['_createFolderIfMissing'] == true);
              _versions
                  .add([key, _createFolderIfMissing ? null : existing?['id']]);
              if (existing != null) {
                return (
                  existing['id'] as String,
                  _createFolderIfMissing
                      ? folderName
                      : existing['name'] as String
                );
              }
              final series = _uuid.v4();
              if (!_createFolderIfMissing) {
                _lines.add('在书柜 $cabinet 新建文件夹 ${_quote(folderName)}');
              }
              _apply.add((_) => db.db.execute(
                  'INSERT INTO shelf_series (id,cabinet_id,name,name_key) VALUES (?,?,?,?)',
                  [series, id, folderName, key]));
              return (series, folderName);
            });
      if (row == null) continue;
      final book = row.record;
      final placement = (id, book.bookKey);
      if (placements.containsKey(placement)) {
        if (folder != null && placements[placement] != folder.$1)
          throw _invalid;
        continue;
      }
      placements[placement] = folder?.$1;
      final placed = db.db.select('''
        SELECT p.series_id,p.sort_order,s.name FROM shelf_places p
          LEFT JOIN shelf_series s ON p.cabinet_id=s.cabinet_id AND p.series_id=s.id
        WHERE p.cabinet_id=? AND p.book_key=?
      ''', [id, book.bookKey]).firstOrNull;
      _versions.add([
        book.bookKey,
        book.deleteHlc.encode(),
        row.fileSha256,
        book.filePath,
        book.fileMd5,
        row.format,
        placed != null,
        if (folder != null) placed?.values.toList()
      ]);
      final destination = folder == null
          ? ''
          : '文件夹 ${_quote(folder.$2)}${_createFolderIfMissing ? "（缺少时新建）" : ""}';
      if (placed == null) {
        _lines.add(
            '加入书柜 $cabinet${folder == null ? "" : " · $destination"} · ${_label(row)}');
        _apply.add((_) => db.db.execute(
            'INSERT INTO shelf_places (cabinet_id,book_key,series_id) VALUES (?,?,?)',
            [id, book.bookKey, folder?.$1]));
      } else {
        if (folder == null || placed['series_id'] == folder.$1) continue;
        _movingWithinCabinet = true;
        final from = placed['series_id'] == null
            ? '柜内根目录'
            : '文件夹 ${_quote(_required(placed['name']))}';
        _lines.add('书柜 $cabinet · ${_label(row)} · $from → $destination');
        // Only a move between different positions drops the source slot.
        // All other memberships and the destination's order stay untouched.
        _apply.add((_) => db.db.execute(
            'UPDATE shelf_places SET series_id=?,sort_order=NULL WHERE cabinet_id=? AND book_key=?',
            [folder.$1, id, book.bookKey]));
      }
    }
    if (_apply.length != start) _apply.add((_) => ShelfCabinets(db).advance());
  }

  List<String> _members(String key) => [
        for (final row in db.db.select(
            'SELECT book_key FROM books WHERE group_key=? ORDER BY book_key',
            [key]))
          row['book_key'] as String
      ];

  List<List<Object?>> _links(String key) => [
        for (final row in db.db.select(
            'SELECT book_key,hlc FROM book_tags WHERE tag_key=? AND is_deleted=0 ORDER BY book_key',
            [key]))
          row.values.toList()
      ];

  void _tags() {
    final all = {
      for (final tag in db.listTags(includeDeleted: true)) tag.tagKey: tag
    };
    final retired = <String>{},
        defined = <String, String>{},
        mergedInto = <String>{},
        recolored = <String>{};
    String key(String name) => SyncKeyBuilder.tagKey(name);
    String display(SyncTagRecord tag) => [
          _quote(tag.name),
          if (tag.colorValue != null)
            '#${(tag.colorValue! & 0xffffff).toRadixString(16).padLeft(6, "0").toUpperCase()}'
        ].join(' · ');
    for (final change in changes.where((c) => c['action'] != 'set')) {
      final name = _name(change['name']),
          next = _name(change['newName'] ?? name);
      final source = key(name), target = key(next);
      final from = all[source], to = all[target];
      final links = _links(source);
      if (retired.contains(target) ||
          retired.contains(source) ||
          defined.containsKey(source) ||
          mergedInto.contains(source)) throw _invalid;
      _versions.add([from?.toJson(), to?.toJson(), links]);
      if (change['action'] == 'merge') {
        _item(change).only('action name newName color');
        if (from == null ||
            from.isDeleted ||
            to == null ||
            to.isDeleted ||
            source == target ||
            defined.containsKey(target)) throw _invalid;
        retired.add(source);
        mergedInto.add(target);
        final rgb = change['color'] == null ? null : _color(change['color']);
        if (rgb != null && !recolored.add(target)) throw _invalid;
        final targetLinks = _links(target);
        _versions.add(targetLinks);
        _lines.add(
            '全库合并标签 ${display(from)}（${links.length} 本）→ ${display(to)}（原有 ${targetLinks.length} 本）。含最近删除，去重并移除原标签。'
            '${rgb == null ? "" : "目标标签改色为 #$rgb。"}');
        _apply.add((device) {
          final linked = targetLinks.map((r) => r.first).toSet();
          for (final link in links) {
            if (linked.contains(link.first)) continue;
            TaxonomyRoutes.setTagInTxn(
                db, device, link.first as String, target, true);
          }
          if (TaxonomyRoutes.changeTagInTxn(
                      db, device, source, true, {'hlc': from.hlc.encode()})
                  .statusCode !=
              200) throw _invalid;
          if (rgb != null &&
              TaxonomyRoutes.changeTagInTxn(db, device, target, false, {
                    'hlc': to.hlc.encode(),
                    'colorValue': int.parse('ff$rgb', radix: 16),
                  }).statusCode !=
                  200) throw _invalid;
        });
      } else {
        if (defined.containsKey(target) ||
            mergedInto.contains(target) ||
            source != target && to != null && !to.isDeleted) throw _invalid;
        final plan = _item(change).tags();
        if (source != target) retired.add(source);
        defined[target] = next;
        final color =
            change['color'] == null ? '' : ' · #${_color(change['color'])}';
        _lines.add(from == null || from.isDeleted
            ? '新建标签 ${_quote(next)}$color'
            : '编辑标签 ${display(from)} → ${_quote(next)}$color（影响 ${links.length} 本，含最近删除）');
        _apply.add(plan.apply);
      }
    }
    for (final change in changes.where((c) => c['action'] == 'set')) {
      _item(change).only('action bookKey tags');
      final row = _book(change);
      final book = row.record.bookKey;
      final desired = <String, String>{
        for (final n in _strings(change['tags'])) key(_name(n)): n
      };
      final old = row.tagKeys.toSet();
      if (desired.keys.any(retired.contains) ||
          old.any((k) => all[k] == null || all[k]!.isDeleted)) throw _invalid;
      _versions.add([
        for (final k in {...old, ...desired.keys}.toList()..sort())
          all[k]?.toJson(),
        for (final link in db.db.select(
            'SELECT tag_key,hlc FROM book_tags WHERE book_key=? ORDER BY tag_key',
            [book]))
          link.values.toList(),
      ]);
      for (final entry in desired.entries) {
        final k = entry.key;
        if (defined.containsKey(k) || all[k]?.isDeleted == false) continue;
        final create = _item({'action': 'create', 'name': entry.value}).tags();
        defined[k] = entry.value;
        _lines.add('新建标签 ${_quote(entry.value)}');
        _apply.add(create.apply);
      }
      final before = old.map((k) => _quote(all[k]!.name)).toList()..sort();
      final after = desired.keys
          .map((k) => _quote(defined[k] ?? all[k]!.name))
          .toList()
        ..sort();
      _lines.add(
          '设置 ${_label(row)} · ${before.isEmpty ? "无标签" : before.join("、")} → ${after.isEmpty ? "移除全部标签" : after.join("、")}');
      _apply.add((device) {
        final live = db.getBook(book)!.tagKeys.toSet();
        for (final k in {...live, ...desired.keys}) {
          if (live.contains(k) != desired.containsKey(k)) {
            TaxonomyRoutes.setTagInTxn(
                db, device, book, k, desired.containsKey(k));
          }
        }
      });
    }
  }
}
