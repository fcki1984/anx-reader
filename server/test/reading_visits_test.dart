import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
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

  test('reading writes only apply to the opened edition, even on retries',
      () async {
    final initial = await call('GET', path, phone, null);
    final sha = initial['fileSha256'] as String;
    final progress = {
      'lastReadPosition': 'page-24',
      'readingPercentage': .24,
      'baseProgressHlc': initial['progressHlc'],
    };
    final time = {
      'date': '2026-03-01',
      'deltaSeconds': 8,
      'idempotencyKey': 'read-24',
    };
    final before = app.db.latestSeq;
    for (final invalid in ['0' * 64, '', 123, null]) {
      for (final (method, endpoint, payload) in [
        ('PATCH', 'progress', progress),
        ('POST', 'reading-time', time),
      ]) {
        final rejected = await call(method, '$path/$endpoint', phone,
            {...payload, 'fileSha256': invalid},
            status: 409);
        expect(rejected['error'], 'book_changed');
      }
    }
    expect(app.db.latestSeq, before);
    expect(app.db.replayEventsSince(before), isEmpty);
    expect(await call('GET', path, web, null), initial);
    // A rejected request must not consume the idempotency key.
    final moved = await call(
        'PATCH', '$path/progress', phone, {...progress, 'fileSha256': sha});
    expect(moved['lastReadPosition'], 'page-24');
    final added = await call(
        'POST', '$path/reading-time', desktop, {...time, 'fileSha256': sha});
    expect(added['totalReadingSeconds'], 8);
    final retry = await call(
        'POST', '$path/reading-time', desktop, {...time, 'fileSha256': sha});
    expect(retry['totalReadingSeconds'], 8);
    final seq = app.db.latestSeq;
    // A stale progress base, an already applied position and a saved time
    // receipt must never hide an edition conflict.
    await call(
        'PATCH', '$path/progress', phone, {...progress, 'fileSha256': 'other'},
        status: 409);
    await call(
        'POST', '$path/reading-time', desktop, {...time, 'fileSha256': 'other'},
        status: 409);
    expect(app.db.latestSeq, seq);
  });

  test('live and replayed progress identify the edition at commit time',
      () async {
    final sha = app.db.getBook(key)!.fileSha256!;
    final before = app.db.latestSeq;
    final live = app.eventBus
        .subscribe(currentSeq: before)
        .map(utf8.decode)
        .firstWhere((frame) => frame.contains('event: sync'));
    // Even an older writer can notify edition-aware readers.
    final moved = await call('PATCH', '$path/progress', web, {
      'lastReadPosition': 'page-10',
      'readingPercentage': .1,
    });
    final frame = await live.timeout(const Duration(seconds: 3));
    expect(frame, contains('"type":"book.progress"'));
    expect(frame, contains('"fileSha256":"$sha"'));
    app.db.db.execute(
        'UPDATE books SET file_sha256=? WHERE book_key=?', ['0' * 64, key]);
    final replay = app.db.replayEventsSince(before).single;
    expect(replay.seq, moved['serverSeq']);
    expect(replay.changes.single['fileSha256'], sha);
  });

  test('a missing book conflicts only with edition-aware clients', () async {
    final sha = app.db.getBook(key)!.fileSha256!;
    final seq = app.db.latestSeq;
    for (final (method, endpoint, payload) in [
      ('PATCH', 'progress', {'lastReadPosition': 'p', 'readingPercentage': .2}),
      ('POST', 'reading-time', {'deltaSeconds': 8}),
      ('POST', 'notes', {'type': 'bookmark', 'cfi': 'page-1'}),
    ]) {
      final url = '/api/books/missing/$endpoint';
      for (final old in [payload, <String, dynamic>{}]) {
        await call(method, url, web, old, status: 404);
      }
      final rejected = await call(
          method, url, phone, {...payload, 'fileSha256': sha},
          status: 409);
      expect(rejected['error'],
          endpoint == 'notes' ? 'note_changed' : 'book_changed');
    }
    expect(app.db.latestSeq, seq);
  });

  test(
      'replacement or deletion during the request is checked in the write transaction',
      () async {
    final original = await call('GET', path, desktop, null);
    final sha = original['fileSha256'] as String;
    for (final deleted in [false, true]) {
      for (final (method, endpoint, payload) in [
        (
          'PATCH',
          'progress',
          {
            'lastReadPosition': 'late-page',
            'readingPercentage': .24,
            'resolveProgressHlc': original['progressHlc'],
          }
        ),
        (
          'POST',
          'reading-time',
          {
            'deltaSeconds': 7,
            'date': '2026-03-01',
            'idempotencyKey': 'late-visit',
          }
        ),
      ]) {
        final received = Completer<void>();
        final input = StreamController<List<int>>(onListen: received.complete);
        final pending = handler(Request(
            method, Uri.parse('http://localhost$path/$endpoint'),
            headers: phone, body: input.stream));
        await received.future.timeout(const Duration(seconds: 3));
        await app.db.writeTxn(() {
          app.db.db.execute(
              'UPDATE books SET file_sha256=?, is_deleted=? WHERE book_key=?',
              [deleted ? sha : '0' * 64, deleted ? 1 : 0, key]);
        });
        final seq = app.db.latestSeq;
        input.add(utf8.encode(jsonEncode({...payload, 'fileSha256': sha})));
        await input.close();
        final result = await pending;
        expect(result.statusCode, 409);
        expect(
            jsonDecode(await result.readAsString())['error'], 'book_changed');
        expect(app.db.latestSeq, seq);
        expect(
            app.db.db.select(
                "SELECT 1 FROM push_idempotency WHERE idempotency_key='late-visit'"),
            isEmpty);
        await app.db.writeTxn(() {
          app.db.db.execute(
              'UPDATE books SET file_sha256=?, is_deleted=0 WHERE book_key=?',
              [sha, key]);
        });
        expect(await call('GET', path, web, null), original);
      }
    }
  });

  test(
      'marks, bookmarks and thoughts check the edition before writes and receipts',
      () async {
    final sha = app.db.getBook(key)!.fileSha256!;
    const other = 'other-file';
    for (final type in ['highlight', 'underline', 'bookmark', 'thought']) {
      final operation = {...phone, 'x-anx-operation': 'create-edition-$type'};
      final mark = {
        'type': type,
        'cfi': 'anchor-$type',
        'chapter': 'Chapter one',
        'content': 'sample',
        if (type != 'bookmark') 'readerNote': 'first',
      };
      final before = app.db.latestSeq;
      await call(
          'POST', '$path/notes', operation, {...mark, 'fileSha256': other},
          status: 409);
      expect(app.db.latestSeq, before);
      final saved = await call(
          'POST', '$path/notes', operation, {...mark, 'fileSha256': sha},
          status: 201);
      final uri = '/api/notes/${Uri.encodeComponent(saved['noteKey'])}';
      final edit = {
        ...desktop,
        'x-anx-operation': 'update-edition-$type',
        'x-anx-base-seq': '${saved['serverSeq']}',
      };
      final patch = {'color': '009966'};
      // Simulate replacing the book while keeping the note's own revision.
      app.db.db.execute(
          'UPDATE books SET file_sha256=? WHERE book_key=?', ['0' * 64, key]);
      await call('POST', '$path/notes', operation, {...mark, 'fileSha256': sha},
          status: 409);
      await call('PUT', uri, edit, {...patch, 'fileSha256': sha}, status: 409);
      expect(app.db.latestSeq, saved['serverSeq']);
      expect(app.db.getNote(saved['noteKey'])!.toApiJson(), saved);
      app.db.db.execute(
          'UPDATE books SET file_sha256=? WHERE book_key=?', [sha, key]);
      final changed =
          await call('PUT', uri, edit, {...patch, 'fileSha256': sha});
      expect(changed['color'], '009966');
      expect(changed['serverSeq'], greaterThan(saved['serverSeq']));
      expect(
          await call('PUT', uri, edit, {...patch, 'fileSha256': sha}), changed);
      app.db.db
          .execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [key]);
      await call('PUT', uri, edit, {...patch, 'fileSha256': sha}, status: 409);
      expect(app.db.latestSeq, changed['serverSeq']);
      app.db.db
          .execute('UPDATE books SET is_deleted=0 WHERE book_key=?', [key]);
    }
    expect(app.db.listNotes(bookKey: key), hasLength(4));
  });

  test('an inline AI reply belongs to the edition of the submitted thought',
      () async {
    final sha = app.db.getBook(key)!.fileSha256!;
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mock.close(force: true));
    var calls = 0;
    mock.listen((request) async {
      await request.drain<void>();
      if (++calls == 1) {
        await app.db.writeTxn(() {
          app.db.db.execute('UPDATE books SET file_sha256=? WHERE book_key=?',
              ['0' * 64, key]);
        });
      }
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write(
          'data: {"choices":[{"delta":{"content":"mock answer"}}]}\n\ndata: [DONE]\n\n');
      await request.response.close();
    });
    await call('PUT', '/api/services/config', phone, {
      'ai': {
        'activeProviderId': 'local',
        'providers': [
          {
            'id': 'local',
            'name': 'Mock',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
            'model': 'sample',
          }
        ],
      },
    });
    const operation = 'thought-visit-01';
    const text = '@AI why?';
    await call(
        'POST',
        '$path/notes',
        {...phone, 'x-anx-operation': operation},
        {
          'cfi': 'anchor',
          'type': 'thought',
          'content': 'sample',
          'readerNote': text,
          'fileSha256': sha,
        },
        status: 201);
    final question = {
      'thought': {'operationId': operation, 'cfi': 'anchor'},
      'scope': 'thought',
      'bookKey': key,
      'fileSha256': sha,
      'messages': [
        {'role': 'user', 'content': text}
      ],
    };
    const route = '/api/ai/chat/stream';
    await call('POST', route, phone, {...question, 'fileSha256': 'obsolete'},
        status: 409);
    expect(calls, 0);
    Future<String> reply() async {
      final response = await handler(Request(
          'POST', Uri.parse('http://localhost$route'),
          headers: phone, body: jsonEncode(question)));
      expect(response.statusCode, 200);
      return response.readAsString();
    }

    final seq = app.db.latestSeq;
    expect(await reply(), contains('event: error'));
    expect(app.db.latestSeq, seq);
    expect(app.db.listNotes(bookKey: key).single.record.readerNote, text);
    app.db.db
        .execute('UPDATE books SET file_sha256=? WHERE book_key=?', [sha, key]);
    expect(await reply(), contains('event: done'));
    expect(calls, 2);
    expect(
        app.db
            .listNotes(bookKey: key)
            .singleWhere((r) => r.record.isAiThought)
            .record
            .readerNote,
        'mock answer');
  });

  test('large multi-device durations stay exact through edits, statistics, clear and undo',
      () async {
    const day = '2026-03-01';
    const large = 4294967301;
    for (final invalid in [0, -1, 0.5, '30', 9007199254740992]) {
      await call('POST', '$path/reading-time', web,
          {'deltaSeconds': invalid, 'date': day}, status: 400);
    }
    await call('PATCH', '/api/reading-time', web,
        {'bookKey': key, 'date': day, 'seconds': 9007199254740992},
        status: 400);
    for (final device in [phone, desktop]) {
      await call('POST', '$path/reading-time', device,
          {'deltaSeconds': 86401, 'date': day});
    }
    final edited = await call('PATCH', '/api/reading-time', web, {
      'bookKey': key,
      'date': day,
      'seconds': large,
      'observedSeq': app.db.latestSeq,
    });
    expect(edited['seconds'], large);
    expect(edited['totalReadingSeconds'], large);
    final removed = await call('POST', '/api/reading-time/period', web, {
      'bookKey': key,
      'from': day,
      'to': day,
      'expectedSeconds': large,
    });
    expect(removed['removed'], {day: large});
    await call('POST', '$path/reading-time', phone,
        {'deltaSeconds': 7, 'date': day});
    for (var attempt = 0; attempt < 2; attempt++) {
      final restored = await call('POST', '/api/reading-time/period', web, {
        'bookKey': key,
        'seq': removed['seq'],
        'undo': removed['removed'],
      });
      expect(restored['totalReadingSeconds'], large + 7);
    }
    final stats = await call('GET', '/api/statistics', web, null);
    expect(stats['totalSeconds'], large + 7);
    expect(stats['byDate'][day], large + 7);
    expect(stats['byBook'][key], large + 7);
    expect(stats['entries'].single['seconds'], large + 7);
    final row = await call('GET', path, web, null);
    expect(row['totalReadingSeconds'], large + 7);

    final temp = Directory.systemTemp.createTempSync('anx-time-restore-');
    addTearDown(() => temp.delete(recursive: true));
    final snapshot = '${temp.path}/snapshot';
    final target = '${temp.path}/restored';
    await LibraryBackup.create(app.db, snapshot);
    await LibraryBackup.restore(snapshot, target);
    final restored = AnxCloudApp(dataDir: target);
    addTearDown(restored.close);
    expect(restored.db.generation, isNot(app.db.generation));
    expect(restored.db.bookReadingTotals({key})[key], large + 7);
    expect(restored.db.getReadingStatistics()['byDate'][day], large + 7);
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
