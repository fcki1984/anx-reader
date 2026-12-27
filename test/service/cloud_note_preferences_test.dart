import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/book_player/toc_thought.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/work_preferences_codec.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'native note preferences, Web share card, export, chapter discussion and offline conflict',
      () async {
    final root = await Directory.systemTemp.createTemp('note-preferences-');
    addTearDown(() => root.delete(recursive: true));
    final old = documentPath;
    documentPath = root.path;
    addTearDown(() {
      documentPath = old;
    });
    final (server, url) = await startCloudTestServer(root, 'hub');
    addTearDown(() => stopCloudTestServer(server));
    final auth = await CloudSyncClient.loginDevice(
        url: url,
        password: cloudTestPassword,
        deviceId: 'phone'.padRight(36, '0'),
        deviceName: 'phone',
        platform: 'android',
        useCertificateTrust: false);
    final client = CloudSyncClient(
        baseUrl: url,
        token: auth.token,
        deviceId: auth.deviceId,
        libraryId: auth.libraryId,
        generation: auth.generation,
        useCertificateTrust: false);
    addTearDown(client.close);
    final headers = {
      'Authorization': 'Bearer ${auth.token}',
      'X-Anx-Library': auth.libraryId,
      'X-Anx-Generation': auth.generation,
      'Content-Type': 'application/json'
    };
    final base = Uri.parse('$url/api/');
    Future<Map> read(String path) async {
      final result = await http.get(base.resolve(path), headers: headers);
      expect(result.statusCode, 200);
      return jsonDecode(utf8.decode(result.bodyBytes));
    }

    const group = 'group_notes';
    const sample = 'CloudSample.otf';
    final file = File('assets/fonts/SourceHanSerifSC-Regular.otf');
    final font = await file.readAsBytes();
    await client.uploadAsset('font', sample, font);
    await client.uploadAsset('font', 'Unused.otf', font);
    final defaults = <String, dynamic>{
      'notesLayout': 'journal',
      'notesViewSortField': 'cfi',
      'notesViewSortDirection': 'asc',
      'notesExportMergeChapters': false,
      'notesExportSortField': 'createdTime',
      'notesExportSortDirection': 'desc',
      'showThoughtCounts': false,
      'excerptShareTemplate': 'verticalTemplate',
      'excerptShareFont':
          FontModel(label: 'system', name: 'system', path: 'system').toJson(),
      'excerptShareColorIndex': 5,
      'excerptShareBgimgIndex': 7,
    };
    final values = WorkPreferencesCodec.encode('notes', defaults);
    expect(values.keys, unorderedEquals(WorkPreferencesCodec.notesKeys));
    final stamp = HlcTimestamp(
        wallTimeMs: DateTime.now().millisecondsSinceEpoch,
        counter: 0,
        nodeId: auth.deviceId);
    final native = {
      for (final e in values.entries)
        e.key: ThoughtVersions.initial(stamp, jsonEncode(e.value)).toJson()
    };
    await client.putPreferenceGroup(group, {'entries': native}, stamp.encode());
    final snapshot = await read('preferences/values/notes');
    expect(snapshot['values'], values);
    for (final field in [
      {'excerptShareTemplate': 'unknown'},
      {
        'excerptShareFont': jsonEncode(
            {'name': 'anxFont_431a23c09480', 'path': '/local/file.otf'})
      },
      {'excerptShareColorIndex': 6},
      {'excerptShareBgimgIndex': 8},
      {'excerptShareBgimgIndex': -1},
      {'excerptShareColorIndex': 1.5}
    ]) {
      final result = await http.patch(base.resolve('preferences/notes'),
          headers: headers, body: jsonEncode(field));
      expect(result.statusCode, 400);
    }
    expect(await read('preferences/values/notes'), snapshot);
    final upload = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'shared.txt'},
        body: utf8.encode('Chapter 1\n${'The opening line. ' * 1600}'));
    expect(upload.statusCode, 201, reason: upload.body);
    final key = jsonDecode(upload.body)['bookKey'];
    final path = 'books/${Uri.encodeComponent(key)}/notes';
    for (final n in [1, 2]) {
      final result = await http.post(base.resolve(path),
          headers: headers,
          body: jsonEncode({
            'type': n == 1 ? 'highlight' : 'thought:v1:user:second',
            'content': 'Excerpt $n',
            'cfi': 'epubcfi(/6/2!/4/2/1:$n)',
            'color': '66CCFF',
            'chapter': 'Shared chapter',
            if (n == 2) 'readerNote': 'Initial post'
          }));
      expect(result.statusCode, 201, reason: result.body);
    }
    Future<void> web(String stage) async {
      final result = await Process.run('node', [
        'scripts/cloud_browser_note_preferences.mjs'
      ], environment: {
        'ANX_TEMP_HUB': url,
        'ANX_TEMP_PASSWORD': cloudTestPassword,
        'ANX_TEMP_DIR': root.path,
        'ANX_PHASE': stage
      });
      stdout.writeln(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }

    final browser = Platform.environment['ANX_NOTES_BROWSER'] == '1';
    final expected = {
      ...defaults,
      'notesLayout': 'compact',
      'notesViewSortField': 'createdTime',
      'notesViewSortDirection': 'desc',
      'notesExportSortField': 'cfi',
      'notesExportSortDirection': 'asc',
      'notesExportMergeChapters': true,
      'showThoughtCounts': true,
      'excerptShareTemplate': 'elegantTemplate',
      'excerptShareFont': FontModel(
              label: 'CloudSample',
              name: FontModel.cssFamilyForFileName(sample),
              path: sample)
          .toJson(),
      'excerptShareColorIndex': 3,
      'excerptShareBgimgIndex': 2
    };
    final wire = WorkPreferencesCodec.encode('notes', expected);
    if (browser) {
      await web('edit');
      final chapter =
          jsonDecode(await File('${root.path}/chapter.json').readAsString());
      final target = TocThought([TocItem.fromJson(chapter['item'])]);
      expect(TocThought.idOf(chapter['cfi']), target.id);
      expect(
          (await read(path))['notes']
              .where((n) => n['cfi'] == chapter['cfi'])
              .length,
          1);
    } else {
      final result = await http.patch(base.resolve('preferences/notes'),
          headers: headers, body: jsonEncode(wire));
      expect(result.statusCode, 200);
    }
    // A delayed device backup of the old values must not roll back Web choices.
    await client.putPreferenceGroup(group, {'entries': native}, stamp.encode());
    final current =
        (await client.getPreferenceGroup(group))['payload']['entries'] as Map;
    final received = <String, dynamic>{
      for (final e in current.entries)
        e.key: jsonDecode(ThoughtVersions.fromJson(e.value).visible!)
    };
    expect(received, wire);
    expect(jsonEncode(received), isNot(contains(sample)));
    final missing = <String>{};
    WorkPreferencesCodec.decode('notes', received, {}, unavailable: missing);
    expect(missing, {'excerptShareFont'});
    await getFontDir().create();
    await file.copy('${getFontDir().path}/$sample');
    final decoded = WorkPreferencesCodec.decode('notes', received, {});
    expect(decoded, expected);
    expect(WorkPreferencesCodec.encode('notes', decoded), wire);
    stdout.writeln(
        'PASS all eleven settings round-trip, stale replay and local font dependency');
    final offline = HlcTimestamp(
        wallTimeMs: DateTime.now().millisecondsSinceEpoch,
        counter: 1,
        nodeId: auth.deviceId);
    final another = ThoughtVersions.fromJson(native['excerptShareTemplate']!)
        .write(offline, jsonEncode('simpleTemplate'));
    await client.putPreferenceGroup(
        group,
        {
          'entries': {'excerptShareTemplate': another.toJson()}
        },
        offline.encode());
    final conflict = await read('preferences/values/notes');
    expect(conflict['conflicts'], ['excerptShareTemplate']);
    expect(
        (conflict['values'] as Map).containsKey('excerptShareTemplate'), false);
    final result = await http.patch(base.resolve('preferences/notes'),
        headers: headers,
        body: jsonEncode({'excerptShareTemplate': 'defaultTemplate'}));
    expect(result.statusCode, 409);
    if (browser) await web('conflict');
    expect((await read('preferences/values/notes'))['conflicts'],
        ['excerptShareTemplate']);
    stdout.writeln('PASS conflicting template protected');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
