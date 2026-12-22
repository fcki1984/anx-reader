import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/bookshelf/settings_source_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _all = {
  SourceGroup.general,
  SourceGroup.models,
  SourceGroup.translation,
  SourceGroup.appearance,
};
Map<String, dynamic> _value(String text) => {'type': 'string', 'value': text};

SettingsSourceView _view({
  String? source,
  Set<SourceGroup> paused = const {},
  String revision = 'private-etag',
  Set<SourceGroup> allowed = _all,
  bool emptyLocal = false,
  String desktopName = 'Desktop',
}) =>
    SettingsSourceView(
      localId: 'tablet',
      sourceId: source,
      devices: [
        SourceDevice(
            id: 'tablet',
            name: 'Tablet',
            uploadedAt: null,
            supported: true,
            values: emptyLocal
                ? {}
                : {
                    'locale': _value('en'),
                    'pageTurnStyle': _value('slide'),
                    'aiDefaultModel_test': _value('old-model'),
                    'translateService': _value('microsoftApi'),
                  }),
        SourceDevice(
            id: 'phone',
            name: 'Phone',
            uploadedAt: DateTime(2026, 12, 12, 15, 45),
            supported: true,
            values: {
              'pageTurnStyle': _value('slide'),
              'pageCurlEnabled': {'type': 'bool', 'value': true},
              'readTheme': _value(
                  '{"paper":"pine","backgroundImagePath":"private-path"}'),
              'aiDefaultModel_test': _value('new-model'),
              'aiRoute_chat': _value(''),
              'translateService': _value('deepl'),
              'aiProviders': _value('private-key'),
              'translateServiceConfig_deepl': _value('private-key'),
            }),
        SourceDevice(
            id: 'desktop',
            name: desktopName,
            uploadedAt: DateTime(2026, 12, 10),
            supported: true,
            values: {
              'pageTurnStyle': _value('scroll'),
              'locale': _value('fr'),
            }),
        SourceDevice(
          id: 'old',
          name: 'Legacy',
          uploadedAt: DateTime(2024, 1, 21),
          values: {'pageTurnStyle': _value('noAnimation')},
          supported: false,
        ),
        const SourceDevice(
          id: 'empty',
          name: 'Follower',
          uploadedAt: null,
          values: {},
          supported: true,
        ),
      ],
      allowed: allowed,
      paused: paused,
      revision: revision,
    );

class _FakeSync extends Notifier<SyncStateModel> implements Sync {
  SettingsSourceView view = _view();
  int reads = 0;
  int names = 0;
  Object? failure;
  Future<SettingsSourceView>? loading;
  SettingsSourceView? conflict;
  final saves =
      <({SettingsSourceView preview, String? id, Set<SourceGroup> paused})>[];

  @override
  SyncStateModel build() => Sync.initialState;

  @override
  Future<String?> settingsSourceName() async {
    names++;
    return view.devices.where((d) => d.id == view.sourceId).firstOrNull?.name;
  }

  @override
  Future<SettingsSourceView> previewSettingsSource() async {
    reads++;
    if (failure != null) throw failure!;
    return await loading ?? view;
  }

  @override
  Future<void> saveSettingsSource(SettingsSourceView preview,
      {required String? sourceId, required Set<SourceGroup> paused}) async {
    saves.add((preview: preview, id: sourceId, paused: paused));
    if (conflict != null) {
      view = conflict!;
      conflict = null;
      throw const SyncPreconditionFailedException('private-path');
    }
    if (failure != null) throw failure!;
    view = _view(source: sourceId, paused: paused);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late final prefs = Prefs();
  late _FakeSync sync;

  void login(String user) => prefs.setSyncInfo(SyncProtocol.webdav, {
        'url': 'https://reader.invalid/private-path',
        'username': user,
        'password': 'private-password',
      });

  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh', 'CN'));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await prefs.initPrefs();
    login('Alice');
    prefs.saveWebdavStatus(true);
    prefs.syncGeneralSettings = true;
    prefs.syncAppearanceSettings = true;
    sync = _FakeSync();
  });

  Future<L10n> show(WidgetTester tester,
      {Locale locale = const Locale('zh', 'CN'), bool narrow = false}) async {
    if (narrow) {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(ProviderScope(
      overrides: [syncProvider.overrideWith(() => sync)],
      child: MaterialApp(
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        locale: locale,
        theme: ThemeData(
            colorScheme: ReaderPalette.scheme(Color(ReaderPalette.pine.seed),
                narrow ? Brightness.dark : Brightness.light,
                oled: false)),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(narrow ? 1.3 : 1)),
          child: child!,
        ),
        home: const Scaffold(
            body: SingleChildScrollView(child: SettingsSourceTile())),
      ),
    ));
    await tester.pumpAndSettle();
    return L10n.of(tester.element(find.byType(SettingsSourceTile)));
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  Finder device(String id) => find.byKey(ValueKey('source-$id'));
  Finder follow(String group) => find.byKey(ValueKey('follow-$group'));

  testWidgets('new groups follow independently with old sync disabled',
      (tester) async {
    prefs.syncGeneralSettings = false;
    prefs.syncAppearanceSettings = false;
    final access = PreferenceAccess.current();
    await access.setEnabled(PreferenceGroup.narration, true);
    await access.setEnabled(PreferenceGroup.search, true);
    const groups = {PreferenceGroup.narration, PreferenceGroup.search};
    sync.view = SettingsSourceView(
      localId: 'tablet',
      sourceId: 'phone',
      devices: const [
        SourceDevice(
            id: 'tablet',
            name: 'Tablet',
            uploadedAt: null,
            supported: true,
            values: {},
            preferenceCounts: {PreferenceGroup.search: 1}),
        SourceDevice(
            id: 'phone',
            name: 'Phone',
            uploadedAt: null,
            supported: true,
            values: {},
            preferenceCounts: {
              PreferenceGroup.narration: 2
            },
            comparison: {
              PreferenceGroup.narration: {
                'onlineTtsConfig_openai': {
                  'value': 'https://audio.example:8443'
                }
              }
            }),
      ],
      allowed: const {},
      paused: const {},
      preferenceGroups: groups,
      followed: groups,
      revision: 'etag',
    );
    final t = await show(tester, narrow: true);
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.text(t.syncSourceFollowCount(2)), findsOneWidget);
    expect(find.text(t.syncSourceMissing), findsOneWidget);
    expect(find.textContaining('${t.syncPreferenceItems} · 2'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('preview-narration-phone')));
    expect(find.textContaining('https://audio.example:8443'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('follow-preference-search')));
    expect(find.text(t.syncSourceFollowCount(1)), findsOneWidget);
    await tap(tester, find.text(t.syncSourceSave));
    expect(sync.saves.single.preview.selectedFollowing,
        {PreferenceGroup.narration});
    expect(sync.saves.single.paused, isEmpty);
  });

  testWidgets(
      'layout comparison shows effective page turns and missing font fallback',
      (tester) async {
    prefs.syncGeneralSettings = false;
    prefs.syncAppearanceSettings = false;
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, true);
    const groups = {PreferenceGroup.reading};
    sync.view = SettingsSourceView(
      localId: 'tablet',
      sourceId: 'phone',
      allowed: const {},
      paused: const {},
      preferenceGroups: groups,
      followed: groups,
      revision: 'etag',
      devices: const [
        SourceDevice(
            id: 'tablet',
            name: 'Tablet',
            uploadedAt: null,
            supported: true,
            values: {},
            comparison: {
              PreferenceGroup.reading: {
                'pageTurnStyle': {'value': 'slide'}
              }
            }),
        SourceDevice(
            id: 'phone',
            name: 'Phone',
            uploadedAt: null,
            supported: true,
            values: {},
            preferenceCounts: {
              PreferenceGroup.reading: 3
            },
            comparison: {
              PreferenceGroup.reading: {
                'pageTurnStyle': {'value': 'scroll'},
                'readTheme': {
                  'value':
                      '{"paper":"pine","textColor":"FF244238","backgroundColor":"FFF6F9F6"}'
                }
              }
            },
            unavailable: {
              PreferenceGroup.reading: {'font'}
            }),
      ],
    );
    final t = await show(tester, narrow: true);
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.textContaining(t.syncPreferenceMissing), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('preview-reading-phone')));
    expect(find.textContaining('${t.slide} → ${t.scroll}'), findsOneWidget);
    expect(find.textContaining('→ ${t.syncSourceKeep}'), findsOneWidget);
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('preview-paper-ink')))
            .style
            ?.color,
        const Color(0xFF244238));
    await tap(tester, find.byKey(const ValueKey('follow-preference-reading')));
    expect(find.textContaining(t.syncPreferenceMissing), findsNothing);
    expect(sync.saves, isEmpty);
  });

  testWidgets('only configured v2 accounts with permission load a preview',
      (tester) async {
    prefs.syncGeneralSettings = false;
    prefs.syncAppearanceSettings = false;
    final t = await show(tester);
    expect(find.text(t.syncSourcePermission), findsOneWidget);
    await tester.tap(find.text(t.syncSourceTitle));
    await tester.pumpAndSettle();
    expect(find.byType(PreferenceSyncPage), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(sync.names, 0);
    expect(sync.reads, 0);
    prefs.syncGeneralSettings = true;
    await tester.pumpAndSettle();
    expect(find.text(t.syncSourceNotSet), findsOneWidget);
    expect(sync.reads, 0);
    prefs.saveWebdavStatus(false);
    await tester.pumpAndSettle();
    expect(find.text(t.syncSourceTitle), findsNothing);
    prefs.saveWebdavStatus(true);
    prefs.setSyncInfo(SyncProtocol.webdav, null);
    await tester.pumpAndSettle();
    expect(find.text(t.syncSourceTitle), findsNothing);
    expect(sync.reads, 0);
  });

  testWidgets(
      'phone preview shows before and after without secrets, pauses a group and saves once',
      (tester) async {
    final t = await show(tester, narrow: true);
    await tap(tester, find.text(t.syncSourceTitle));
    expect(sync.reads, 1);
    expect(find.text(t.syncSourcePick), findsOneWidget);
    expect(find.text(t.syncSourceOld), findsOneWidget);
    expect(find.text(t.syncSourceSetThere), findsOneWidget);
    expect(tester.widget<InkWell>(device('old')).onTap, isNull);
    expect(tester.widget<InkWell>(device('empty')).onTap, isNull);
    final dates = MaterialLocalizations.of(tester.element(device('phone')));
    final date = dates.formatCompactDate(DateTime(2026, 12, 12));
    expect(find.textContaining(date), findsOneWidget);
    await tap(tester, device('phone'));
    expect(find.text(t.syncSourceCompare), findsOneWidget);
    expect(find.text(t.syncSourceFollowCount(4)), findsOneWidget);
    expect(find.textContaining(t.syncSourceMissing), findsOneWidget);
    expect(find.textContaining('old-model → new-model'), findsOneWidget);
    expect(
        find.textContaining('${t.slide} → ${t.pageTurnCurl}'), findsOneWidget);
    expect(find.textContaining('DeepL'), findsOneWidget);
    expect(find.text(t.syncSourcePeers), findsOneWidget);
    expect(find.textContaining('Desktop · Follower'), findsOneWidget);
    expect(find.text(t.syncSourceUpgrade), findsOneWidget);
    expect(find.text(t.syncSourceLimits), findsOneWidget);
    expect(find.text(t.syncSourceFollowHint), findsOneWidget);
    for (final finder in find.text(t.syncSourceDetails).evaluate().toList()) {
      await tap(tester, find.byWidget(finder.widget));
    }
    expect(find.textContaining(t.pageTurnCurl), findsWidgets);
    expect(find.textContaining(t.uiPine), findsOneWidget);
    expect(find.textContaining(t.aiSceneGlobal), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    await tap(tester, follow('appearance'));
    expect(find.text(t.syncSourceFollowCount(3)), findsOneWidget);
    expect(find.textContaining(t.syncSourceKeep), findsWidgets);
    await tap(tester, find.text(t.syncSourceFollow('Phone')));
    expect(sync.saves.single.id, 'phone');
    expect(sync.saves.single.paused, {SourceGroup.appearance});
    expect(sync.saves.single.preview.revision, 'private-etag');
    expect(find.text(t.syncSourceCurrent('Phone')), findsOneWidget);
    expect(prefs.syncAiApiKeys, isFalse);
  });

  testWidgets(
      'a follower may pause everything or resume without changing the source',
      (tester) async {
    prefs.syncGeneralSettings = false;
    sync.view = _view(source: 'phone', allowed: {SourceGroup.appearance});
    final t = await show(tester, locale: const Locale('en'));
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.byType(Checkbox), findsOneWidget);
    expect(find.textContaining('new-model'), findsNothing);
    await tap(tester, follow('appearance'));
    await tap(tester, find.text(t.syncSourceSave));
    expect(sync.saves.single.id, 'phone');
    expect(sync.saves.single.paused, {SourceGroup.appearance});
    sync.view = _view(
        source: 'phone',
        allowed: {SourceGroup.appearance},
        paused: {SourceGroup.appearance});
    await tap(tester, find.text(t.syncSourceTitle));
    expect(tester.widget<Checkbox>(follow('appearance')).value, isFalse);
    await tap(tester, follow('appearance'));
    await tap(tester, find.text(t.syncSourceSave));
    expect(sync.saves.last.paused, isEmpty);
    expect(sync.saves.last.id, 'phone');
  });

  testWidgets(
      'switch and removal require separate confirmation, including a new empty local source',
      (tester) async {
    sync.view = _view(source: 'phone', emptyLocal: true);
    final t = await show(tester, locale: const Locale('zh', 'TW'));
    await tap(tester, find.text(t.syncSourceTitle));
    await tap(tester, device('tablet'));
    expect(find.text(t.syncSourceProvides), findsOneWidget);
    expect(find.byType(Checkbox), findsNWidgets(4));
    await tap(tester, follow('appearance'));
    await tap(tester, find.text(t.syncSourceSetHere));
    expect(find.textContaining('Phone'), findsWidgets);
    expect(find.text(t.syncSourceSwitchEffect), findsOneWidget);
    await tap(tester, find.text(t.commonCancel));
    expect(sync.saves, isEmpty);
    await tap(tester, find.text(t.syncSourceSetHere));
    await tap(tester, find.text(t.syncSourceSwitch));
    expect(sync.saves.single.id, 'tablet');
    expect(sync.saves.single.paused, {SourceGroup.appearance});
    await tap(tester, find.text(t.syncSourceTitle));
    await tap(tester, find.text(t.syncSourceRemove));
    expect(find.text(t.syncSourceRemoveEffect), findsOneWidget);
    await tap(tester, find.text(t.commonCancel));
    expect(sync.saves, hasLength(1));
    await tap(tester, find.text(t.syncSourceRemove));
    await tap(tester, find.widgetWithText(FilledButton, t.syncSourceRemove));
    expect(sync.saves.last.id, isNull);
    expect(find.text(t.syncSourceNotSet), findsOneWidget);
  });

  testWidgets(
      'a current source with no values still allows pausing and later recovery',
      (tester) async {
    sync.view = _view(source: 'empty');
    final t = await show(tester, locale: const Locale('zh'));
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.text(t.syncSourceUnavailable), findsOneWidget);
    expect(find.textContaining(t.syncSourceMissing), findsWidgets);
    await tap(tester, follow('appearance'));
    await tap(tester, find.text(t.syncSourceSave));
    expect(sync.saves.single.id, 'empty');
    expect(sync.saves.single.paused, {SourceGroup.appearance});
  });

  testWidgets(
      'same device names keep distinct choices and switch by installation ID',
      (tester) async {
    sync.view = _view(source: 'phone', desktopName: 'Phone');
    final t = await show(tester, locale: const Locale('en'));
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.textContaining('Phone · phone'), findsWidgets);
    expect(find.textContaining('Phone · desktop'), findsWidgets);
    await tap(tester, device('desktop'));
    await tap(tester, find.text(t.syncSourceFollow('Phone · desktop')));
    expect(find.text('Switch from Phone · phone to Phone · desktop?'),
        findsOneWidget);
    await tap(tester, find.text(t.syncSourceSwitch));
    expect(sync.saves.single.id, 'desktop');
  });

  testWidgets('412 refreshes the winner without an unconditional retry',
      (tester) async {
    sync.view = _view(source: 'phone');
    sync.conflict = _view(source: 'desktop', revision: 'new-version');
    final t = await show(tester, locale: const Locale('en'));
    await tap(tester, find.text(t.syncSourceTitle));
    await tap(tester, device('tablet'));
    await tap(tester, find.text(t.syncSourceSetHere));
    expect(find.text('Switch from Phone to Tablet?'), findsOneWidget);
    await tap(tester, find.text(t.syncSourceSwitch));
    expect(sync.reads, 2);
    expect(sync.saves, hasLength(1));
    expect(find.text(t.syncSourceChanged), findsOneWidget);
    expect(find.textContaining(t.scroll), findsWidgets);
    expect(find.textContaining('private-'), findsNothing);
    await tap(tester, follow('appearance'));
    await tap(tester, find.text(t.syncSourceSave));
    expect(sync.saves.last.id, 'desktop');
    expect(sync.saves.last.preview.revision, 'new-version');
  });

  testWidgets(
      'offline and missing-source previews preserve settings until a fresh decision',
      (tester) async {
    sync.failure = StateError('private-password');
    final t = await show(tester);
    await tap(tester, find.text(t.syncSourceTitle));
    expect(find.text(t.syncSourceLoadFailed), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    sync.failure = null;
    sync.view = _view(source: 'lost');
    await tap(tester, find.text(t.commonRefresh));
    expect(find.text(t.syncSourceUnavailable), findsOneWidget);
    expect(sync.saves, isEmpty);
    await tap(tester, device('phone'));
    await tap(tester, find.text(t.syncSourceFollow('Phone')));
    sync.failure = StateError('private-password');
    await tap(tester, find.text(t.syncSourceSwitch));
    expect(find.text(t.syncSourceLoadFailed), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(sync.saves, hasLength(1));
    expect(sync.view.sourceId, 'lost');
  });

  for (final (locale, expected) in const [
    (Locale('en'), 'Your existing sync settings are preserved.'),
    (Locale('zh'), '不能安全指定主设备。已有同步设置保留。'),
    (Locale('zh', 'CN'), '不能安全指定主设备。已有同步设置保留。'),
    (Locale('zh', 'TW'), '無法安全指定主裝置。現有同步設定會保留。'),
  ]) {
    testWidgets(
        'unsupported WebDAV keeps the source on preview and save ($locale)',
        (tester) async {
      final original =
          _view(source: 'phone', paused: {SourceGroup.translation});
      sync.view = original;
      sync.failure = UnsupportedError('private-path');
      final t = await show(tester, locale: locale, narrow: true);
      expect(t.syncSourceUnsupported, contains(expected));
      await tap(tester, find.text(t.syncSourceTitle));
      expect(find.text(t.syncSourceUnsupported), findsOneWidget);
      expect(find.text(t.syncSourceLoadFailed), findsNothing);
      expect(find.textContaining('private-'), findsNothing);
      expect(sync.saves, isEmpty);

      sync.failure = null;
      await tap(tester, find.text(t.commonRefresh));
      await tap(tester, device('tablet'));
      await tap(tester, find.text(t.syncSourceSetHere));
      sync.failure = UnsupportedError('private-password');
      await tap(tester, find.text(t.syncSourceSwitch));
      expect(find.text(t.syncSourceUnsupported), findsOneWidget);
      expect(find.text(t.syncSourceChanged), findsNothing);
      expect(find.textContaining('private-'), findsNothing);
      expect(sync.reads, 2);
      expect(sync.saves, hasLength(1));
      expect(sync.view, same(original));

      sync.failure = null;
      await tap(tester, find.text(t.commonRefresh));
      expect(tester.widget<Checkbox>(follow('translation')).value, isFalse);
      expect(find.textContaining('Phone · ${t.syncSourcePrimaryTag}'),
          findsOneWidget);
      expect(sync.saves, hasLength(1));
    });
  }

  testWidgets(
      'changing account during a dialog hides both previews and rejects the action',
      (tester) async {
    sync.view = _view(source: 'phone');
    final t = await show(tester);
    await tap(tester, find.text(t.syncSourceTitle));
    await tap(tester, device('desktop'));
    await tap(tester, find.text(t.syncSourceFollow('Desktop')));
    expect(find.text(t.syncSourceSwitch), findsOneWidget);
    login('Bob');
    await tester.pumpAndSettle();
    expect(find.text(t.syncSourceLocalChanged), findsWidgets);
    expect(find.text(t.syncSourceSwitch), findsNothing);
    expect(find.text('Phone'), findsNothing);
    expect(find.text('Desktop'), findsNothing);
    await tap(tester, find.text(t.commonCancel));
    expect(sync.saves, isEmpty);
    expect(find.text(t.syncSourceChoose), findsNothing);
  });

  testWidgets(
      'a late response after permission revocation and re-enabling is ignored',
      (tester) async {
    final delayed = Completer<SettingsSourceView>();
    sync.loading = delayed.future;
    final t = await show(tester);
    await tester.tap(find.text(t.syncSourceTitle));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(sync.reads, 1);
    prefs.syncAppearanceSettings = false;
    prefs.syncAppearanceSettings = true;
    delayed.complete(sync.view);
    await tester.pumpAndSettle();
    expect(find.text(t.syncSourceLocalChanged), findsOneWidget);
    expect(find.text('Phone'), findsNothing);
    expect(sync.saves, isEmpty);
  });
}
