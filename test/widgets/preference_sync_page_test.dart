import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Issue {
  int? applied;
  late final value =
      PreferenceIssue(PreferenceGroup.credentials, 'Gateway', options, resolve);
  List<String> options = [
    'Phone\nfirst.example.org',
    'Desktop\nsecond.example.org'
  ];
  bool fail = false;

  Future<void> resolve(int index) async {
    if (fail) throw StateError('secret-message');
    applied = index;
  }
}

void main() {
  void login(String user) => Prefs().setSyncInfo(SyncProtocol.webdav, {
        'url': 'https://reader.invalid/private-folder?token=hidden',
        'username': user,
        'password': 'secret-message',
      });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    login('Alice');
    Prefs().saveWebdavStatus(true);
    Prefs().syncV2Enabled = true;
  });

  Future<L10n> mount(WidgetTester tester, {_Issue? issue}) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        preferenceIssuesProvider.overrideWith((ref) async => [
              if (issue != null && issue.applied == null) issue.value,
            ]),
      ],
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        theme: ThemeData.dark(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(1.3)),
          child: child!,
        ),
        home: issue == null
            ? const PreferenceSyncPage()
            : Scaffold(
                body: Consumer(builder: (context, ref, _) {
                  final items = ref.watch(preferenceIssuesProvider);
                  return ListView(children: [
                    for (final item
                        in items.asData?.value ?? <PreferenceIssue>[])
                      PreferenceReview(issue: item, busy: false),
                  ]);
                }),
              ),
      ),
    ));
    await tester.pumpAndSettle();
    return L10n.of(tester.element(find.byType(Scaffold).first));
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  Finder tile(String name) => find.byKey(ValueKey('preference-$name'));

  testWidgets('a single new group works without general or appearance sync',
      (tester) async {
    final t = await mount(tester);
    expect(find.textContaining('reader.invalid'), findsOneWidget);
    expect(find.textContaining('private-folder'), findsNothing);
    expect(find.textContaining('secret-message'), findsNothing);
    expect(find.textContaining('hidden'), findsNothing);
    expect(find.text(t.syncSecretsGroup), findsNothing);
    final access = PreferenceAccess.current();
    expect(syncPreferenceGroups.where(access.enabled), isEmpty);
    await tap(tester, tile('search'));
    expect(PreferenceAccess.current().enabled(PreferenceGroup.search), isTrue);
    expect(PreferenceAccess.current().includeServiceKeys, isFalse);
    await tester.scrollUntilVisible(tile('keys'), 180,
        scrollable: find.byType(Scrollable).first);
    await tap(tester, tile('keys'));
    expect(PreferenceAccess.current().includeServiceKeys, isTrue);
    expect(Prefs().syncAiApiKeys, isFalse);
    login('Bob');
    await tester.pumpAndSettle();
    expect(PreferenceAccess.current().includeServiceKeys, isFalse);
    expect(PreferenceAccess.current().enabled(PreferenceGroup.search), isFalse);
    login('Alice');
    await tester.pumpAndSettle();
    expect(PreferenceAccess.current().includeServiceKeys, isTrue);
    expect(PreferenceAccess.current().enabled(PreferenceGroup.search), isTrue);
  });

  testWidgets('previous scope can be kept, stopped or expanded explicitly',
      (tester) async {
    Prefs().syncGeneralSettings = true;
    final t = await mount(tester);
    final narration = tile('narration');
    await tap(tester, narration);
    expect(find.textContaining(t.syncPreferenceOldNarration), findsOneWidget);
    await tap(tester, find.text(t.commonCancel));
    expect(PreferenceAccess.current().inherited(PreferenceGroup.narration),
        isTrue);
    await tap(tester, narration);
    await tap(tester, find.text(t.syncPreferenceDisableGroup));
    expect(PreferenceAccess.current().inherited(PreferenceGroup.narration),
        isFalse);
    expect(
        PreferenceAccess.current().enabled(PreferenceGroup.narration), isFalse);
    await tap(tester, narration);
    expect(
        PreferenceAccess.current().enabled(PreferenceGroup.narration), isTrue);
    expect(PreferenceAccess.current().includeServiceKeys, isFalse);
  });

  testWidgets('a previous account cannot confirm a new scope after returning',
      (tester) async {
    Prefs().syncGeneralSettings = true;
    final t = await mount(tester);
    await tap(tester, tile('narration'));
    login('Bob');
    login('Alice');
    await tester.pumpAndSettle();
    expect(find.text(t.syncLegacyChanged), findsOneWidget);
    expect(find.text(t.syncPreferenceEnableGroup), findsNothing);
    await tap(tester, find.text(t.commonCancel));
    await tap(tester, tile('narration'));
    await tap(tester, find.text(t.syncPreferenceEnableGroup));
    expect(
        PreferenceAccess.current().enabled(PreferenceGroup.narration), isTrue);
    expect(PreferenceAccess.current().includeServiceKeys, isFalse);
  });

  testWidgets(
      'review waits for an explicit choice and refreshes after applying',
      (tester) async {
    final issue = _Issue();
    final t = await mount(tester, issue: issue);
    await tap(tester, find.text(t.syncSecretsGroup));
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    await tap(tester, find.text(t.thoughtReviewLater));
    expect(issue.applied, isNull);
    await tap(tester, find.text(t.syncSecretsGroup));
    await tap(tester, find.textContaining('second.example.org'));
    await tap(tester, find.text(t.syncReadingChoose));
    expect(issue.applied, 1);
    expect(find.text(t.syncSecretsGroup), findsNothing);
  });

  testWidgets('reviews expire after changing accounts or a failed resolution',
      (tester) async {
    final issue = _Issue()..fail = true;
    final t = await mount(tester, issue: issue);
    await tap(tester, find.text(t.syncSecretsGroup));
    await tap(tester, find.textContaining('first.example.org'));
    await tap(tester, find.text(t.syncReadingChoose));
    expect(find.text(t.syncReadingStale), findsOneWidget);
    expect(find.textContaining('secret-message'), findsNothing);
    await tap(tester, find.text(t.thoughtReviewLater));
    await tap(tester, find.text(t.syncSecretsGroup));
    login('Bob');
    login('Alice');
    await tester.pumpAndSettle();
    expect(find.textContaining('first.example.org'), findsNothing);
    expect(find.text(t.syncReadingChoose), findsNothing);
    expect(issue.applied, isNull);
  });

  testWidgets('reviews expire if key permission is revoked then restored',
      (tester) async {
    Prefs().syncGeneralSettings = true;
    Prefs().syncAiApiKeys = true;
    final issue = _Issue();
    final t = await mount(tester, issue: issue);
    await tap(tester, find.text(t.syncSecretsGroup));
    await tap(tester, find.textContaining('second.example.org'));
    Prefs().syncAiApiKeys = false;
    Prefs().syncAiApiKeys = true;
    await tester.pumpAndSettle();
    expect(find.text(t.syncReadingStale), findsOneWidget);
    expect(find.textContaining('second.example.org'), findsNothing);
    expect(find.text(t.syncReadingChoose), findsNothing);
    expect(issue.applied, isNull);
  });

  testWidgets('missing resources have an explanation and no selection action',
      (tester) async {
    final t = await mount(tester, issue: _Issue()..options = []);
    expect(find.textContaining(t.syncPreferenceMissing), findsOneWidget);
    expect(tester.widget<ListTile>(find.byType(ListTile)).onTap, isNull);
  });
}
