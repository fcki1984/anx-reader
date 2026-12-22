import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/utils/color/rgb.dart';

import '../tool_proposal.dart';

/// Tag records and book links share tb_styles. Keep the same sentinels as
/// TagDao and BookTagDao, and roll back all changes on any missing target.
Future<void> applyTagProposal(ToolProposal proposal) async {
  if (proposal.name != 'apply_book_tags' || !proposal.pending) {
    throw StateError('Stale proposal.');
  }
  final plan = proposal.plan;
  await tagDao.writeTransaction((txn) async {
    await proposal.check(txn);
    const table = 'tb_styles';
    const tag = 'abs(font_size - 1) < 0.0001';
    const link = 'abs(font_size - 2) < 0.0001';
    Future<int?> find(String name) async {
      final rows = await txn.query(table,
          columns: ['id'],
          where: '$tag AND lower(font_family) = lower(?)',
          whereArgs: [name]);
      if (rows.length > 1) throw StateError('Ambiguous tag name.');
      return rows.singleOrNull?['id'] as int?;
    }

    Future<void> attach(int bookId, int tagId) async {
      await txn.rawInsert(
          'INSERT INTO tb_styles(font_size,line_height,letter_spacing) '
          'SELECT 2.0,?,? WHERE NOT EXISTS (SELECT 1 FROM tb_styles '
          'WHERE $link AND line_height = ? AND letter_spacing = ?)',
          [bookId, tagId, bookId, tagId]);
    }

    for (final merge in plan['mergeTags']) {
      final source = merge['sourceId'], target = merge['targetId'];
      if (await find(merge['source']) != source ||
          await find(merge['target']) != target) {
        throw StateError('Tag changed.');
      }
      final books = await txn.query(table,
          columns: ['line_height'],
          where: '$link AND letter_spacing = ?',
          whereArgs: [source]);
      for (final row in books) {
        await attach((row['line_height'] as num).toInt(), target);
      }
      await txn.delete(table,
          where: '$link AND letter_spacing = ?', whereArgs: [source]);
      await txn.delete(table, where: '$tag AND id = ?', whereArgs: [source]);
    }
    for (final update in plan['updateTags']) {
      final id = update['id'];
      final name = update['name'];
      final other = name == null ? null : await find(name);
      if (other != null && other != id)
        throw StateError('Conflicting tag name.');
      final count = await txn.update(
          table,
          {
            if (name != null) 'font_family': name,
            if (update['rgb'] != null) 'line_height': parseRgb(update['rgb']),
          },
          where: '$tag AND id = ? AND font_family = ?',
          whereArgs: [id, update['previousName']]);
      if (count != 1) throw StateError('Missing tag.');
    }
    for (final create in plan['createTags']) {
      final name = create['name'];
      final id = await find(name);
      final rgb = parseRgb(create['rgb']);
      if (id == null) {
        await txn.insert(
            table, {'font_size': 1.0, 'font_family': name, 'line_height': rgb});
      } else {
        await txn.update(table, {'line_height': rgb},
            where: '$tag AND id = ?', whereArgs: [id]);
      }
    }

    for (final book in plan['books']) {
      final id = book['bookId'];
      final desired = <int>{};
      for (final entry in book['finalTags']) {
        final tagId = await find(entry['name']);
        if (tagId == null) throw StateError('Missing tag.');
        desired.add(tagId);
        await attach(id, tagId);
      }
      final links = await txn.query(table,
          columns: ['id', 'letter_spacing'],
          where: '$link AND line_height = ?',
          whereArgs: [id]);
      for (final row in links) {
        if (!desired.contains((row['letter_spacing'] as num).toInt())) {
          await txn.delete(table, where: 'id = ?', whereArgs: [row['id']]);
        }
      }
    }
  });
  await proposal.markApplied();
}
