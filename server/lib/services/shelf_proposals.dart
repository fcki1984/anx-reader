part of 'reading_proposals.dart';

/// Build a combined preview without using even a temporary database write.
/// The same calculation runs inside the existing confirmation transaction.
class _ShelfPlan {
  _ShelfPlan(this.proposal);
  final _Proposal proposal;
  CloudDatabase get db => proposal.db;
  List<Json> get changes => (proposal.args['changes'] as List).cast<Json>();
  final _lines = <String>[];
  final _versions = <Object?>[];
  final _apply = <void Function(String)>[];
  final _books = <String>{};

  _Plan build() {
    if (proposal.scope != null) throw _invalid;
    switch (proposal.tool) {
      case 'bookshelf_organize':
        _folders();
      case 'apply_book_tags':
        _tags();
      default:
        throw _invalid;
    }
    if (_lines.isEmpty) throw _invalid;
    final label = proposal.tool == 'bookshelf_organize' ? '文件夹' : '标签';
    final plan = proposal.preview(
        '整批整理$label（${_lines.length} 项）', '', _lines.join('\n'), _versions,
        (device) {
      for (final apply in _apply) {
        apply(device);
      }
    });
    plan.preview['shelfBatch'] = true;
    return plan;
  }

  _Proposal _item(Json change) =>
      _Proposal(db, {...proposal.draft, 'args': change});
  String _name(dynamic text) {
    final name = _required(text);
    if (RegExp(r'[\r\n\u2028\u2029]').hasMatch(name)) throw _invalid;
    return name;
  }

  String _quote(String text) => jsonEncode(text);
  String _label(CloudBookRow row) {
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
    if (changes.any((c) => !const {'rename', 'move', 'ungroup', 'deleteEmpty'}
        .contains(c['action']))) throw _invalid;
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
          '重命名文件夹 ${_quote(all[source]!.name)} → ${_quote(next)}（${owner[source] == "mixed" ? "同时影响书籍和漫画，" : ""}影响 ${_members(source).length} 本，含最近删除）');
      _versions.add([plan.preview['version'], all[target]?.toJson()]);
      _apply.add(plan.apply);
    }
    for (final change in changes
        .where((c) => c['action'] == 'move' || c['action'] == 'ungroup')) {
      final row = _book(change);
      final book = row.record;
      final moving = change['action'] == 'move';
      _item(change).only(moving ? 'action bookKey name' : 'action bookKey');
      final name = moving ? _name(change['name']) : '';
      final to = moving ? key(name) : _root;
      if (removed.contains(to) || book.groupKey == to) throw _invalid;
      final from = all[book.groupKey], target = all[to];
      if (moving) {
        final shelf = FolderOrder.shelfOf(row.format);
        if (!FolderOrder.accepts(owner.putIfAbsent(to, () => shelf), shelf)) {
          throw _invalid;
        }
      }
      if (book.groupKey != _root && (from == null || from.isDeleted))
        throw _invalid;
      _versions.add([from?.toJson(), target?.toJson()]);
      if (moving &&
          (target == null || target.isDeleted) &&
          !targets.contains(to) &&
          created.add(to)) {
        _lines.add('新建文件夹 ${_quote(name)}');
      }
      final before = book.groupKey == _root ? '书架根目录' : _quote(from!.name);
      final after = moving
          ? _quote(target != null && !target.isDeleted ? target.name : name)
          : '书架根目录';
      _lines.add('移动 ${_label(row)} · $before → $after');
      destinations[book.bookKey] = to;
      _apply.add((device) {
        // A preceding rename may already have moved this book or created
        // the target. Reuse the live single-move path, preserving progress.
        if (db.getBook(book.bookKey)?.record.groupKey != to) {
          _item(change).organize().apply(device);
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
      _versions.add([folder.toJson(), members]);
      _lines.add('删除${members.isEmpty ? "空" : "移空后的"}文件夹 ${_quote(folder.name)}'
          '${folder.shelf == "mixed" ? "（同时影响书籍和漫画）" : ""}');
      // Recheck emptiness including trash and child folders after all moves.
      _apply.add((device) => _item(change).organize().apply(device));
    }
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
