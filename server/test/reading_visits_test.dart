import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late AnxCloudApp app;
  late Handler handler;
  late Map<String, String> phone, web, desktop;
  late String key, path;

  Future<Map<String, dynamic>> call(String method, String url,
      Map<String, String> headers, Map<String, dynamic>? body,
      {int status = 200}) async {
    final response = await handler(Request(
        method, Uri.parse('http://localhost$url'),
        headers: headers, body: body == null ? null : jsonEncode(body)));
    final data = await response.readAsString();
    expect(response.statusCode, status, reason: data);
    return jsonDecode(data) as Map<String, dynamic>;
  }

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('anx-reading-visits-');
    app = AnxCloudApp(dataDir: dir.path);
    addTearDown(() async {
      await app.close();
      await dir.delete(recursive: true);
    });
    await app.auth.setMasterPassword('Synthetic-Reading-123!');
    handler = app.buildHandler();
    Future<Map<String, String>> device(String platform) async {
      final token = await app.auth
          .issueDeviceToken(deviceName: platform, platform: platform);
      return {
        'authorization': 'Bearer ${token.token}',
        'content-type': 'application/json',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
      };
    }

    phone = await device('android');
    web = await device('web');
    desktop = await device('windows');
    final response = await handler(Request(
        'POST', Uri.parse('http://localhost/api/books/import'),
        headers: {...web, 'x-filename': 'clock.txt'},
        body: utf8.encode('Chapter 1\nOn the shore.')));
    final data = await response.readAsString();
    expect(response.statusCode, 201, reason: data);
    key = jsonDecode(data)['bookKey'];
    path = '/api/books/${Uri.encodeComponent(key)}';
  });

  Future<Map<String, dynamic>> move(
      Map<String, String> device, int page, String at, String base,
      {bool openOnly = false, int? since}) async {
    final result = await call('POST', '/api/sync/progress', device, {
      'since': since ?? app.db.latestSeq,
      if (openOnly) ...{
        'visitBookKey': key,
        'visitAt': at
      } else ...{
        'bookKey': key,
        'base': base,
        'lastReadPosition': 'page-$page',
        'readingPercentage': page / 100,
        'progressUpdateTimeIso': at,
      },
    });
    expect(result['retry'], isNull);
    return (result['progress'] as List).single;
  }

  test(
      'phone, browser and desktop move backwards across offsets and a legacy row',
      () async {
    final initial = await call('GET', path, phone, null);
    expect(initial['lastReadAtIso'], isNull);
    final first = await move(
        phone, 10, '2026-03-01T14:00:00+08:00', initial['progressHlc']);
    expect(first['progressUpdateTimeIso'], '2026-03-01T06:00:00.000Z');
    expect(first['lastReadAtIso'], first['progressUpdateTimeIso']);
    final version = first['progressHlc'];
    // Model an actual installed 2.1.2 database. Merely fetching it does not
    // rewrite legacy rows or guess the original time zone.
    app.db.db.execute(
        'UPDATE books SET progress_update_time_iso=?, last_read_at_iso=NULL WHERE book_key=?',
        ['2026-03-01T14:00:00', key]);
    final legacy = await call('GET', path, web, null);
    expect(legacy['progressUpdateTimeIso'], '2026-03-01T14:00:00');
    final ambiguous = await call('PATCH', '$path/progress', {
      ...web,
      'x-anx-operation': 'offline-old-row'
    }, {
      'readAt': '2026-03-01T15:00:00Z',
      'lastReadPosition': 'uncertain',
      'readingPercentage': .95,
    });
    expect(ambiguous['progressHlc'], version);
    expect(ambiguous['lastReadPosition'], 'page-10');
    final browser = await call('PATCH', '$path/progress', web, {
      'baseProgressHlc': version,
      'readAt': '2026-03-01T06:01:00Z',
      'lastReadPosition': 'page-20',
      'readingPercentage': .20,
    });
    expect(browser['progressHlc'], isNot(version));
    expect(browser['lastReadPosition'], 'page-20');
    expect(browser['progressUpdateTimeIso'], '2026-03-01T06:01:00.000Z');
    final second = await move(
        desktop, 5, '2026-03-01T01:02:00-05:00', browser['progressHlc']);
    expect(second['progressHlc'], isNot(browser['progressHlc']));
    expect(second['progressUpdateTimeIso'], '2026-03-01T06:02:00.000Z');
    final stale = await call('PATCH', '$path/progress', web, {
      'baseProgressHlc': version,
      'readAt': '2026-03-01T20:01:00Z',
      'lastReadPosition': 'page-99',
      'readingPercentage': .99,
    });
    expect(stale['progressHlc'], second['progressHlc']);
    expect(stale['lastReadPosition'], 'page-5');
    final reader = await call('GET', path, phone, null);
    expect(reader['lastReadPosition'], 'page-5');
    expect(reader['progressHlc'], second['progressHlc']);
    final chosen = await call('PATCH', '$path/progress', web, {
      'resolveProgressHlc': second['progressHlc'],
      'readAt': '2026-03-01T01:00:00Z',
      'lastReadPosition': 'page-2',
      'readingPercentage': .02,
    });
    expect(chosen['lastReadPosition'], 'page-2');
    expect(chosen['progressHlc'], isNot(second['progressHlc']));
  });

  test(
      'opens are independent, idempotent and can never submit a stale position',
      () async {
    final initial = await call('GET', path, web, null);
    final seq = app.db.latestSeq;
    final opened = await call('POST', '$path/opened', web, {
      'readAt': '2026-03-01T14:00:00+08:00',
      'fileSha256': initial['fileSha256'],
    });
    expect(opened['lastReadAtIso'], '2026-03-01T06:00:00.000Z');
    expect(opened.containsKey('progressHlc'), isFalse);
    final current = await call('GET', path, desktop, null);
    expect(current['progressHlc'], initial['progressHlc']);
    expect(current['lastReadPosition'], initial['lastReadPosition']);
    expect(current['progressUpdateTimeIso'], initial['progressUpdateTimeIso']);
    expect(current['totalReadingSeconds'], 0);
    expect(app.db.latestSeq, seq + 1);
    final fromPhone =
        await move(phone, 30, '2026-03-01T06:02:00Z', initial['progressHlc']);
    final received = app.db.latestSeq;
    for (final at in ['2026-03-01T06:00:00Z', '2026-03-01T06:01:00Z']) {
      await call('POST', '$path/opened', web,
          {'readAt': at, 'lastReadPosition': 'wrong'});
    }
    expect(app.db.latestSeq, received);
    final after = await move(
        desktop, 1, '2026-03-01T06:03:00Z', initial['progressHlc'],
        since: seq, openOnly: true);
    expect(after['progressHlc'], fromPhone['progressHlc']);
    expect(after['lastReadPosition'], 'page-30');
    expect(after['progressUpdateTimeIso'], '2026-03-01T06:02:00.000Z');
    expect(after['lastReadAtIso'], '2026-03-01T06:03:00.000Z');
    final list = await call('GET', '/api/books', web, null);
    expect(list['books'].single['lastReadAtIso'], after['lastReadAtIso']);
    final pull =
        await call('GET', '/api/sync/pull?since=$received', phone, null);
    expect(pull['books'].single['lastReadAtIso'], after['lastReadAtIso']);
    await call('POST', '$path/opened', web, {'readAt': '2026-03-01T14:00:00'},
        status: 400);
    await call('POST', '$path/opened', web,
        {'readAt': '2026-03-01T06:10:00Z', 'fileSha256': 'obsolete'},
        status: 404);
    expect(app.db.latestSeq, received + 1);
  });

  test('retrying a visit from a fast clock cannot renew its corrected time',
      () async {
    final future =
        DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String();
    final headers = {...web, 'x-anx-operation': 'offline-fast-open'};
    final body = {'readAt': future};
    final one = await call('POST', '$path/opened', headers, body);
    final seq = app.db.latestSeq;
    final again = await call('POST', '$path/opened', headers, body);
    expect(again['lastReadAtIso'], one['lastReadAtIso']);
    expect(app.db.latestSeq, seq);

    final compact = {'since': seq, 'visitBookKey': key, 'visitAt': future};
    final fromPhone = await call('POST', '/api/sync/progress', phone, compact);
    final afterPhone = app.db.latestSeq;
    final retried = await call('POST', '/api/sync/progress', phone, compact);
    expect(retried['progress'].single['lastReadAtIso'],
        fromPhone['progress'].single['lastReadAtIso']);
    expect(app.db.latestSeq, afterPhone);

    // Reconnect can fall back to a snapshot after a newer device has read.
    // The original, fast activity must not become a fresh open on that path.
    final actual = DateTime.now().toUtc().toIso8601String();
    await call('POST', '$path/opened', desktop, {'readAt': actual});
    final seen = app.db.latestSeq;
    final snapshot = await call('GET', path, phone, null);
    await call('POST', '/api/sync/push', phone, {
      'idempotencyKey': 'full-sync-retry',
      'books': [
        {...snapshot, 'lastReadAtIso': future},
      ],
    });
    final current = await call('GET', path, desktop, null);
    expect(current['lastReadAtIso'], actual);
    expect(app.db.latestSeq, seen);
  });

  test(
      'a cold snapshot visit preserves a newer location and an absolute legacy read',
      () async {
    final initial = await call('GET', path, phone, null);
    final moved = await move(
        phone, 72, '2026-03-01T14:00:00+08:00', initial['progressHlc']);
    app.db.db.execute(
        'UPDATE books SET last_read_at_iso = NULL WHERE book_key = ?', [key]);
    final delayed = await call(
        'POST', '$path/opened', web, {'readAt': '2026-03-01T05:30:00Z'});
    expect(delayed['lastReadAtIso'], '2026-03-01T06:00:00.000Z');
    final reply = await call('POST', '/api/sync/push', desktop, {
      'idempotencyKey': 'offline-open',
      'books': [
        {...initial, 'lastReadAtIso': '2026-03-01T01:03:00-05:00'}
      ],
    });
    final winner = reply['mergedBooks'].single;
    expect(winner['progressHlc'], moved['progressHlc']);
    expect(winner['lastReadPosition'], 'page-72');
    expect(winner['lastReadAtIso'], '2026-03-01T06:03:00.000Z');
    final before = app.db.latestSeq;
    // A replay with a lost receipt never creates another progress version.
    await call('POST', '/api/sync/push', desktop, {
      'idempotencyKey': 'offline-open',
      'books': [
        {...initial, 'lastReadAtIso': '2026-03-01T01:03:00-05:00'}
      ],
    });
    expect(app.db.latestSeq, before);
    final row = await call('GET', path, web, null);
    expect(row['progressUpdateTimeIso'], moved['progressUpdateTimeIso']);
    expect(row['lastReadAtIso'], winner['lastReadAtIso']);
  });

  test(
      'bootstrap does not rewrite a historical library or echo its descriptions',
      () async {
    final original = app.db.getBook(key)!.record.toJson();
    final rows = [
      for (var i = 0; i < 250; i++)
        {
          ...original,
          'bookKey': 'path:archive-$i.epub',
          'fileMd5': null,
          'filePath': 'file/archive-$i.epub',
          'lastReadPosition': 'page-1',
          'readingPercentage': 0.1,
          'description': 'A long description ' * 100,
          'progressUpdateTimeIso':
              i.isEven ? '2025-03-01T04:05:06.000Z' : '2025-03-01T12:05:06.000',
        },
    ];
    final reply = await call('POST', '/api/sync/push', desktop, {
      'idempotencyKey': 'archive',
      'books': rows,
    });
    expect(reply['changedBooks'], 250);
    expect(reply['mergedBooks'], isNull);
    for (final i in [0, 249]) {
      final stored = app.db.getBook('path:archive-$i.epub')!.record;
      expect(stored.lastReadAtIso, isNull);
      expect(stored.progressUpdateTimeIso, rows[i]['progressUpdateTimeIso']);
    }
  });

  test('manual edits, clears and replay return totals for the affected book',
      () async {
    final start = app.db.latestSeq;
    const day = '2026-03-01';
    final added = await call('POST', '$path/reading-time', web, {
      'deltaSeconds': 8,
      'date': day,
      'idempotencyKey': 'read-1',
    });
    expect(added['totalReadingSeconds'], 8);
    final edited = await call('PATCH', '/api/reading-time', web, {
      'bookKey': key,
      'date': day,
      'seconds': 5,
    });
    expect(edited['totalReadingSeconds'], 5);
    final removed = await call('POST', '/api/reading-time/period', web, {
      'bookKey': key,
      'from': day,
      'to': day,
      'expectedSeconds': 5,
    });
    expect(removed['totalReadingSeconds'], 0);
    final restored = await call('POST', '/api/reading-time/period', web, {
      'bookKey': key,
      'seq': removed['seq'],
      'undo': removed['removed'],
    });
    expect(restored['totalReadingSeconds'], 5);
    final events = app.db.replayEventsSince(start);
    expect(events.length, greaterThanOrEqualTo(4));
    for (final item in events.expand((e) => e.changes)) {
      expect(item['type'], 'reading_time.updated');
      expect(item['bookKey'], key);
      expect(item['totalReadingSeconds'], 5);
    }
    final row = await call('GET', path, web, null);
    expect(row['totalReadingSeconds'], 5);
    expect(row['lastReadAtIso'], isNull);
    expect(row['latestSeq'], restored['seq']);
  });

  test(
      'legacy compact writes are normalized and a matching base ignores clock skew',
      () async {
    final initial = await call('GET', path, web, null);
    final legacy =
        await move(phone, 20, '2026-03-01T14:00:00', initial['progressHlc']);
    expect(legacy['progressUpdateTimeIso'], endsWith('Z'));
    final browser = await call('PATCH', '$path/progress', web, {
      'baseProgressHlc': legacy['progressHlc'],
      'readAt': '2026-03-01T06:01:00Z',
      'lastReadPosition': 'page-10',
      'readingPercentage': .10,
    });
    expect(browser['lastReadPosition'], 'page-10');
    expect(browser['progressHlc'], isNot(legacy['progressHlc']));
    final current = await call('GET', path, desktop, null);
    expect(current['progressHlc'], browser['progressHlc']);
    expect(current['lastReadPosition'], 'page-10');
  });
}
