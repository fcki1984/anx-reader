import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:path_provider/path_provider.dart';

import 'sync_v2_report.dart';
import 'thought_conflicts.dart';

/// Definitions only. App settings, local activation, machine results, previous
/// drafts and private merge history have no representation on this wire.
enum ReadingData {
  roles(SyncV2Module.roles),
  skills(SyncV2Module.skills),
  chapters(SyncV2Module.chapters),
  replacements(SyncV2Module.replacements),
  corrections(SyncV2Module.corrections),
  memories(SyncV2Module.memories);

  const ReadingData(this.module);
  final SyncV2Module module;

  String label(L10n l) => switch (this) {
        roles => l.syncReadingRoles,
        skills => l.syncReadingSkills,
        chapters => l.syncReadingChapters,
        replacements => l.syncReadingReplacements,
        corrections => l.syncReadingCorrections,
        memories => l.syncReadingMemories,
      };

  static String? get account {
    final prefs = Prefs();
    if (!prefs.webdavStatus || !prefs.syncV2Enabled) return null;
    return prefs.syncAccountScope;
  }

  String _key(String scope) => 'localReadingSync.$scope.$name';
  bool allowed(String scope) =>
      account == scope && Prefs().prefs.getBool(_key(scope)) == true;

  Future<void> enable(String scope, bool value) async {
    if (account != scope ||
        !await Prefs().setReadingDataSyncEnabled(_key(scope), value)) {
      throw StateError('WebDAV account unavailable');
    }
  }

  static Set<ReadingData> get enabled {
    final scope = account;
    return scope == null ? {} : values.where((k) => k.allowed(scope)).toSet();
  }

  String describe(String id, String? raw, L10n l) {
    if (raw == null) return l.syncReadingDeleted;
    final v = jsonDecode(raw) as Map;
    String flag(String key, String name) =>
        "${v[key] == true ? '✓' : '–'} $name";
    return switch (this) {
      roles || skills => '${v["name"]}\n${v["body"]}',
      chapters =>
        '${v["name"]}\n${v["pattern"]}\n${flag("caseSensitive", l.caseSensitive)} · ${flag("multiLine", l.multiLine)}\n${(v["samples"] as List).join("\n")}',
      replacements =>
        '${v["find"]} → ${v["replacement"]}\n${v["translation"] == true ? l.cleanupTranslated : l.cleanupSource} · ${flag("regex", l.cleanupRegex)}\n${v["book"] == null ? l.cleanupAll : v["book"].toString().substring(0, 8)}',
      corrections =>
        '${id.substring(0, 8)} · ${l.pdfOcrPages} ${id.split("/").last}\n${(v["lines"] as List).map((e) => e["text"]).join("\n")}',
      memories => '${v["text"]}\n${(v["tags"] as List).join(" · ")}',
    };
  }

  // Reject unexpected fields, malformed expressions and mismatched identities
  // before making any local change or publishing another device's payload.
  void validate(String id, String? raw) {
    if (this == corrections) {
      if (!RegExp(r'^[a-f0-9]{64}/[1-9][0-9]{0,8}$').hasMatch(id) ||
          raw != null && OcrStore.canonicalEdit(id, raw) != raw) {
        throw const FormatException('Invalid correction');
      }
      return;
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw const FormatException('Invalid key');
    }
    if (raw == null) return;
    final v = jsonDecode(raw) as Map<String, dynamic>;
    final String encoded;
    switch (this) {
      case roles:
      case skills:
        final draft = CompanionCatalog.draft(v['name'], v['body']);
        encoded = jsonEncode({'name': draft.name, 'body': draft.body});
      case chapters:
        final rule = ChapterSplitRule.fromMap(v);
        if (rule.isBuiltin ||
            rule.id != id ||
            findBuiltinChapterSplitRuleById(id) != null ||
            rule.name.trim().isEmpty ||
            rule.pattern.isEmpty) {
          throw const FormatException('Invalid chapter rule');
        }
        rule.buildRegExp();
        encoded = rule.toJson();
      case replacements:
        final rule = _replacement(id, v, false);
        if (rule.find.isEmpty ||
            rule.book != null &&
                !RegExp(r'^[a-f0-9]{64}$').hasMatch(rule.book!)) {
          throw const FormatException('Invalid rule');
        }
        if (rule.regex) RegExp(rule.find, unicode: true, multiLine: true);
        encoded = jsonEncode(rule.toJson()..remove('enabled'));
      case memories:
        DateTime.fromMicrosecondsSinceEpoch(int.parse(id));
        final text = v['text'] as String;
        if (text.trim().isEmpty || text.length > 500) {
          throw const FormatException('Invalid memory');
        }
        encoded =
            jsonEncode({'text': text, 'tags': List<String>.from(v['tags'])});
      case corrections:
        throw StateError('Unexpected correction');
    }
    if (encoded != raw) throw const FormatException('Unsupported record');
  }
}

TextReplacement _replacement(String id, Map data, bool enabled) =>
    TextReplacement(data['find'], data['replacement'],
        id: id,
        book: data['book'],
        regex: data['regex'],
        translation: data['translation'],
        enabled: enabled);

class ReadingDataStore {
  const ReadingDataStore({this.support = getApplicationSupportDirectory});
  final Future<Directory> Function() support;

  String _definition(CatalogItem item) =>
      jsonEncode({'name': item.name, 'body': item.body});
  String _memory(PersonalMemory item) =>
      jsonEncode({'text': item.text, 'tags': item.tags});

  Future<Map<String, String>> read(ReadingData kind) async =>
      kind == ReadingData.corrections
          ? OcrStore.edits(support: support)
          : readPreferences(kind);

  Map<String, String> readPreferences(ReadingData kind) {
    final result = <String, String>{};
    void put(String id, String text) {
      if (result.containsKey(id)) {
        throw const FormatException('Duplicate record');
      }
      result[id] = text;
    }

    switch (kind) {
      case ReadingData.roles:
      case ReadingData.skills:
        for (final v in CompanionCatalog.items(
            skill: kind == ReadingData.skills, strict: true)) {
          put(v.id, _definition(v));
        }
      case ReadingData.chapters:
        for (final v in Prefs().readChapterRules(strict: true)) {
          put(v.id, v.toJson());
        }
      case ReadingData.replacements:
        for (final v in TextReplacement.load(strict: true)) {
          put(v.id!, jsonEncode(v.toJson()..remove('enabled')));
        }
      case ReadingData.memories:
        for (final v in PersonalMemory.all(strict: true)) {
          put(v.id, _memory(v));
        }
      case ReadingData.corrections:
        throw UnsupportedError('OCR corrections are stored on disk');
    }
    return result;
  }

  Future<void> apply(
      ReadingData kind, Map<String, String?> changes, void Function() check,
      {Map<String, String?>? expected}) async {
    if (changes.isEmpty) return;
    check();
    void verify(String id, String? current) {
      if (expected != null && expected[id] != current) {
        throw const ThoughtChangedDuringSync();
      }
    }

    // Recheck synchronously before writing preferences. A user can edit the
    // visible version while the sync metadata or review dialog is loading.
    if (expected != null && kind != ReadingData.corrections) {
      final current = readPreferences(kind);
      for (final id in changes.keys) {
        verify(id, current[id]);
      }
      // Keeping the displayed copy must not replace its local undo history.
      if (changes.entries.every((e) => e.value == current[e.key])) return;
    }
    switch (kind) {
      case ReadingData.roles:
      case ReadingData.skills:
        for (final e in changes.entries) {
          check();
          final v = e.value == null ? null : jsonDecode(e.value!);
          await CompanionCatalog.applyDefinition(
              e.key,
              kind == ReadingData.skills,
              v == null ? null : CompanionCatalog.draft(v['name'], v['body']),
              checkCurrent: (old) =>
                  verify(e.key, old == null ? null : _definition(old)));
        }
      case ReadingData.chapters:
        final rules = {
          for (final r in Prefs().readChapterRules(strict: true)) r.id: r
        };
        for (final e in changes.entries) {
          if (e.value == null) {
            rules.remove(e.key);
          } else {
            rules[e.key] = ChapterSplitRule.fromJson(e.value!);
          }
        }
        await Prefs().applyChapterRules(rules.values.toList());
      case ReadingData.replacements:
        final rules = {
          for (final r in TextReplacement.load(strict: true)) r.id!: r
        };
        for (final e in changes.entries) {
          if (e.value == null) {
            rules.remove(e.key);
          } else {
            rules[e.key] = _replacement(
                e.key, jsonDecode(e.value!), rules[e.key]?.enabled ?? false);
          }
        }
        if (!await TextReplacement.save(rules.values.toList())) {
          throw StateError('Rule write failed');
        }
      case ReadingData.memories:
        for (final e in changes.entries) {
          check();
          final old = PersonalMemory.find(e.key);
          verify(e.key, old == null ? null : _memory(old));
          if (e.value == null) {
            await old?.forget();
          } else {
            final v = jsonDecode(e.value!);
            final tags = List<String>.from(v['tags']);
            await (old?.copyWith(text: v['text'], tags: tags) ??
                    PersonalMemory(e.key, v['text'], tags, false, null))
                .save();
          }
        }
      case ReadingData.corrections:
        for (final e in changes.entries) {
          check();
          await OcrStore.applyEdit(e.key, e.value, support: support,
              checkCurrent: (current) {
            check();
            verify(e.key, current);
          });
        }
    }
  }
}
