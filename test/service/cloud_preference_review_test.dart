import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/v2/book_preference_review.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'Windows on-demand books apply only verified settings after single and batch downloads',
      () async {
    final (container, meter, _, web) =
        await openCloudShelf(platform: 'windows');
    Prefs().autoSync = false;
    Prefs().syncComicFiles = true;
    final sync = container.read(syncProvider.notifier);
    sync.stopEventStream();
    final db = await DBHelper().database;
    final now = DateTime.now().toUtc().toIso8601String();
    final files = <File>[];
    final keys = <String>[];
    final clock = HlcClock(nodeId: web.deviceId);
    final entries = <String, dynamic>{};
    for (final name in ['a.epub', 'b.cbz', 'c.pdf', 'd.epub', 'absent.cbz']) {
      final file = File(getBasePath('file/$name'));
      files.add(file);
      if (!name.startsWith('absent')) await file.writeAsString(name);
      final digest = md5.convert(utf8.encode(name)).toString();
      keys.add('md5:$digest');
      await db.insert('tb_books', {
        'title': 'Title $name',
        'author': 'Author',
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
        'update_time': now
      });
      final data = name.endsWith('epub')
          ? {
              'epub': {'mode': 'sentence', 'stacked': false}
            }
          : name.endsWith('pdf')
              ? {
                  'pdf': {'viewMode': 'facingPages'}
                }
              : {
                  'comic': {'width': 72, 'mode': 'rtl'}
                };
      entries[keys.last] =
          ThoughtVersions.initial(clock.tick(), jsonEncode(data)).toJson();
    }
    Future<void> run() =>
        sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    await run();
    for (final file in files.take(3)) {
      await file.delete();
    }
    await files[3].writeAsString('A different edition');
    final orphan = '${keys.first.substring(0, 12)}${'f' * 24}';
    entries[orphan] = entries[keys.first];
    await web.putPreferenceGroup(
        'group_books',
        {
          'version': 1,
          'names': {web.deviceId: 'Tablet'},
          'entries': entries,
        },
        clock.current.encode());
    meter.reset();
    await run();
    Future<List<PreferenceIssue>> reviews() async =>
        (await container.read(preferenceIssuesProvider.future))
            .where((issue) => issue.group == PreferenceGroup.books)
            .toList();
    final initial = await reviews();
    expect(initial, hasLength(6));
    expect(initial.where((i) => i.waiting), hasLength(3));
    expect(initial.any((i) => i.conflict), isFalse);
    PreferenceIssue find(String key) =>
        initial.singleWhere((i) => i.field == key);
    expect(find(keys[0]).book!.matches.single.title, 'Title a.epub');
    expect(find(keys[1]).details.single['comic.width'], 72);
    expect(find(keys[3]).book!.reason, BookReviewReason.unverified);
    expect(find(keys[4]).book!.reason, BookReviewReason.unavailable);
    expect(find(orphan).book!.reason, BookReviewReason.unmatched);
    expect(files.take(3).any((f) => f.existsSync()), isFalse);
    final prefs = Prefs().prefs;
    String epub(int i) => 'localEpubTranslation.${readingDigest(keys[i])}';
    final comic = 'localReadingCache.comicWidth.${readingDigest(keys[1])}';
    expect(prefs.containsKey(epub(0)), isFalse);
    expect(prefs.containsKey(epub(3)), isFalse);
    meter.reset();
    expect(await sync.downloadBook(await bookDao.selectBookById(1)), isTrue);
    expect(jsonDecode(prefs.getString(epub(0))!)['mode'], 'sentence');
    expect(prefs.containsKey(comic), isFalse);
    expect((await reviews()).where((i) => i.waiting), hasLength(2));
    expect(meter.requests.where((r) => r.contains('/preferences/')), isEmpty);
    Prefs().syncComicFiles = false;
    expect(await sync.downloadBook(await bookDao.selectBookById(2)), isFalse);
    expect(await files[1].exists(), isFalse);
    Prefs().syncComicFiles = true;
    await sync.downloadMultipleBooks([2, 3]);
    expect(prefs.getInt(comic), 72);
    expect(jsonDecode(prefs.getString('pdfBookConfigs')!)['3']['viewMode'],
        'facingPages');
    expect((await reviews()).where((i) => i.waiting), isEmpty);
    expect(prefs.containsKey(epub(3)), isFalse);
    expect(meter.requests.where((r) => r.contains('/preferences/')), isEmpty);
    await run();
    expect((await reviews()).where((i) => i.conflict), isEmpty);
    // Duplicate rows and the recycle bin never authorize a choice.
    await db.insert(
        'tb_books',
        (await bookDao.selectBookById(4))
            .copyWith(title: 'Other copy', filePath: 'file/another.epub')
            .toMap());
    await db.update('tb_books', {'is_deleted': 1}, where: 'id=5');
    container.invalidate(preferenceIssuesProvider);
    final updated = await reviews();
    expect(updated.singleWhere((i) => i.field == keys[3]).book!.reason,
        BookReviewReason.duplicate);
    expect(updated.singleWhere((i) => i.field == keys[3]).book!.matches,
        hasLength(2));
    expect(updated.singleWhere((i) => i.field == keys[4]).book!.reason,
        BookReviewReason.deleted);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
