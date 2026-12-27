import 'dart:convert';
import 'dart:io';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import '../routes/api_helpers.dart' show retiredReadingKinds;
import '../services/conversation_codec.dart';
import '../services/preference_policy.dart';
import '../services/shared_preferences.dart';
import 'legacy_conversations.dart';

/// Parse the frozen Sync v2 wire formats before opening a write transaction.
class LegacyModules {
  LegacyModules(this.root);
  final String root;
  final snapshots = <DeviceStateSnapshot>[];
  final retired = <String>{};
  final history = LegacyConversations();
  final reading = <String, Map<String, ThoughtVersions>>{};
  final preferences = <String, Document>{};
  final errors = <String>[], warnings = <String>[];
  String? _primary;
  String _generation = '';
  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static const _local =
      HlcTimestamp(wallTimeMs: 1, counter: 0, nodeId: 'local_backup');

  void _check(String label, void Function() action) {
    try {
      action();
    } on Object {
      // Do not echo raw JSON, preference values, keys or transcript text.
      errors.add(label);
    }
  }

  void readDevices() {
    final v2 = p.join(root, 'sync_v2');
    final devices = Directory(p.join(v2, 'devices'));
    final source = File(p.join(v2, 'settings_source.json'));
    if (source.existsSync())
      _check('sync_v2/settings_source.json', () {
        final doc = jsonDecode(source.readAsStringSync()) as Document;
        if (doc.remove('digest') !=
                sha256.convert(utf8.encode(jsonEncode(doc))).toString() ||
            doc['schema'] != 1) throw const FormatException();
        _primary = doc['deviceId'];
        _generation = doc['generation'];
        if (_primary != null) {
          final when = DateTime.parse(doc['updatedAt']).millisecondsSinceEpoch;
          _legacy(doc['values'],
              HlcTimestamp(wallTimeMs: when, counter: 0, nodeId: _primary!));
          warnings.add('settings_source: values only, no device authority');
        }
      });
    final index = File(p.join(devices.path, 'retired.json'));
    if (index.existsSync())
      _check('sync_v2/devices/retired.json', () {
        final doc = jsonDecode(index.readAsStringSync()) as Document;
        if (doc.containsKey('devices') && doc['version'] != 1)
          throw const FormatException();
        for (final e in ((doc['devices'] ?? doc['entries']) as Map).entries) {
          _check('retired.json / ${e.key}', () {
            final m = _manifest(e.value, e.key);
            retired.add(e.key);
            final archive = File(
                p.join(v2, 'retired', '${m.deviceId}-${m.stateHash}.json'));
            snapshots.add(
                _decodeSnapshot(archive.readAsStringSync(), m.deviceId, m));
          });
        }
      });
    if (devices.existsSync()) {
      final dirs = devices
          .listSync(followLinks: false)
          .whereType<Directory>()
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final dir in dirs) {
        final id = p.basename(dir.path);
        if (retired.contains(id) || id.startsWith('.')) continue;
        if (!_id.hasMatch(id)) {
          errors.add('Invalid device directory: $id');
          continue;
        }
        final manifest = File(p.join(dir.path, 'manifest.json'));
        DeviceManifest? m;
        if (manifest.existsSync())
          _check('$id/manifest.json', () {
            m = _manifest(jsonDecode(manifest.readAsStringSync()), id);
          });
        final state = File(p.join(dir.path, 'state.json'));
        if (m != null || state.existsSync())
          _check('$id/state.json', () {
            snapshots.add(_decodeSnapshot(state.readAsStringSync(), id, m));
          });
        for (final (name, digest) in [
          ('ai_history.json', m?.aiHistoryHash),
          ('settings.json', m?.settingsHash)
        ]) {
          final f = File(p.join(dir.path, name));
          if (!f.existsSync() && (digest == null || digest.isEmpty)) continue;
          _check('$id/$name', () {
            final bytes = f.readAsBytesSync();
            if (digest != null &&
                digest.isNotEmpty &&
                digest != sha256.convert(bytes).toString())
              throw const FormatException();
            final doc = jsonDecode(utf8.decode(bytes)) as Document;
            if (doc['deviceId'] != null && doc['deviceId'] != id)
              throw const FormatException();
            if (name == 'ai_history.json') {
              history.read(doc, device: id);
            } else if (_primary == null) {
              _legacy(doc['entries'], null);
            }
          });
        }
        final files = dir
            .listSync(followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final file in files) {
          final name = p.basename(file.path);
          if (!name.endsWith('.json')) continue;
          final label = '$id/$name';
          if (name.startsWith('reading-')) {
            final kind = name.substring(8, name.length - 5);
            _check(label, () {
              if (!ReadingRecord.kinds.contains(kind) &&
                  !retiredReadingKinds.contains(kind))
                throw const FormatException();
              final doc = jsonDecode(file.readAsStringSync()) as Document;
              if (doc['kind'] != kind || doc['version'] != 1)
                throw const FormatException();
              for (final e in (doc['records'] as Map).entries) {
                _check(
                    '$label / ${e.key}',
                    () => _record(
                        kind, e.key, ThoughtVersions.fromJson(e.value)));
              }
            });
          } else if (name.startsWith('preferences-')) {
            final key = 'group_${name.substring(12, name.length - 5)}';
            if (!PreferencePolicy.groups.contains(key) ||
                _primary != null && id != _primary) {
              warnings.add('Excluded $label');
              continue;
            }
            _check(label, () {
              final data = jsonDecode(file.readAsStringSync()) as Document;
              if (data['device'] != id ||
                  data['version'] != 1 ||
                  data['entries'] is! Map) throw const FormatException();
              if ((data['generation'] ?? '') != _generation) {
                warnings.add('Stale $label');
                return;
              }
              final safe = PreferencePolicy.filter(key, data)['entries'] as Map;
              if (safe.length != data['entries'].length)
                warnings.add('Filtered fields: $label');
              if (safe.isEmpty) return;
              final group = preferences.putIfAbsent(
                  key,
                  () => {
                        'version': 1,
                        'device': 'migration',
                        'names': <String, String>{},
                        'entries': <String, dynamic>{}
                      });
              if (data['name'] is String) group['names'][id] = data['name'];
              final entries = group['entries'] as Document;
              for (final e in safe.entries) {
                final v = ThoughtVersions.fromJson(e.value);
                for (final text in v.heads.values) {
                  if (text != null) jsonDecode(text);
                }
                entries[e.key] = entries[e.key] == null
                    ? v.toJson()
                    : ThoughtVersions.fromJson(entries[e.key])
                        .merge(v)
                        .toJson();
              }
            });
          }
        }
      }
    }
    snapshots.sort((a, b) => a.deviceId.compareTo(b.deviceId));
  }

  DeviceManifest _manifest(Document data, String id) {
    final m = DeviceManifest.fromJson(data);
    if (!_id.hasMatch(id) ||
        m.deviceId != id ||
        m.schemaVersion != syncV2SchemaVersion ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(m.stateHash))
      throw const FormatException();
    return m;
  }

  void _record(String kind, String id, ThoughtVersions value) {
    if (id.isEmpty) throw const FormatException();
    if (ReadingRecord.kinds.contains(kind)) {
      for (final raw in value.heads.values) {
        ReadingRecord.validate(kind, id, raw);
      }
    }
    final values = reading.putIfAbsent(kind, () => {});
    final prior = values[id];
    values[id] = prior == null ? value : prior.merge(value);
  }

  void _legacy(Map entries, HlcTimestamp? stamp) {
    final safe = SharedPreferences.filterBackup(entries);
    if (safe.isEmpty) return;
    final settings = preferences.putIfAbsent(
        'legacy_settings',
        () => {
              'deviceId': 'migration',
              'schemaVersion': 2,
              'entries': <String, dynamic>{}
            });
    final rows = settings['entries'] as Document;
    for (final e in safe.entries) {
      final incoming =
          stamp == null ? e.value : {'hlc': stamp.encode(), 'entry': e.value};
      final hlc = HlcTimestamp.parse(incoming['hlc']);
      if (hlc.isZero || incoming['entry'] is! Map)
        throw const FormatException();
      if (rows[e.key] == null || hlc > HlcTimestamp.parse(rows[e.key]['hlc']))
        rows[e.key] = incoming;
    }
  }

  void readLocal(Map<int, String> books) {
    final local = File(p.join(root, 'ai_history.json'));
    if (local.existsSync()) {
      _check(
          'ai_history.json',
          () => history.read(jsonDecode(local.readAsStringSync()),
              localBooks: books,
              imageDir: Directory(p.join(root, 'ai_history_images'))));
    }
    final prefs = File(p.join(root, 'anx_shared_prefs.json'));
    if (prefs.existsSync())
      _check('anx_shared_prefs.json', () {
        final data = jsonDecode(prefs.readAsStringSync()) as Document;
        // Preserve the effective value read by 2.0.17 even if the user
        // never edited the setting again after upgrading. Empty is a reset.
        if (!data.containsKey('translationRequirements')) {
          for (final key in [
            'aiPrompt_fullTextTranslate',
            'aiPrompt_translate'
          ]) {
            final item = data[key];
            final old = item is Map ? item['value'] : null;
            if (old is String && old.trim().isNotEmpty) {
              data['translationRequirements'] = {
                'type': 'string',
                'value': old.trim()
              };
              break;
            }
          }
        }
        _legacy(data, _local);
        final raw = data['chapterSplitCustomRules']?['value'];
        if (raw != null) {
          for (final chapter in jsonDecode(raw) as List) {
            _record('chapters', chapter['id'],
                ThoughtVersions.initial(_local, jsonEncode(chapter)));
          }
        }
        final counts = <String, int>{};
        for (final raw
            in data['epub_display_replacements_v1']?['value'] as List? ??
                const []) {
          final rule = jsonDecode(raw) as Document;
          final sig = sha256
              .convert(utf8.encode(jsonEncode([
                for (final key in [
                  'book',
                  'find',
                  'replacement',
                  'regex',
                  'translation'
                ])
                  rule[key]
              ])))
              .toString();
          final index = counts.update(sig, (n) => n + 1, ifAbsent: () => 0);
          final id = rule.remove('id') ?? '${sig}_$index';
          rule.remove('enabled');
          _record('replacements', id,
              ThoughtVersions.initial(_local, jsonEncode(rule)));
        }
        warnings.add(
            'Local ZIP contains only exported files and supported preferences. Device permissions and credentials excluded.');
      });
    if (!local.existsSync() && !history.hasHistory)
      warnings.add(
          'No AI history file found. Standard 2.0.17 ZIP omits chats and chat images.');
    history.finish();
  }

  static DeviceStateSnapshot _decodeSnapshot(
      String raw, String deviceId, DeviceManifest? manifest) {
    final json = jsonDecode(raw) as Map<String, dynamic>;
    bool validClock(Object? value) =>
        value is String && HlcTimestamp.parse(value).encode() == value;
    if (json['deviceId'] != deviceId ||
        json['schemaVersion'] != syncV2SchemaVersion ||
        !validClock(json['latestHlc'])) {
      throw const FormatException('Invalid snapshot identity');
    }
    // These fields have been present since the first v2 writer. A legacy
    // state without a manifest still needs to pass the same shape checks.
    const fields = {
      'books': [
        'bookKey',
        'title',
        'author',
        'coverPath',
        'filePath',
        'groupKey',
        'createTimeIso',
        'metaHlc',
        'lastReadPosition',
        'progressUpdateTimeIso',
        'progressHlc',
        'deleteHlc',
      ],
      'notes': [
        'noteKey',
        'bookKey',
        'cfi',
        'type',
        'content',
        'chapter',
        'color',
        'styleHlc',
        'readerNoteHlc',
        'updateTimeIso',
        'deleteHlc',
      ],
      'groups': ['groupKey', 'name', 'hlc'],
      'tags': ['tagKey', 'name', 'hlc'],
      'bookTags': ['key', 'bookKey', 'tagKey', 'hlc'],
      'themes': [
        'themeKey',
        'backgroundColor',
        'textColor',
        'backgroundImagePath',
        'hlc'
      ],
    };
    for (final table in fields.entries) {
      final rows = json[table.key] as Map<String, dynamic>;
      for (final row in rows.entries) {
        final record = row.value as Map;
        if (row.key.isEmpty ||
            record[table.value.first] != row.key ||
            table.value.any((field) => field == 'hlc' || field.endsWith('Hlc')
                ? !validClock(record[field])
                : record[field] is! String) ||
            record['isDeleted'] is! bool) {
          throw const FormatException('Invalid snapshot record');
        }
        if (table.key == 'books' &&
            (record['rating'] is! num ||
                record['readingPercentage'] is! num ||
                SyncKeyBuilder.bookKey(
                      fileMd5: record['fileMd5'],
                      filePath: record['filePath'],
                      title: record['title'],
                    ) !=
                    row.key)) {
          throw const FormatException('Invalid snapshot book');
        }
      }
    }
    void checkTime(Object? raw) {
      final cells = raw as Map<String, dynamic>;
      for (final cell in cells.entries) {
        if (SyncKeyBuilder.parseReadingTimeKey(cell.key) == null ||
            cell.value is! int ||
            (cell.value as int) < 0) {
          throw const FormatException('Invalid reading time');
        }
      }
    }

    checkTime(json['ownReadingTime']);
    checkTime(json['externalReadingTime']);
    if (json.containsKey('readingTimeCleared')) {
      for (final writer in (json['readingTimeCleared'] as Map).values) {
        checkTime(writer);
      }
    }
    // Renaming a device only changes its manifest, not its library digest.
    if (manifest != null && manifest.deviceName.isNotEmpty) {
      json['deviceName'] = manifest.deviceName;
    }
    final snapshot = DeviceStateSnapshot.fromJson(json);
    if (manifest != null &&
        snapshot.computeSemanticHash() != manifest.stateHash) {
      throw const FormatException('Device snapshot does not match manifest');
    }
    return snapshot;
  }
}
