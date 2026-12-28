import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'Android shows actual competing book values and guards the selected edition',
      () async {
    final (container, _, _, web) = await openCloudShelf();
    Prefs().autoSync = false;
    Prefs().syncComicFiles = true;
    final sync = container.read(syncProvider.notifier);
    sync.stopEventStream();
    final db = await DBHelper().database;
    final now = DateTime.now().toUtc().toIso8601String();
    const name = 'comic.cbz';
    final file = File(getBasePath('file/$name'));
    await file.writeAsString(name);
    final digest = md5.convert(utf8.encode(name)).toString();
    final key = 'md5:$digest';
    await db.insert('tb_books', {
      'title': 'Book',
      'author': 'A',
      'description': '',
      'cover_path': '',
      'file_path': 'file/$name',
      'file_md5': digest,
      'last_read_position': 'p1',
      'reading_percentage': 0.1,
      'is_deleted': 0,
      'rating': 0.0,
      'group_id': 0,
      'create_time': now,
      'update_time': now,
    });
    final field = 'localReadingCache.comicWidth.${readingDigest(key)}';
    final prefs = Prefs().prefs;
    await prefs.setInt(field, 76);
    Future<void> run() =>
        sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    await run();
    final clock = HlcClock(nodeId: web.deviceId);
    await web.putPreferenceGroup(
        'group_books',
        {
          'version': 1,
          'names': {web.deviceId: 'Other tablet'},
          'entries': {
            key: ThoughtVersions.initial(
                clock.tick(),
                jsonEncode({
                  'comic': {'width': 86}
                })).toJson()
          }
        },
        clock.current.encode());
    await run();
    Future<PreferenceIssue> getConflict() async =>
        (await sync.pendingPreferences()).singleWhere((i) => i.field == key);
    final issue = await getConflict();
    expect(issue.conflict, isTrue);
    expect(issue.waiting, isFalse);
    expect(issue.options, hasLength(2));
    expect(issue.details[issue.localOptions.single]['comic.width'], 76);
    final selected = issue.details.indexWhere((d) => d['comic.width'] == 86);
    expect(issue.options[selected], contains('Other tablet'));
    await db.update('tb_books', {'is_deleted': 1}, where: 'id=1');
    final removed = await getConflict();
    expect(removed.conflict, isFalse);
    expect(removed.book!.matches.single.isDeleted, isTrue);
    await db.update('tb_books', {'is_deleted': 0}, where: 'id=1');
    expect((await getConflict()).conflict, isTrue);
    await file.writeAsString('new edition');
    await expectLater(issue.resolve(selected), throwsStateError);
    expect(prefs.getInt(field), 76);
    await file.writeAsString(name);
    await issue.resolve(selected);
    expect(prefs.getInt(field), 86);
    expect((await sync.pendingPreferences()).where((i) => i.field == key),
        isEmpty);
    await run();
    expect((await sync.pendingPreferences()).where((i) => i.field == key),
        isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
