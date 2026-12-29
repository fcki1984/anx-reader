import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/reading_info.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/sync/v2/work_preferences_codec.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final send = WorkPreferencesCodec.encode;
  final receive = WorkPreferencesCodec.decode;
  const groups = {
    'translation': WorkPreferencesCodec.translationKeys,
    'reading': WorkPreferencesCodec.readingKeys,
    'shelf': WorkPreferencesCodec.shelfKeys,
    'notes': WorkPreferencesCodec.notesKeys,
    'comicPdf': WorkPreferencesCodec.comicPdfKeys,
    'ai': WorkPreferencesCodec.aiKeys,
  };
  const family = r'Serif "A"\书体';
  const system = '{"name":"system","path":"system","label":"system"}';
  const route = '{"providerId":"p","model":"author/reader"}';
  const role = 'localReadingSkill.selectedRole';
  const catalog = 'localReadingSkill.catalog.editor';
  const prompt = '{"id":"1","name":"read","content":"read here","order":1,'
      '"createdAt":"2026-01-01","updatedAt":"2026-01-02"}';
  const provider = AiProvider(
    id: 'p',
    title: 'demo',
    url: 'https://example.invalid',
    protocol: AiProtocol.openai,
    apiKeys: [AiApiKey(id: 'key', key: 'fake-private')],
    model: 'reader',
    models: ['author/reader'],
  );
  final all = <String, dynamic>{
    'translateService': 'googleWeb',
    'translationServices': ['googleWeb', 'microsoftApi'],
    'fullTextTranslateService': 'microsoftApi',
    'translateFrom': 'Auto',
    'translateTo': 'zh-CN',
    'fullTextTranslateFrom': 'ja',
    'fullTextTranslateTo': 'en',
    'translationRequirements': 'literary',
    'readStyle': BookStyle(fontFamily: family, fontSize: 1.8).toJson(),
    'readTheme':
        '{"paper":"pine","textColor":"ff123456","backgroundColor":"ffabcdef"}',
    'bgimg':
        '{"type":"assets","path":"assets/images/bgimg/bg1.jpg","nightPath":"assets/images/bgimg/bg6.jpg","alignment":"center"}',
    'bgimgFit': 'stretch',
    'font': system,
    'autoAdjustReadingTheme': true,
    'pageTurnStyle': 'slide',
    'pageCurlEnabled': true,
    'pageTurningType': 3,
    'pageTurnMode': 'custom',
    'customPageTurnConfig': '2,3,1,2,3,1,2,3,1',
    'swapPageTurnArea': true,
    'writingMode': 'vertical-rl',
    'textAlignment': 'justify',
    'useBookStyles': false,
    'epubIsolatedExercises': true,
    'readingInfo': jsonEncode(const ReadingInfoModel().toJson()),
    'readingRules': '{"bionicReading":true,"convertChineseMode":"s2t"}',
    'codeHighlightTheme': 'dracula',
    'customCSS': 'p { color: red; }',
    'annotationType': 'underline',
    'annotationColor': 'FF0000',
    'autoMarkSelection': true,
    'bookshelfListView': true,
    'bookshelfFolderStyle': 'grid2x2',
    'sortField': 'title',
    'sortOrder': 'ascending',
    'useOriginalCoverRatio': true,
    'showBookTitleOnDefaultCover': true,
    'showAuthorOnDefaultCover': false,
    'openBookAnimation': true,
    'statisticsDashboardTiles': ['periodSummary', 'topBook'],
    'bottomNavigatorShowStatistics': false,
    'bottomNavigatorShowAI': true,
    'bottomNavigatorShowNote': false,
    'autoHideBottomBar': true,
    'notesLayout': 'journal',
    'notesViewSortField': 'cfi',
    'notesViewSortDirection': 'asc',
    'notesExportMergeChapters': false,
    'notesExportSortField': 'createdTime',
    'notesExportSortDirection': 'desc',
    'showThoughtCounts': false,
    'excerptShareTemplate': 'verticalTemplate',
    'excerptShareFont': system,
    'excerptShareColorIndex': 5,
    'excerptShareBgimgIndex': 7,
    'comicDefaultMode': 'rtl',
    'comicDefaultLayout': 'pair',
    'comicDefaultTrim': true,
    'comicDefaultWidth': 20,
    'pdfConfig':
        const PdfConfig(viewMode: PdfViewMode.facingPages).toJsonString(),
    'aiReadingPersona': 'scholar',
    role: 'editor',
    'aiCustomSystemPrompt': 'short',
    'userPrompts': '[$prompt]',
    'aiPrompt_test': 'test',
    'aiPrompt_ocr': 'ocr',
    'selectedAiService': 'p',
    'aiTranslateProviderId': 'p',
    'aiVisionProviderId': 'p',
    'aiTranslateServiceId': 'p',
    'aiVisionServiceId': 'p',
    for (final k in groups['ai']!)
      if (k.startsWith('aiRoute_')) k: route,
    for (final k in groups['ai']!)
      if (k.startsWith('aiEffort_')) k: 'medium',
    'aiProviders': jsonEncode([provider]),
    catalog: '{"skill":false,"name":"abc","body":"fake-private"}',
    'translateServiceConfig_microsoftApi': '{"api_key":"fake-private"}',
    'localChatScene.followUpRoute': route,
    'aiRoute_followUp': route,
    'localChatScene.searchAgent.web': route,
    'localChatScene.searchAgent.book': route,
    'localReadingMemory.personal.background.config': '{"enabled":true}',
    'localChatBudget.compaction': '{"enabled":true}',
    'autoChatTitles': true,
    'aiShowFollowUpSuggestions': true,
    'useReadingSkills': true,
    'enabledAiTools': ['fake-private'],
    'aiPrompt_notesDigest': 'fake-private',
    'translationMode': 'parallel',
    'bookTranslationModes': '{}',
    'pdfBookConfigs': '{}',
    'autoTranslateSelection': true,
    'enableJsForEpub': true,
    'customCSSEnabled': true,
    'ttsVolume': 1.0,
    'eInkMode': true,
    'awakeTime': 99,
    'bookCoverWidth': 200.0,
    'customStoragePath': 'fake-private',
    'localReadingCache.comicWidth.id': 81,
    'localReadingSync.roles': true,
    'aiPrompt_unrecognized': 'fake-private',
  };

  for (final group in groups.keys) {
    test('$group alone round-trips twice, ignoring unrelated keys and resets',
        () {
      final selected = send(group, all);
      final expected = groups[group]!.difference({
        'aiPrompt_fullTextTranslate',
        'aiPrompt_translate',
        'bookStyle',
      });
      if (group == 'ai') expected.add('aiDefaultModel_p');
      expect(selected.keys, unorderedEquals(expected));
      expect(jsonEncode(selected), isNot(contains('fake-private')));
      final remote = <String, dynamic>{
        ...jsonDecode(jsonEncode(selected)) as Map<String, dynamic>,
        for (final k in all.keys)
          if (!expected.contains(k)) k: null,
      };
      expect(WorkPreferencesCodec.sanitize(group, remote), selected);
      final missing = <String>{};
      final applied = receive(group, remote, all, unavailable: missing);
      expect(missing, isEmpty);
      expect(applied.keys, unorderedEquals(expected));
      final again = send(group, applied);
      expect(again, selected);
      expect(receive(group, again, applied..[catalog] = all[catalog]),
          containsPair(expected.first, applied[expected.first]));
      expect(
          receive(group, {expected.first: null}, all), {expected.first: null});
      expect(receive(group, {}, all), isEmpty);
      for (final key in expected) {
        expect(
            groups.keys
                .where((name) => WorkPreferencesCodec.matchesKey(name, key)),
            [group]);
        expect(
            () => receive(
                group,
                {
                  key: {'private': 'fake-private'}
                },
                all),
            throwsA(isA<FormatException>().having((e) => e.toString(),
                'message', isNot(contains('fake-private')))),
            reason: key);
      }
    });
  }

  test(
      'style reads legacy values, preserves unrelated fields and survives reload',
      () async {
    final old = jsonEncode({
      'fontSize': 2,
      'lineHeight': '1.9',
      'fontWeight': 700,
      'letterSpacing': 'NaN',
      'maxColumnCount': '2',
      'headingFontSize': 1.25,
      'columnThreshold': 'Infinity',
      'fontFamily': family,
      'sideMargin': false,
      'paragraphSpacing': 'bad',
      'bottomMargin': '80.5'
    });
    final style = BookStyle.fromJson(old);
    final brokenName =
        r'{"fontFamily":"Serif "A"\书体","fontWeight":700,"fontSize":2}';
    expect(BookStyle.fromJson(brokenName).fontFamily, family);
    expect(BookStyle.fromJson(brokenName).fontSize, 2);
    expect(send('reading', {'readStyle': '{', 'pageTurnStyle': 'slide'}),
        {'pageTurnStyle': 'slide'});
    expect(style.fontSize, 2.0);
    expect(style.fontWeight, 700.0);
    expect(style.lineHeight, 1.9);
    expect(style.maxColumnCount, 2);
    expect(style.headingFontSize, 1.25);
    expect(style.bottomMargin, 80.5);
    expect(style.letterSpacing, BookStyle().letterSpacing);
    expect(style.columnThreshold, BookStyle().columnThreshold);
    expect(style.fontFamily, family);
    expect(BookStyle.fromJson(style.toJson()).toMap(), style.toMap());
    for (final broken in ['[]', 'null', '{']) {
      expect(BookStyle.fromJson(broken).toMap(), BookStyle().toMap());
    }
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await Prefs().saveBookStyleToPrefs(style);
    await Prefs().prefs.reload();
    expect(Prefs().bookStyle.toMap(), style.toMap());
    final wire = send('reading', {'bookStyle': old});
    final patch = receive('reading', wire,
        {'readStyle': BookStyle(sideMargin: 13, paragraphSpacing: 2).toJson()});
    final updated = BookStyle.fromJson(patch['readStyle']);
    expect(updated.sideMargin, 13);
    expect(updated.paragraphSpacing, 2);
    expect(updated.fontSize, 2);
    expect(updated.fontFamily, family);
  });

  test('legacy requirements migrate only when no explicit reset exists', () {
    final old = {
      'aiPrompt_fullTextTranslate': '  previous  ',
      'aiPrompt_translate': 'second',
      'fullTextTranslateService': 'microsoft',
      'fullTextTranslateFrom': 'auto'
    };
    expect(send('translation', old), {
      'translationRequirements': 'previous',
      'fullTextTranslateService': 'microsoftApi',
      'fullTextTranslateFrom': 'Auto'
    });
    expect(
        send('translation', {...old, 'translationRequirements': ''})[
            'translationRequirements'],
        '');
    expect(send('ai', old), isEmpty);
    expect(
        WorkPreferencesCodec.missingResources(
            'translation', send('translation', old), {}),
        {'fullTextTranslateService'});
  });

  test('invalid enum, index, range or nested records never reach real getters',
      () {
    for (final entry in <String, dynamic>{
      'readingRules': '{"bionicReading":true,"convertChineseMode":"bad"}',
      'readingInfo': '{"header":{"fontSize":-5}}',
      'pageTurningType': 5,
      'customPageTurnConfig': '1,3',
      'pageTurnStyle': 'unrecognized',
      'bgimgFit': 'unknown',
      'textAlignment': 'unknown',
      'statisticsDashboardTiles': ['bad'],
      'annotationColor': 'x',
      'excerptShareColorIndex': 6,
      'excerptShareBgimgIndex': 8,
      'comicDefaultWidth': 19,
      'comicDefaultLayout': 'rtl',
      'pdfConfig': '{"manualCropPercent":1.5}',
      'aiRoute_chat': '{"model":"bad"}',
      'aiDefaultModel_p': '',
      'aiEffort_chat': 'bad',
      'fullTextTranslateService': 'googleWeb',
    }.entries) {
      final group = groups.keys
          .singleWhere((g) => WorkPreferencesCodec.matchesKey(g, entry.key));
      expect(() => receive(group, {entry.key: entry.value}, {}),
          throwsFormatException,
          reason: entry.key);
    }
    final pdf = receive('comicPdf',
        {'pdfConfig': '{"manualCropPercent":0.2,"key":"fake-private"}'}, {});
    expect(jsonEncode(pdf), isNot(contains('fake-private')));
    expect(PdfConfig.fromJsonString(pdf['pdfConfig']).rightCropPercent, 0.2);
  });

  test('local resources are opaque and applied only when installed', () async {
    final old = documentPath;
    final tmp = await Directory.systemTemp.createTemp('work-pref-');
    documentPath = tmp.path;
    addTearDown(() async {
      documentPath = old;
      await tmp.delete(recursive: true);
    });
    final source = {
      'font': jsonEncode({
        'label': 'fake-private',
        'name': 'customFont1',
        'path': r'C:\fake-private\custom.ttf'
      }),
      'bgimg': jsonEncode({
        'type': 'localFile',
        'path': '/fake-private/day.jpg',
        'nightPath': '/fake-private/night.jpg',
        'alignment': 'center'
      }),
      'readTheme': jsonEncode({
        'backgroundColor': 'ff111111',
        'textColor': 'ff222222',
        'id': 8,
        'backgroundImagePath': '/fake-private/day.jpg'
      }),
      'readingInfo': jsonEncode({
        'headerLeft': 'time',
        'footerRight': 'chapterTitle',
        'key': 'fake-private'
      }),
      'customCSS': 'p{background:url(file:///fake-private/a.png)}',
      'readStyle':
          '{"fontSize":2,"fontFamily":"C:\\\\fake-private","key":"fake-private"}',
    };
    final wire = send('reading', source);
    expect(jsonEncode(wire), isNot(contains('fake-private')));
    expect(WorkPreferencesCodec.sanitize('reading', wire), wire);
    expect(jsonEncode(wire), isNot(contains('custom.ttf')));
    expect(jsonEncode(wire), isNot(contains('day.jpg')));
    expect(wire.containsKey('customCSS'), isFalse);
    final missing = <String>{};
    final patch =
        receive('reading', wire, {'font': system}, unavailable: missing);
    expect(missing, {'font', 'bgimg'});
    expect(patch.containsKey('font'), isFalse);
    expect(patch.containsKey('bgimg'), isFalse);
    expect(jsonDecode(patch['readingInfo'])['header']['left'], 'time');
    await getFontDir().create();
    await getBgimgDir().create();
    await File(getBasePath('font/custom.ttf')).writeAsString('sample');
    await File(getBasePath('bgimg/day.jpg')).writeAsString('sample');
    expect(
        WorkPreferencesCodec.missingResources('reading', wire, {}), {'bgimg'});
    await File(getBasePath('bgimg/night.jpg')).writeAsString('sample');
    final installed = receive('reading', wire, {});
    expect(jsonDecode(installed['font'])['path'], 'custom.ttf');
    expect(jsonDecode(installed['bgimg'])['nightPath'], 'night.jpg');
    expect(send('reading', installed), wire);
  });

  test('a missing model cannot borrow the local default, keys or roles',
      () async {
    final local = {'aiProviders': all['aiProviders'], 'selectedAiService': 'p'};
    final source = {
      'aiRoute_chat':
          '{"providerId":"p","model":"missing","key":"fake-private"}',
      role: 'editor',
      'aiDefaultModel_p': 'missing'
    };
    final missing = <String>{};
    final patch = receive('ai', source, local, unavailable: missing);
    expect(missing, {'aiRoute_chat', 'aiDefaultModel_p', role});
    expect(patch.containsKey(role), isFalse);
    expect(jsonEncode(patch), isNot(contains('fake-private')));
    SharedPreferences.setMockInitialValues({...local, ...patch});
    await Prefs().initPrefs();
    expect(resolveAiProvider([provider], AiScenario.chat), isNull);
    expect(resolveAiProvider([provider], AiScenario.inline), isNull);
    expect(send('ai', {...local, ...patch})['aiDefaultModel_p'], 'missing');
    expect(receive('ai', {'aiRoute_chat': '', 'aiEffort_chat': ''}, local),
        {'aiRoute_chat': '', 'aiEffort_chat': ''});
  });

  test('only removals in the current account suppress a service', () {
    expect(send('ai', all, removedProviders: {'p'}),
        isNot(contains('aiDefaultModel_p')));
    expect(send('ai', all), containsPair('aiDefaultModel_p', 'reader'));
    final wire = send('translation', all, removedTranslations: {'googleWeb'});
    expect(wire['translationServices'], ['microsoftApi']);
    final missing = <String>{};
    receive('translation', wire, all,
        unavailable: missing, removedTranslations: {'googleWeb'});
    expect(missing, {'translateService'});
  });

  test('nested prompt flags stay local and new prompts start inactive', () {
    final withTools = jsonEncode([
      {
        ...jsonDecode(prompt) as Map,
        'enabled': true,
        'allowTool': true,
        'credential': 'fake-private'
      }
    ]);
    final wire = send('ai', {'userPrompts': withTools});
    for (final forbidden in ['enabled', 'allowTool', 'fake-private']) {
      expect(jsonEncode(wire), isNot(contains(forbidden)));
    }
    for (final hasLocal in [false, true]) {
      final fields = receive('ai', {'userPrompts': withTools},
          {if (hasLocal) 'userPrompts': withTools});
      final item = (jsonDecode(fields['userPrompts']) as List).single;
      expect(item['enabled'], hasLocal);
      expect(item['allowTool'], hasLocal);
      expect(item.containsKey('credential'), isFalse);
    }
  });
}
