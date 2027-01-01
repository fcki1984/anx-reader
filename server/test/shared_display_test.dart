import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';
import 'fixtures/shelf_fixture.dart' show comic;
import 'pdf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server;
  late Uri base;
  late Map<String, String> headers;
  const browserPassword = 'temporary preference fixture';
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('display-test-');
    app = AnxCloudApp(dataDir: dir.path);
    server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${server.port}/api/');
    if (Platform.environment['ANX_PREFERENCE_BROWSER'] == '1') {
      await app.auth.setMasterPassword(browserPassword);
    }
    final web =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    headers = {
      'authorization': 'Bearer ${web.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  });
  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  Future<dynamic> read(String path) async {
    final res = await http.get(base.resolve(path), headers: headers);
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(res.body);
  }

  Future<void> put(String group, Map data) async {
    final res = await http.put(base.resolve('sync/preferences/$group'),
        headers: headers, body: jsonEncode({'payload': data}));
    expect(res.statusCode, 200, reason: res.body);
  }

  Future<void> patch(String group, Map data, {int status = 200}) async {
    final res = await http.patch(base.resolve('preferences/$group'),
        headers: headers, body: jsonEncode(data));
    expect(res.statusCode, status, reason: res.body);
  }

  Future<void> resolveVersion(String path, Map choice, int status,
      {String? revision}) async {
    final res = await http.post(base.resolve(path),
        headers: {
          ...headers,
          if (revision != null) 'x-anx-item-revision': revision,
        },
        body: jsonEncode(choice));
    expect(res.statusCode, status, reason: res.body);
  }

  test('interface font is portable and independent of the reading font', () async {
    Future<Map> current(String group) async =>
        (await read('preferences/values/$group'))['values'] as Map;
    final reading = await current('reading');
    const font = 'anxFont_431a23c09480';
    await patch('appearance', {'interfaceFont': font});
    await patch('appearance', {'themeMode': 'dark'});
    for (final value in ['book', 'font.ttf', '/private/path', 'anxFont_bad', true]) {
      await patch('appearance', {'interfaceFont': value}, status: 400);
    }
    expect((await current('appearance'))['interfaceFont'], font);
    await patch('appearance', {'interfaceFont': 'system'});
    expect((await current('appearance'))['interfaceFont'], 'system');
    expect((await current('appearance'))['themeMode'], 'dark');
    expect(await current('reading'), reading);
  });

  test('web reader appearance, width and safe CSS switches round trip as individual fields', () async {
    Future<Map> values(String group) async =>
        (await read('preferences/values/$group'))['values'] as Map;
    await patch('appearance', {'themeMode': 'dark', 'reduceMotion': true});
    await patch('appearance', {'showActionLabels': false});
    await patch('shelf', {'bookCoverWidth': 190});
    await patch('reading', {'customCSS': 'p {color: red}', 'customCSSEnabled': true});
    for (final width in [79, 81, 270, '200', true]) {
      await patch('shelf', {'bookCoverWidth': width}, status: 400);
    }
    await patch('appearance', {'reduceMotion': 'true'}, status: 400);
    await patch('appearance', {'showActionLabels': 0}, status: 400);
    await patch('reading', {'customCSSEnabled': 1}, status: 400);
    await patch('reading', {
      'customCSSEnabled': false,
      'customCSS': 'p{background:url(https://image.invalid)}'
    }, status: 400);
    expect(await values('appearance'), {
      'themeMode': 'dark', 'reduceMotion': true, 'showActionLabels': false,
    });
    expect((await values('shelf'))['bookCoverWidth'], 190);
    expect((await values('reading'))['customCSSEnabled'], true);
    await patch('reading', {'customCSSEnabled': false});
    expect((await values('reading'))['customCSS'], 'p {color: red}');
    expect((await values('reading'))['customCSSEnabled'], false);
  });

  test('two browsers merge disjoint typography edits and reject a stale value', () async {
    const initial = '{"fontSize":1.5,"lineHeight":1.8,"wordSpacing":0}';
    const originalInfo = '{"header":{"left":"chapterTitle","right":"time"}}';
    await patch('reading', {'readStyle': initial, 'readingInfo': originalInfo});
    Future<Map> live(String field) async => jsonDecode(
        (await read('preferences/values/reading'))['values'][field]) as Map;
    final base = {'readStyle': initial, 'readingInfo': originalInfo};
    await patch('reading', {
      '_readingBase': base,
      'readStyle': '{"fontSize":2,"lineHeight":1.8,"wordSpacing":0}',
      'readingInfo': '{"header":{"left":"none","right":"time"}}',
    });
    await patch('reading', {
      '_readingBase': base,
      'readStyle': '{"fontSize":1.5,"lineHeight":2.2,"wordSpacing":0}',
      'readingInfo': '{"header":{"left":"chapterTitle","right":"battery"}}',
    });
    expect(await live('readStyle'), {'fontSize': 2, 'lineHeight': 2.2, 'wordSpacing': 0});
    expect((await live('readingInfo'))['header'], {'left': 'none', 'right': 'battery'});
    await patch('reading', {
      '_readingBase': {'readStyle': initial},
      'readStyle': '{"fontSize":1.25,"lineHeight":1.8,"wordSpacing":0}',
    }, status: 409);
    expect((await live('readStyle'))['fontSize'], 2);
    await patch('reading', {
      '_readingBase': {'customCSS': null}, 'customCSS': 'p {color: teal}',
    }, status: 400);
    await patch('reading', {
      '_readingBase': {'readStyle': '{"apiKey":"bad"}'}, 'readStyle': initial,
    }, status: 400);
  });

  test('web home category is optional and survives a native shelf edit', () async {
    Future<Map> current() async =>
        (await read('preferences/values/shelf'))['values'] as Map;
    expect(await current(), isNot(contains('webShelfHome')));
    for (final home in ['book', 'all', 'comic']) {
      await patch('shelf', {'webShelfHome': home});
      expect((await current())['webShelfHome'], home);
    }
    await patch('shelf', {'webShelfHome': 'notes'}, status: 400);
    await patch('shelf', {'webShelfGridDescription': true});
    await patch('shelf', {'webShelfGridDescription': 'true'}, status: 400);
    await put('group_shelf', {
      'version': 1,
      'entries': {
        'bookshelfListView': ThoughtVersions.initial(
            const HlcTimestamp(wallTimeMs: 111, counter: 1, nodeId: 'native'), 'true').toJson(),
      }
    });
    expect(await current(), {'webShelfHome': 'comic', 'webShelfGridDescription': true, 'bookshelfListView': true});
  });

  test('review a safe preference, reject a stale choice and a forged value',
      () async {
    Map snapshot(String source, String? value) => {
          'entries': {
            'sortField': ThoughtVersions.initial(
                    app.db.nextServerHlc(nodeId: source),
                    value == null ? null : jsonEncode(value))
                .toJson(),
          },
        };
    final old = snapshot('phone', 'title');
    await put('group_shelf', old);
    await put('group_shelf', snapshot('windows', 'author'));
    const path = 'preferences/shelf/conflicts';
    final first = (await read(path))['items'].single;
    expect(first['choices'].map((c) => c['value']),
        unorderedEquals(['title', 'author']));
    expect(first.toString(), isNot(contains('phone')));
    Map<String, dynamic> choose(dynamic item, Object? value) => {
          'field': item['field'],
          'revision': item['revision'],
          'index':
              (item['choices'] as List).indexWhere((c) => c['value'] == value),
        };
    await resolveVersion(
        path, {...choose(first, 'author'), 'value': 'title'}, 400);
    await put('group_shelf', snapshot('tablet', 'progress'));
    await resolveVersion(path, choose(first, 'title'), 409);
    final second = (await read(path))['items'].single;
    expect(second['choices'], hasLength(3));
    await resolveVersion(path, choose(second, 'author'), 200);
    await resolveVersion(path, choose(second, 'author'), 409);
    await put('group_shelf', old);
    expect((await read(path))['items'], isEmpty);
    expect((await read('preferences/values/shelf'))['values']['sortField'],
        'author');
    await put('group_shelf', snapshot('tablet2', null));
    final reset = (await read(path))['items'].single;
    await resolveVersion(path, choose(reset, null), 200);
    expect((await read('preferences/values/shelf'))['values'], isEmpty);
  });

  test(
      'conflict review cannot reveal grants, services, unsafe CSS or credentials',
      () async {
    for (final (source, toggle) in [('one', true), ('two', false)]) {
      final stamp = app.db.nextServerHlc(nodeId: source);
      Map register(Object value) =>
          ThoughtVersions.initial(stamp, jsonEncode(value)).toJson();
      await put('group_translation', {
        'entries': {
          'translateService': register(toggle ? 'deepl' : 'ai'),
          'apiKey': register('private-$source'),
          'translateTo': register(toggle ? 'fr' : 'en'),
        }
      });
      await put('group_reading', {
        'entries': {
          'enableJsForEpub': register(toggle),
          'customCSS': register(
              toggle ? 'url(https://example.invalid/a)' : 'p{color:red}'),
        }
      });
    }
    final review = await read('preferences/translation/conflicts');
    expect(review['items'].single['field'], 'translateTo');
    expect(jsonEncode(review), isNot(contains('private-')));
    expect((await read('preferences/reading/conflicts'))['items'], isEmpty);
    await resolveVersion('preferences/translation/conflicts',
        {'field': 'translateService', 'index': 0, 'revision': 'fake'}, 409);
  });

  test('chapter and replacement rules allow reviewed resolution', () async {
    for (final kind in ['chapters', 'replacements']) {
      String version(String label) => ReadingRecord.fromWeb(
          kind,
          'synthetic',
          jsonEncode(kind == 'chapters'
              ? {
                  'id': 'synthetic',
                  'name': label,
                  'pattern': label,
                  'samples': <String>[],
                  'caseSensitive': false,
                  'multiLine': true,
                  'isBuiltin': false
                }
              : {
                  'find': label,
                  'replacement': 'correct',
                  'book': null,
                  'regex': false,
                  'translation': false
                }));
      final both = ThoughtVersions.initial(
              app.db.nextServerHlc(nodeId: 'phone'), version('one'))
          .merge(ThoughtVersions.initial(
              app.db.nextServerHlc(nodeId: 'pc'), version('two')));
      await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
          kind: kind,
          incomingRecords: {'synthetic': both.toJson()},
          sourceDevice: 'pc'));
      final item = (await read('reading-data/$kind'))['items'].single;
      final options = item['conflictVersions'] as List;
      expect(options, hasLength(2));
      final selected = options.last;
      final path = 'reading-data/$kind/synthetic/resolve';
      await resolveVersion(path, {'stamp': selected['stamp']}, 409,
          revision: 'stale');
      await resolveVersion(path, {'stamp': selected['stamp']}, 200,
          revision: item['revision']);
      final resolved = (await read('reading-data/$kind'))['items'].single;
      expect(resolved['data'], selected['data']);
      expect(resolved['hasConflict'], isFalse);
    }
    await resolveVersion(
        'reading-data/corrections/synthetic/resolve', {'stamp': 'invalid'}, 404);
  });

  test('long model and translation instructions survive native and web readback',
      () async {
    final prompt = '说明' * 18000 + '末字';
    for (final (group, field) in [
      ('ai', 'aiCustomSystemPrompt'),
      ('translation', 'translationRequirements'),
    ]) {
      await patch(group, {field: prompt});
      expect((await read('preferences/values/$group'))['values'][field], prompt);
      final entries = (await read('sync/preferences/group_$group'))['payload']['entries'];
      expect(ThoughtVersions.fromJson(entries[field]).visible, jsonEncode(prompt));
    }
  });

  for (final kind in ['roles', 'skills']) {
    test('$kind long versions preserve the native batch, replay and offline edits',
        () async {
      const id = 'changed';
      const other = 'still_short';
      final brief = {'name': '常规', 'body': '完整的短指令'};
      final long = {'name': '名' * 90 + '末', 'body': '文' * 20000 + '尾'};
      final old = ThoughtVersions.initial(
          app.db.nextServerHlc(nodeId: 'native'), jsonEncode(brief));
      final another = ThoughtVersions.initial(app.db.nextServerHlc(nodeId: 'native'),
          jsonEncode({'name': '可读', 'body': '短内容'}));
      Future<http.Response> upload(ThoughtVersions change) =>
          http.put(base.resolve('sync/reading-data/$kind'), headers: headers,
              body: jsonEncode({'records': {id: change.toJson(), other: another.toJson()}}));
      expect((await upload(old)).statusCode, 200);
      Future<Map> item() async => (await read('reading-data/$kind'))['items']
          .singleWhere((v) => v['id'] == id);
      Future<Map> native({bool capable = false}) async {
        final arg = capable ? '?longCatalog=1' : '';
        final bundle = await read('sync/reading-data/$kind$arg');
        expect(bundle['version'], 1);
        expect(bundle['kind'], kind);
        final records = bundle['records'] as Map;
        for (final entry in records.entries) {
          for (final raw in ThoughtVersions.fromJson(entry.value).heads.values) {
            ReadingRecord.validate(kind, entry.key, raw, longCatalog: capable);
          }
        }
        return records;
      }
      expect(await native(), hasLength(2));
      final revision = (await item())['revision'];
      final saved = await http.put(base.resolve('reading-data/$kind/$id'),
          headers: {...headers, 'x-anx-item-revision': revision},
          body: jsonEncode({'data': long}));
      expect(saved.statusCode, 200, reason: saved.body);
      expect((await item())['data'], long);
      final current = ThoughtVersions.fromJson((await native(capable: true))[id]);
      expect(jsonDecode(current.visible!), long);
      expect(() => ReadingRecord.validate(kind, id, current.visible), throwsFormatException);
      expect((await native()).keys, [other]);
      final seq = app.db.latestSeq;
      expect((await upload(old)).statusCode, 200);
      expect(app.db.latestSeq, seq);
      final stale = current.write(app.db.nextServerHlc(nodeId: 'native'), null);
      expect((await upload(stale)).statusCode, 400);
      expect((await item())['data'], long);
      final offline = old.write(app.db.nextServerHlc(nodeId: 'native'),
          kind == 'roles' ? null : jsonEncode(brief));
      expect((await upload(offline)).statusCode, 200);
      final pending = await item();
      expect(pending['hasConflict'], isTrue);
      expect((await native()).keys, [other]);
      final choices = (pending['conflictVersions'] as List);
      expect(choices, hasLength(2));
      final chosen = choices.singleWhere((v) => v['data']?['name'] == long['name']);
      expect(chosen['data'], long);
      await resolveVersion('reading-data/$kind/$id/resolve', {'stamp': chosen['stamp']},
          200, revision: pending['revision']);
      expect((await item())['data'], long);
      final restore = await http.put(base.resolve('reading-data/$kind/$id'),
          headers: {...headers, 'x-anx-item-revision': (await item())['revision']},
          body: jsonEncode({'data': brief}));
      expect(restore.statusCode, 200);
      expect(ThoughtVersions.fromJson((await native())[id]).visible, jsonEncode(brief));
    });
  }

  const personal = {
    'roles': 'role_a',
    'skills': 'skill_a',
    'memories': '1735689600000000',
  };
  Future<ThoughtVersions> conflict(String kind, String id) async {
    String version(String version) => ReadingRecord.fromWeb(
        kind,
        id,
        jsonEncode(kind == 'memories'
            ? {'text': '阅读偏好$version', 'tags': ['专注']}
            : {'name': '合成$version', 'body': '内容$version'}));
    final both = ThoughtVersions.initial(
            app.db.nextServerHlc(nodeId: 'phone'), version('甲'))
        .merge(ThoughtVersions.initial(app.db.nextServerHlc(nodeId: 'pc'),
            kind == 'memories' ? null : version('乙')));
    await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
        kind: kind, incomingRecords: {id: both.toJson()}, sourceDevice: 'pc'));
    return both;
  }

  for (final entry in personal.entries) {
    final kind = entry.key, id = entry.value;
    test('$kind resolution only accepts a reviewed version, even after replay',
        () async {
      final both = await conflict(kind, id);
      Future<dynamic> item() async => (await read('reading-data/$kind'))['items']
          .singleWhere((item) => item['id'] == id);
      final initial = await item();
      final options = initial['conflictVersions'] as List;
      expect(options, hasLength(2));
      final path = 'reading-data/$kind/$id/resolve';
      final chosen = options.singleWhere((o) => kind == 'memories'
          ? o['data'] == null
          : o['data']['name'] == '合成甲');
      final choose = {'stamp': chosen['stamp']};
      await resolveVersion(path, choose, 409);
      await resolveVersion(path, choose, 409, revision: 'stale');
      await resolveVersion(path, {'stamp': 'forged'}, 409,
          revision: initial['revision']);
      if (kind != 'memories') {
        final duplicate = ThoughtVersions.initial(app.db.nextServerHlc(nodeId: 'pc'),
            jsonEncode({'name': '合成乙', 'body': '另一项'}));
        await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
            kind: kind, incomingRecords: {'other': duplicate.toJson()},
            sourceDevice: 'pc'));
        final taken = options.singleWhere((o) => o['data']['name'] == '合成乙');
        await resolveVersion(path, {'stamp': taken['stamp']}, 409,
            revision: initial['revision']);
      }
      expect((await item())['revision'], initial['revision']);
      await resolveVersion(path, choose, 200, revision: initial['revision']);
      await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
          kind: kind, incomingRecords: {id: both.toJson()}, sourceDevice: 'pc'));
      await resolveVersion(path, choose, 409, revision: initial['revision']);
      if (kind == 'memories') {
        expect((await read('reading-data/$kind'))['items'], isEmpty);
      } else {
        final current = await item();
        expect(current['data'], chosen['data']);
        expect(current['hasConflict'], isFalse);
      }
    });
  }

  if (Platform.environment['ANX_PREFERENCE_BROWSER'] == '1') {
    test('comic timer in a fresh browser uses the actual cloud library', () async {
      final result = await Process.run('node', ['../scripts/cloud_browser_comic_preferences.mjs'],
          environment: {'ANX_SYNTHETIC_PORT': '${server.port}', 'ANX_SYNTHETIC_PASSWORD': browserPassword});
      print(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final defaults = await read('preferences/values/comicPdf');
      expect(defaults['values']['comicAutoFlipSeconds'], 15);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('web home, explicit category, other browsers and returning from a book', () async {
      final result = await Process.run('node', ['../scripts/cloud_browser_shelf_home.mjs'],
          environment: {'ANX_SYNTHETIC_PORT': '${server.port}', 'ANX_SYNTHETIC_PASSWORD': browserPassword});
      print(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect((await read('preferences/values/shelf'))['values']['webShelfHome'], 'book');
      expect((await read('books'))['books'], hasLength(3));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('browser settings and book preference conflict review', () async {
      final imported = await http.post(base.resolve('books/import'),
          headers: {...headers, 'x-filename': 'sample.pdf'}, body: pdfFixture());
      expect(imported.statusCode, 201);
      final key = jsonDecode(imported.body)['bookKey'] as String;
      for (final (source, first) in [('one', true), ('two', false)]) {
        final stamp = app.db.nextServerHlc(nodeId: source);
        Map register(Object value) =>
            ThoughtVersions.initial(stamp, jsonEncode(value)).toJson();
        await put('group_shelf', {'entries': {'sortField': register(first ? 'title' : 'author')}});
        await put('group_notes', {'entries': {'showThoughtCounts': register(first)}});
        await put('group_books', {'entries': {key: register({'pdf': {'rotationQuarterTurns': first ? 1 : 2}})}});
        await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
          kind: 'replacements', incomingRecords: {'demo': register({
            'find': first ? 'alpha' : 'beta', 'replacement': 'correct',
            'book': null, 'regex': false, 'translation': false,
          })}, sourceDevice: source));
      }
      for (final entry in personal.entries) {
        await conflict(entry.key, entry.value);
      }
      final result = await Process.run('node', ['../scripts/cloud_browser_preference_conflicts.mjs'],
          environment: {'ANX_SYNTHETIC_PORT': '${server.port}', 'ANX_SYNTHETIC_PASSWORD': browserPassword,
            'ANX_SYNTHETIC_BOOK': key});
      print(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect((await read('preferences/values/shelf'))['values']['sortField'], 'author');
      expect((await read('preferences/values/notes'))['values']['showThoughtCounts'], true);
      expect((await read('reading-data/replacements'))['items'].single['data']['find'], 'beta');
      expect((await read('reading-data/skills'))['items'].single['data']['name'], '合成甲');
      expect((await read('reading-data/roles'))['items'].single['data']['name'], '合成乙');
      expect((await read('reading-data/memories'))['items'], isEmpty);
      final values = await read('books/${Uri.encodeComponent(key)}/preferences?sha=${app.db.getBook(key)!.fileSha256}');
      expect(values['values']['rotationQuarterTurns'], 1);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('flat reading defaults never override grouped edits or resets',
      () async {
    final defaults = {
      'annotationType': {'value': 'underline'},
      'annotationColor': {'value': 'FFE122'},
      'pageTurnStyle': {'value': 'slide'},
      'pageCurlEnabled': {'value': true},
      'autoAdjustReadingTheme': {'value': false},
      'pageTurnMode': {'value': 'custom'},
      'swapPageTurnArea': {'value': true},
      'customPageTurnConfig': {'value': '1,0,2,1,3,2,2,0,1'},
      'readingInfo': {'value': '{"headerRight":"time"}'},
      'readStyle': {'value': '{bad json'},
      'bgimg': {
        'value': jsonEncode({
          'type': 'assets',
          'path': 'assets/images/bgimg/paper_clay.jpg',
          'nightPath': 'assets/images/bgimg/paper_clay_night.jpg',
          'selectedMode': 'night',
          'alignment': 'center',
        })
      },
    };
    final stamp = app.db.nextServerHlc(nodeId: 'native');
    await put('legacy_settings', {
      'entries': {
        for (final entry in defaults.entries)
          entry.key: {'hlc': stamp.encode(), 'entry': entry.value}
      },
    });
    final seq = app.db.latestSeq;
    final current = await read('preferences/values/reading');
    expect(app.db.latestSeq, seq);
    final values = current['values'];
    expect(values['pageTurnMode'], 'custom');
    expect(values['customPageTurnConfig'], '1,0,2,1,3,2,2,0,1');
    expect(values['swapPageTurnArea'], true);
    expect(values['pageCurlEnabled'], true);
    expect(values['autoAdjustReadingTheme'], false);
    expect(values['annotationColor'], 'FFE122');
    expect(jsonDecode(values['readingInfo'])['header']['right'], 'time');
    expect(
        jsonDecode(values['readingInfo'])['footer']['right'], 'bookProgress');
    expect(jsonDecode(values['bgimg'])['nightPath'], 'paper_clay_night.jpg');
    expect(current['conflicts'], ['readStyle']);
    await patch('reading', {'annotationType': 'highlight'});
    final reset = app.db.nextServerHlc(nodeId: 'native');
    await put('group_reading', {
      'entries': {
        'annotationColor': ThoughtVersions.initial(reset, null).toJson()
      }
    });
    final updated = (await read('preferences/values/reading'))['values'] as Map;
    expect(updated['annotationType'], 'highlight');
    expect(updated.containsKey('annotationColor'), false);
  });

  test('following appearance keeps manual colors and both images intact',
      () async {
    final manual = {
      'readTheme': jsonEncode({
        'paper': 'clay',
        'backgroundColor': 'FFFAEEE5',
        'textColor': 'FF563126',
      }),
      'autoAdjustReadingTheme': false,
      'bgimg': jsonEncode({
        'type': 'localFile',
        'path': 'a' * 64,
        'nightPath': 'b' * 64,
        'alignment': 'right',
        'selectedMode': 'night',
        'blur': 1.5,
        'opacity': .7,
      }),
    };
    Future<Map> settings() async =>
        (await read('preferences/values/reading'))['values'] as Map;
    await patch('reading', manual);
    final original = await settings();
    expect(original.containsKey('followReadingAppearance'), isFalse);
    for (final follow in [true, false]) {
      await patch('reading', {'followReadingAppearance': follow});
      expect(await settings(), {...original, 'followReadingAppearance': follow});
    }
    for (final invalid in ['true', 1, null]) {
      await patch('reading', {'followReadingAppearance': invalid}, status: 400);
    }
    expect(await settings(), {...original, 'followReadingAppearance': false});
  });

  test('paper hides an image without losing its day and night references',
      () async {
    Future<Map> saved() async {
      final result = await read('preferences/values/reading');
      return jsonDecode(result['values']['bgimg']) as Map;
    }

    final old = {
      'type': 'assets',
      'path': 'paper_amber.jpg',
      'nightPath': 'paper_amber_night.jpg',
      'selectedMode': 'night',
      'alignment': 'right',
      'blur': 1.5,
      'opacity': .7,
    };
    await patch('reading', {'bgimg': jsonEncode(old)});
    expect(await saved(), old);

    // Another browser adjusts the blur while this one switches to plain paper.
    await patch('reading', {
      'bgimg': jsonEncode({...old, 'blur': 2})
    });
    await patch('reading', {
      'bgimg': jsonEncode({...old, 'enabled': false}),
      '_readingBase': {'bgimg': jsonEncode(old)},
    });
    final hidden = {...old, 'blur': 2, 'enabled': false};
    expect(await saved(), hidden);
    for (final invalid in ['false', null, 0, 1]) {
      await patch(
          'reading',
          {
            'bgimg': jsonEncode({...hidden, 'enabled': invalid}),
          },
          status: 400);
    }
    await patch(
        'reading',
        {
          'bgimg': jsonEncode({...hidden, 'path': 'unavailable.jpg'}),
        },
        status: 400);
    expect(await saved(), hidden);
    final restored = {...hidden, 'enabled': true};
    await patch('reading', {'bgimg': jsonEncode(restored)});
    expect(await saved(), restored);
    final uploaded = {
      ...hidden,
      'type': 'localFile',
      'path': 'a' * 64,
      'nightPath': 'b' * 64,
    };
    await patch('reading', {'bgimg': jsonEncode(uploaded)});
    expect(await saved(), uploaded);
  });

  test('reading controls keep native wire values and reject malformed rows',
      () async {
    final old = app.db.nextServerHlc(nodeId: 'native');
    final fields = {
      'pageTurnStyle': 'slide',
      'pageCurlEnabled': true,
      'epubIsolatedExercises': true,
      'pageTurnMode': 'custom',
      'pageTurningType': 4,
      'swapPageTurnArea': true,
      'customPageTurnConfig': '2,0,1,2,3,1,2,3,1',
      'autoAdjustReadingTheme': false,
      'annotationType': 'underline',
      'annotationColor': 'AB12EF',
      'readingInfo': jsonEncode({
        'header': {'left': 'chapterTitle', 'fontSize': 23.5},
        'footer': {'right': 'batteryAndTime', 'verticalMargin': 80},
      }),
    };
    await put('group_reading', {
      'version': 1,
      'entries': {
        for (final e in fields.entries)
          e.key: ThoughtVersions.initial(old, jsonEncode(e.value)).toJson(),
      },
    });
    final before = app.db.latestSeq;
    expect((await read('preferences/values/reading'))['values'], fields);
    expect(app.db.latestSeq, before);
    for (final invalid in [
      {'readingInfo': '{"header":{"fontSize":25}}'},
      {'readingInfo': '{"footer":{"leftMargin":-1}}'},
      {'readingInfo': '{"header":{"right":"unknown"}}'},
      {'readingInfo': '{"footer":{"onClick":true}}'},
      {'readingInfo': '{"footer":"not-a-section"}'},
      {'pageTurningType': -1},
      {'pageTurningType': 5},
      {'pageTurnMode': 'remote'},
      {'swapPageTurnArea': 1},
      {'epubIsolatedExercises': 'true'},
      {'epubIsolatedExercises': 1},
      {'allowScript': true},
      {'enableJsForEpub': true},
      {'customPageTurnConfig': '1,2,3'},
      {'customPageTurnConfig': '0,1,2,3,0,1,2,3,4'},
      {'annotationColor': '#FF1122'},
    ]) {
      await patch('reading', invalid, status: 400);
    }
    await patch(
        'reading', {'pageTurnStyle': 'slide', 'pageCurlEnabled': false});
    await put('group_reading', {
      'entries': {
        'pageCurlEnabled': ThoughtVersions.initial(old, 'true').toJson()
      }
    });
    expect((await read('preferences/values/reading'))['values'],
        {...fields, 'pageCurlEnabled': false});
    final entries =
        (await read('sync/preferences/group_reading'))['payload']['entries'];
    expect(
        ThoughtVersions.fromJson(entries['pageCurlEnabled']).visible, 'false');
    expect(ThoughtVersions.fromJson(entries['readingInfo']).visible,
        jsonEncode(fields['readingInfo']));
  });

  test(
      'native snapshots, stale PUT after Web changes, conflicts and limited fields',
      () async {
    expect(await read('legacy-reading?summary=1'), {'hasItems': false});
    await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
        kind: 'topics',
        incomingRecords: {
          'saved': ThoughtVersions.initial(
                  app.db.nextServerHlc(nodeId: 'old'), 'archived')
              .toJson()
        },
        sourceDevice: 'old'));
    expect(await read('legacy-reading?summary=1'), {'hasItems': true});
    expect((await read('legacy-reading'))['items'].single['versions'],
        ['archived']);
    final before = app.db.latestSeq;
    expect((await read('preferences/values/shelf'))['values'], isEmpty);
    expect(app.db.latestSeq, before);
    final old = app.db.nextServerHlc(nodeId: 'phone');
    final shelf = {
      'version': 1,
      'entries': {
        'sortField': ThoughtVersions.initial(old, jsonEncode('title')).toJson(),
        'bookshelfListView': ThoughtVersions.initial(old, 'true').toJson(),
      }
    };
    await put('group_shelf', shelf);
    await patch(
        'shelf', {'sortField': 'author', 'bottomNavigatorShowAI': false});
    await put('group_shelf', shelf);
    expect((await read('preferences/values/shelf'))['values'], {
      'sortField': 'author',
      'bottomNavigatorShowAI': false,
      'bookshelfListView': true
    });
    final updated =
        (await read('sync/preferences/group_shelf'))['payload']['entries'];
    expect(ThoughtVersions.fromJson(updated['sortField']).seen['phone'], old);
    final other = app.db.nextServerHlc(nodeId: 'pc');
    await put('group_shelf', {
      'entries': {
        'sortField':
            ThoughtVersions.initial(other, jsonEncode('progress')).toJson()
      }
    });
    expect(
        (await read('preferences/values/shelf'))['conflicts'], ['sortField']);
    await patch('shelf', {'sortField': 'title'}, status: 409);
    final legacy = {
      'entries': {
        'themeMode': {
          'hlc': old.encode(),
          'entry': {'type': 'string', 'value': 'light'}
        }
      }
    };
    await put('legacy_settings', legacy);
    await patch('appearance', {'themeMode': 'dark', 'themeColor': 0xff146550});
    await put('legacy_settings', legacy);
    final display =
        (await read('sync/preferences/legacy_settings'))['payload']['entries'];
    expect(display['themeMode']['entry'], {'type': 'string', 'value': 'dark'});
    expect(
        display['themeColor']['entry'], {'type': 'int', 'value': 0xff146550});
    for (final field in [
      'enabledAiTools',
      'autoTranslateSelection',
      'apiKey',
      'enableJsForEpub',
      'ttsVolume'
    ]) {
      await patch('reading', {field: true}, status: 400);
    }
    await patch(
        'reading', {'customCSS': 'p{background:url(https://example.invalid)}'},
        status: 400);
    await patch('reading', {'readStyle': '{"apiKey":"test-private"}'},
        status: 400);
    await patch('reading', {
      'readStyle': '{"fontSize":1.5}',
      'pageTurnStyle': 'curl',
      'customCSS': 'p { color: red }'
    });
    expect(
        (await read('preferences/values/reading'))['values']['pageTurnStyle'],
        'curl');
    await patch(
        'comicPdf', {'comicDefaultMode': 'rtl', 'comicDefaultWidth': 80});
    await patch('narration', {'ttsRate': 1.25, 'ttsPitch': 1});
    await patch('narration', {'ttsVolume': 1}, status: 400);
    await patch('narration', {'ttsRate': 4}, status: 400);
    await patch('narration', {'ttsService': 'openai'}, status: 400);
    expect((await read('preferences/values/narration'))['values'],
        {'ttsRate': 1.25, 'ttsPitch': 1});
    await patch('comicPdf',
        {'pdfConfig': '{"viewMode":"facingPages","reflowFontSize":18}'});
    await patch('reading', {'readStyle': '{"enabledAiTools":true}'},
        status: 400);
    await patch('reading', {
      'readTheme':
          '{"backgroundColor":"FFFFFFFF","textColor":"FF221133","paper":"clay"}',
      'font': '{"name":"system","label":"system","path":"system"}',
      'bgimg':
          '{"type":"assets","path":"paper_pine.jpg","alignment":"center","opacity":0.5}'
    });
    await patch(
        'reading',
        {
          'bgimg':
              '{"type":"assets","path":"https://example.invalid","alignment":"center"}'
        },
        status: 400);
    await patch('notes', {'notesViewSortDirection': 'asc'});
    await patch('translation', {'translationRequirements': '说明术语'});
    await patch('translation', {'apiKey': 'forbidden'}, status: 400);
    expect((await read('preferences/values/translation'))['values'],
        {'translationRequirements': '说明术语'});
    final route = ThoughtVersions.initial(old, jsonEncode('low'));
    final scene = {
      'entries': {'aiEffort_chat': route.toJson()}
    };
    await put('group_ai', scene);
    await put('group_ai', {
      'entries': {
        'aiEffort_chat': route.write(other, jsonEncode('medium')).toJson()
      }
    });
    await put('group_ai', scene);
    final ai = (await read('sync/preferences/group_ai'))['payload']['entries'];
    expect(ThoughtVersions.fromJson(ai['aiEffort_chat']).visible,
        jsonEncode('medium'));
    expect((await read('preferences')).toString(),
        isNot(contains('test-private')));
  });

  test(
      'timer interval persists in cloud defaults and per comic, playback never does',
      () async {
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'sample.cbz'}, body: comic(1));
    expect(imported.statusCode, 201, reason: imported.body);
    final key = jsonDecode(imported.body)['bookKey'] as String;
    final path = 'books/${Uri.encodeComponent(key)}/preferences'
        '?sha=${app.db.getBook(key)!.fileSha256}';
    var revision = '';
    for (final value in [5, 10, 37, 3600, 0, -1, 4, 3601, '12', 5.5, true]) {
      final status =
          value is int && [0, 5, 10, 37, 3600].contains(value) ? 200 : 400;
      final data = {'comicAutoFlipSeconds': value};
      await patch('comicPdf', data, status: status);
      final result = await http.patch(base.resolve(path),
          headers: headers,
          body: jsonEncode({'revision': revision, 'patch': data}));
      expect(result.statusCode, status, reason: result.body);
      final defaults = await read('preferences/values/comicPdf');
      final saved = await read(path);
      expect(defaults['values']['comicAutoFlipSeconds'],
          status == 200 ? value : 0);
      expect(
          saved['values']['comicAutoFlipSeconds'], status == 200 ? value : 0);
      revision = saved['revision'];
    }
    await patch('comicPdf', {'autoFlip': true}, status: 400);
    final running = await http.patch(base.resolve(path),
        headers: headers,
        body: jsonEncode({
          'revision': revision,
          'patch': {'autoFlip': true}
        }));
    expect(running.statusCode, 400);
  });

  test('comic width has the same 20–100 range for defaults and books', () async {
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'sample.cbz'}, body: comic(1));
    expect(imported.statusCode, 201, reason: imported.body);
    final key = jsonDecode(imported.body)['bookKey'] as String;
    final path = 'books/${Uri.encodeComponent(key)}/preferences'
        '?sha=${app.db.getBook(key)!.fileSha256}';
    var revision = '';
    for (final width in [19, 20, 59, 100, 101]) {
      final status = width < 20 || width > 100 ? 400 : 200;
      await patch('comicPdf', {'comicDefaultWidth': width}, status: status);
      final result = await http.patch(base.resolve(path),
          headers: headers,
          body: jsonEncode({
            'revision': revision,
            'patch': {'width': width}
          }));
      expect(result.statusCode, status, reason: result.body);
      if (status == 200) {
        final defaults = await read('preferences/values/comicPdf');
        expect(defaults['values']['comicDefaultWidth'], width);
        final saved = await read(path);
        expect(saved['values']['width'], width);
        revision = saved['revision'];
      }
    }
  });

  test('book preferences require the original, version and safe fields',
      () async {
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'sample.pdf'}, body: pdfFixture());
    expect(imported.statusCode, 201, reason: imported.body);
    final key = jsonDecode(imported.body)['bookKey'] as String;
    final path = 'books/${Uri.encodeComponent(key)}/preferences?sha=';
    final verified = '$path${app.db.getBook(key)!.fileSha256}';
    Future<void> change(dynamic edits, String revision, int status,
        {String? url}) async {
      final result = await http.patch(base.resolve(url ?? verified),
          headers: headers,
          body: jsonEncode({'revision': revision, 'patch': edits}));
      expect(result.statusCode, status, reason: result.body);
    }

    final before = app.db.latestSeq;
    expect(await read('${path}changed'), {'verified': false});
    expect((await read(verified))['revision'], '');
    await change({'viewMode': 'verticalScroll'}, '', 409,
        url: '${path}changed');
    for (final data in [
      {'viewMode': 'invalid'},
      {'rotationQuarterTurns': 4},
      {'mode': 'strip'},
      {'aiOn': true},
      {'resume': 'automatic'},
      {'zoom': 1.4},
      {},
    ]) {
      await change(data, '', 400);
    }
    expect(app.db.latestSeq, before);
    await change(
        {'viewMode': 'facingPages', 'columnOrder': 'original'}, '', 200);
    final first = await read(verified);
    await change({'rotationQuarterTurns': 1}, first['revision'], 200);
    await change(null, first['revision'], 409);
    final second = await read(verified);
    expect(second['values'], {
      'viewMode': 'facingPages',
      'rotationQuarterTurns': 1,
      'columnOrder': 'original'
    });
    await change(null, second['revision'], 200);
    expect((await read(verified))['values'], isNull);
    final other = app.db.nextServerHlc(nodeId: 'phone');
    await put('group_books', {
      'entries': {
        key: ThoughtVersions.initial(
            other,
            jsonEncode({
              'pdf': {'rotationQuarterTurns': 2}
            })).toJson()
      }
    });
    expect(await read(verified), {'verified': true, 'conflict': true});
    await change(null, second['revision'], 409);
    final reviews =
        'preferences/books/conflicts?book=${Uri.encodeQueryComponent(key)}&sha=';
    final pathWithSha = '$reviews${app.db.getBook(key)!.fileSha256}';
    expect((await read('${reviews}wrong'))['items'], isEmpty);
    final review = (await read(pathWithSha))['items'].single;
    final choice = {
      'revision': review['revision'],
      'field': key,
      'index': (review['choices'] as List)
          .indexWhere((c) => c['value']?['rotationQuarterTurns'] == 2),
    };
    await resolveVersion('${reviews}wrong', choice, 409);
    await resolveVersion(pathWithSha, choice, 200);
    expect((await read(verified))['values'], {'rotationQuarterTurns': 2});
  });

  test('shared languages do not grant, remove or switch providers', () async {
    final stamp = app.db.nextServerHlc(nodeId: 'phone');
    final fields = {
      'translateFrom': 'Auto',
      'translateTo': 'fr',
      'fullTextTranslateFrom': 'en',
      'fullTextTranslateTo': 'de',
      'translateService': 'googleWeb',
      'translationServices': ['googleWeb', 'deepl', 'ai'],
      'fullTextTranslateService': 'deepl',
    };
    await put('group_translation', {
      'entries': {
        for (final field in fields.entries)
          field.key:
              ThoughtVersions.initial(stamp, jsonEncode(field.value)).toJson()
      }
    });
    expect((await read('preferences/values/translation'))['values'], fields);
    for (final invalid in [
      {'translateService': 'ai'},
      {
        'translationServices': ['ai']
      },
      {'fullTextTranslateService': 'ai'},
      {'translateTo': 'auto'},
      {'fullTextTranslateTo': 'unknown'},
      {'autoTranslateSelection': true}
    ]) {
      await patch('translation', invalid, status: 400);
    }
    await patch(
        'translation', {'translateTo': 'ja', 'fullTextTranslateFrom': null});
    expect((await read('preferences/values/translation'))['values'],
        {...fields, 'translateTo': 'ja'}..remove('fullTextTranslateFrom'));
  });

  test('old translation prompts are projected once and respect reset',
      () async {
    final stamp = app.db.nextServerHlc(nodeId: 'old');
    await put('group_translation', {
      'entries': {
        for (final name in ['aiPrompt_translate', 'aiPrompt_fullTextTranslate'])
          name: ThoughtVersions.initial(stamp, jsonEncode(' $name ')).toJson(),
      },
    });
    expect((await read('preferences/values/translation'))['values'],
        {'translationRequirements': 'aiPrompt_fullTextTranslate'});
    await patch('translation', {'translationRequirements': ''});
    expect((await read('preferences/values/translation'))['values'],
        {'translationRequirements': ''});
  });

  test(
      'clearing two writers survives stale snapshots and retains only later increments',
      () async {
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'test.txt'},
        body: utf8.encode('Hello reader.'));
    expect(imported.statusCode, 201, reason: imported.body);
    final key = jsonDecode(imported.body)['bookKey'];
    const date = '2024-02-29';
    Future<void> sync(String device, int seconds) => app.db.writeTxn(() {
          app.db.upsertReadingCounterInTxn(
              ReadingTimeCounterRecord(
                  deviceId: device, bookKey: key, date: date, seconds: seconds),
              sourceDevice: device);
        });
    Future<void> setTime(String day, Object seconds, int expected) async {
      final result = await http.patch(base.resolve('reading-time'),
          headers: headers,
          body: jsonEncode({'bookKey': key, 'date': day, 'seconds': seconds}));
      expect(result.statusCode, expected, reason: result.body);
    }

    await sync('phone', 70);
    await sync('pc', 35);
    await setTime('2025-02-29', 60, 400);
    await setTime(date, 60.9, 400);
    await setTime(date, 61, 200);
    await sync('phone', 70);
    await sync('pc', 35);
    expect((await read('statistics'))['totalSeconds'], 61);
    final deleted = await http.delete(
        base.resolve(
            'reading-time?bookKey=${Uri.encodeQueryComponent(key)}&date=$date'),
        headers: headers);
    expect(deleted.statusCode, 200);
    await sync('pc', 35);
    await sync('phone', 70);
    expect((await read('statistics'))['entries'], isEmpty);
    await sync('phone', 82);
    await sync('pc', 38);
    expect((await read('statistics'))['totalSeconds'], 15);
    await setTime('2024-02-28', 33, 200);
    await setTime('2024-03-01', 22, 200);
    Future<Map> period(Map body, {int status = 200}) async {
      final result = await http.post(base.resolve('reading-time/period'),
          headers: headers, body: jsonEncode({'bookKey': key, ...body}));
      expect(result.statusCode, status, reason: result.body);
      return jsonDecode(result.body);
    }

    const bounds = {'from': '2024-02-01', 'to': date};
    await period({...bounds, 'expectedSeconds': 47}, status: 409);
    expect((await read('statistics'))['totalSeconds'], 70);
    final receipt = await period({...bounds, 'expectedSeconds': 48});
    expect(receipt['removed'], {'2024-02-28': 33, date: 15});
    expect((await read('statistics'))['totalSeconds'], 22);
    await sync('phone', 92);
    final undo = {'seq': receipt['seq'], 'undo': receipt['removed']};
    await period(undo);
    await period(undo);
    expect((await read('statistics'))['byDate'],
        {'2024-02-28': 33, date: 25, '2024-03-01': 22});
    // Two writers can together exceed the single-entry limit. Restoring
    // the actual cleared total must work, including a retry after success.
    await sync('phone', 45092);
    await sync('pc', 45038);
    final large =
        await period({'from': date, 'to': date, 'expectedSeconds': 90025});
    expect(large['removed'], {date: 90025});
    await period({
      'seq': large['seq'],
      'undo': {date: 1000000}
    }, status: 400);
    for (var attempt = 0; attempt < 2; attempt++) {
      await period({'seq': large['seq'], 'undo': large['removed']});
    }
    expect((await read('statistics'))['byDate'][date], 90025);
    expect((await read('statistics/highlight'))['note'], isNull);
  });
  test(
      'statistics count calendar days across DST and refuse same-total stale edits',
      () async {
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'time.txt'},
        body: utf8.encode('time fixture'));
    expect(imported.statusCode, 201);
    final key = jsonDecode(imported.body)['bookKey'];
    const date = '2026-03-08';
    Future<void> putDay(String day, int seconds,
        {int? seen, int status = 200}) async {
      final result = await http.patch(base.resolve('reading-time'),
          headers: headers,
          body: jsonEncode({
            'bookKey': key,
            'date': day,
            'seconds': seconds,
            if (seen != null) 'observedSeq': seen,
          }));
      expect(result.statusCode, status, reason: result.body);
    }

    for (final d in ['2026-03-07', date, '2026-03-09']) {
      await putDay(d, 30);
    }
    final stats = await read('statistics?today=2026-03-09');
    expect(stats['longestStreakDays'], 3);
    expect(stats['currentStreakDays'], 3);
    final seen = stats['latestSeq'] as int;
    await putDay(date, 0);
    await putDay(date, 30);
    await putDay(date, 5, seen: seen, status: 409);
    final stale = await http.post(base.resolve('reading-time/period'),
        headers: headers,
        body: jsonEncode({
          'bookKey': key,
          'from': date,
          'to': date,
          'expectedSeconds': 30,
          'observedSeq': seen,
        }));
    expect(stale.statusCode, 409);
    expect((await read('statistics'))['totalSeconds'], 90);
    // A different day is independent.
    await putDay('2026-03-07', 31, seen: seen);
    for (final d in ['2026-10-31', '2026-11-01', '2026-11-02']) {
      await putDay(d, 30);
    }
    expect((await read('statistics?today=2026-11-02'))['currentStreakDays'], 3);
  });
}
