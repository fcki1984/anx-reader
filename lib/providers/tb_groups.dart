import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/tb_group.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'tb_groups.g.dart';

@riverpod
class GroupDao extends _$GroupDao {
  @override
  Future<List<TbGroup>> build() async {
    return await _getAllGroups();
  }

  Future<List<TbGroup>> _getAllGroups() async {
    final db = await DBHelper().database;
    final List<Map<String, dynamic>> maps = await db.query(
      'tb_groups',
      where: 'is_deleted = ?',
      whereArgs: [0],
    );
    return List.generate(maps.length, (i) {
      return TbGroup(
        id: maps[i]['id'],
        name: maps[i]['name'],
        parentId: maps[i]['parent_id'],
        isDeleted: maps[i]['is_deleted'],
        createTime: maps[i]['create_time'],
        updateTime: maps[i]['update_time'],
      );
    });
  }

  Future<TbGroup?> getGroup(int id) async {
    final db = await DBHelper().database;
    final List<Map<String, dynamic>> maps = await db.query(
      'tb_groups',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (maps.isEmpty) {
      return null;
    }
    return TbGroup(
      id: maps[0]['id'],
      name: maps[0]['name'],
      parentId: maps[0]['parent_id'],
      isDeleted: maps[0]['is_deleted'],
      createTime: maps[0]['create_time'],
      updateTime: maps[0]['update_time'],
    );
  }

  Future<List<TbGroup>> getChildGroups(int parentId) async {
    final db = await DBHelper().database;
    final List<Map<String, dynamic>> maps = await db.query(
      'tb_groups',
      where: 'parent_id = ? AND is_deleted = ?',
      whereArgs: [parentId, 0],
    );
    return List.generate(maps.length, (i) {
      return TbGroup(
        id: maps[i]['id'],
        name: maps[i]['name'],
        parentId: maps[i]['parent_id'],
        isDeleted: maps[i]['is_deleted'],
        createTime: maps[i]['create_time'],
        updateTime: maps[i]['update_time'],
      );
    });
  }

  Future<int> insertGroup(int groupId) async {
    final db = await DBHelper().database;
    final now = DateTime.now().toIso8601String();
    // if not exists, insert a new group
    if (await getGroup(groupId) == null) {
      final id = await db.insert(
        'tb_groups',
        {
          'id': groupId,
          'name': "...",
          'parent_id': 0,
          'is_deleted': 0,
          'create_time': now,
          'update_time': now,
        },
      );
      SyncDirtyTracker.instance.markCoreDirty();
      ref.invalidateSelf();
      return id;
    }
    return 0;
  }

  Future<int> updateGroup(TbGroup group) async {
    final db = await DBHelper().database;
    if (group.id <= 0) throw StateError('Cannot change root');
    final result = await db.transaction((txn) async {
      await FolderScope.checkName(txn, group.name,
          except: group.id, parent: group.parentId);
      final count = await txn.update(
          'tb_groups',
          {
            'name': group.name.trim(),
            'update_time': DateTime.now().toIso8601String(),
          },
          where: 'id=? AND is_deleted=0 AND IFNULL(update_time, \'\')=?',
          whereArgs: [group.id, group.updateTime ?? '']);
      if (count != 1) throw StateError('Folder changed');
      return count;
    });
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
    return result;
  }

  Future<void> createEmpty(String name, String shelf) async {
    final db = await DBHelper().database;
    await db.transaction((txn) => FolderScope.create(txn, name, shelf));
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
  }

  Future<void> assignEmpty(TbGroup group, String shelf) async {
    if (group.id <= 0 || !const ['book', 'comic'].contains(shelf)) {
      throw ArgumentError('Invalid folder');
    }
    final db = await DBHelper().database;
    await db.transaction((txn) async {
      if (await FolderScope.owner(txn, group.id) != null) {
        throw StateError('Already assigned');
      }
      final count = await txn.update(
          'tb_groups',
          {
            'shelf': shelf,
            'update_time': DateTime.now().toIso8601String(),
          },
          where:
              'id=? AND shelf IS NULL AND IFNULL(update_time, \'\')=? AND is_deleted=0',
          whereArgs: [group.id, group.updateTime ?? '']);
      if (count != 1) throw StateError('Folder changed');
    });
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
  }

  Future<void> dissolve(TbGroup group) async {
    if (group.id <= 0) throw StateError('Cannot change root');
    final db = await DBHelper().database;
    await db.transaction((txn) async {
      final count = await txn.update('tb_groups',
          {'is_deleted': 1, 'update_time': DateTime.now().toIso8601String()},
          where: 'id=? AND IFNULL(update_time, \'\')=? AND is_deleted=0 '
              'AND NOT EXISTS (SELECT 1 FROM tb_groups WHERE parent_id=? AND is_deleted=0)',
          whereArgs: [group.id, group.updateTime ?? '', group.id]);
      if (count != 1) throw StateError('Folder changed');
      await txn.update('tb_books', {'group_id': 0},
          where: 'group_id=?', whereArgs: [group.id]);
    });
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
  }

  Future<int> softDeleteGroup(int id) async {
    final db = await DBHelper().database;
    final now = DateTime.now().toIso8601String();
    final result = await db.update(
      'tb_groups',
      {
        'is_deleted': 1,
        'update_time': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
    return result;
  }

  Future<void> hardDeleteGroup(int id) async {
    final db = await DBHelper().database;
    await db.delete(
      'tb_groups',
      where: 'id = ?',
      whereArgs: [id],
    );
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
  }

  Future<int> moveGroup(int id, int? newParentId) async {
    final db = await DBHelper().database;
    final now = DateTime.now().toIso8601String();
    final result = await db.update(
      'tb_groups',
      {
        'parent_id': newParentId,
        'update_time': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    SyncDirtyTracker.instance.markCoreDirty();
    ref.invalidateSelf();
    return result;
  }

  Future<void> refresh() async {
    ref.invalidateSelf();
  }
}
