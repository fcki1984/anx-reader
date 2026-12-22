import 'dart:async';
import 'dart:ffi' show Abi;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/settings_page/developer/developer_options_page.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/check_update.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  Future<L10n> mount(WidgetTester t, {bool small = false}) async {
    if (small) {
      await t.binding.setSurfaceSize(const Size(320, 480));
      addTearDown(() => t.binding.setSurfaceSize(null));
    }
    await t.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(small ? 1.5 : 1)),
        child: child!,
      ),
      home: const Scaffold(body: About()),
    ));
    await t.pumpAndSettle();
    return L10n.of(t.element(find.byType(About)));
  }

  Future<void> openAbout(WidgetTester t) async {
    await t.tap(find.byType(About));
    for (var i = 0;
        i < 80 && find.text(forkRepository).evaluate().isEmpty;
        i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pumpAndSettle();
    expect(find.text(forkRepository), findsOneWidget);
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets('about separates this version, feedback and upstream donations',
      (t) async {
    final version = await t.runAsync(getAppVersion);
    final l = await mount(t, small: true);
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await openAbout(t);
    await tap(t, find.byIcon(Icons.copy));
    expect(copied, '$version (debug)');
    expect(find.textContaining(l.notesPageCopied), findsOneWidget);
    expect(Prefs().developerOptionsEnabled, isFalse);
    await tap(t, find.text(l.forkHelp));
    expect(find.text(l.forkHelpGuide), findsOneWidget);
    expect(find.textContaining('Anx Reader $version'), findsOneWidget);
    await tap(t, find.text(l.commonOk));
    await tap(t, find.text(l.forkFeedback));
    await tap(t, find.text(l.forkCopyReport));
    expect(copied, contains('$version (debug) · $forkRepository'));
    expect(copied, contains(l.forkReportTemplate));
    expect(find.text('GitHub · $forkRepository'), findsOneWidget);
    await tap(t, find.text(l.commonOk));
    expect(t.getTopLeft(find.text(l.forkUpstream)).dy,
        greaterThan(t.getTopLeft(find.text(l.serviceDataTitle)).dy));
    await tap(t, find.text(l.serviceDataTitle));
    for (final data in [
      l.serviceDataRequests,
      l.serviceDataSync,
      l.forkServiceAi,
      l.forkServiceLibrary,
      l.forkServiceLocal,
      l.forkServiceNetwork
    ]) {
      expect(find.text(data), findsOneWidget);
    }
    await tap(t, find.text(l.commonOk));
    await tap(t, find.text(l.appDonate));
    expect(find.text(l.forkDonation), findsNWidgets(2));
    await tap(t, find.text(l.commonCancel));
    expect(t.takeException(), isNull);
  });

  testWidgets('seven version taps unlock debug tests and switching off exits',
      (t) async {
    final l = await mount(t);
    await openAbout(t);
    for (var i = 0; i < 7; i++) {
      expect(Prefs().developerOptionsEnabled, isFalse);
      await t.tap(find.text(l.appVersion));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(Prefs().developerOptionsEnabled, isTrue);
    expect(find.byType(DeveloperOptionsPage), findsOneWidget);
    expect(find.text(l.forkVibrationTest), findsOneWidget);
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    expect(Prefs().developerOptionsEnabled, isFalse);
    expect(find.byType(About), findsOneWidget);
  });

  const release = {
    'tag_name': 'fork-2.0.15-abcdef0',
    'draft': false,
    'prerelease': false,
    'body': 'Release notes',
    'assets': [
      {
        'name': 'Anx-Reader-windows-2.0.15.exe',
        'state': 'uploaded',
        'size': 130
      },
      {
        'name': 'Anx-Reader-windows-2.0.15.zip',
        'state': 'uploaded',
        'size': 120
      },
      {
        'name': 'Anx-Reader-android-2.0.15-arm64-v8a.apk',
        'state': 'uploaded',
        'size': 100
      },
    ]
  };

  testWidgets('manual checks show verified platform assets and distinct errors',
      (t) async {
    final l = await mount(t, small: true);
    Future<void> check(Abi abi, Future<Object?> Function() fetch,
        {String version = '2.0.14', bool manual = true}) async {
      unawaited(showUpdateResult(t.element(find.byType(About)),
          manual: manual, currentVersion: version, abi: abi, fetch: fetch));
      await t.pumpAndSettle();
    }

    Future<void> back() async {
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }

    await check(Abi.windowsX64, () async => release);
    expect(find.text('GitHub · $forkRepository'), findsOneWidget);
    expect(find.text(l.forkUpdateHint), findsOneWidget);
    expect(find.text('Anx-Reader-windows-2.0.15.exe'), findsOneWidget);
    expect(find.text('Anx-Reader-windows-2.0.15.zip'), findsOneWidget);
    expect(find.textContaining('.apk'), findsNothing);
    expect(find.text(l.forkOpenRelease), findsOneWidget);
    await back();

    await check(Abi.androidArm64, () async => release, version: '2.0.15+1');
    expect(
        find.text('Anx-Reader-android-2.0.15-arm64-v8a.apk'), findsOneWidget);
    expect(find.text(l.commonNoNewVersion), findsOneWidget);
    expect(find.text(l.forkOpenRelease), findsNothing);
    await back();

    await check(Abi.androidX64, () async => release);
    expect(find.text(l.forkUpdateUnavailable), findsOneWidget);
    expect(find.text(l.commonNoNewVersion), findsNothing);
    await back();

    final options = RequestOptions(path: latestReleaseApi);
    await check(
        Abi.windowsX64,
        () async => throw DioException(
            requestOptions: options, type: DioExceptionType.connectionError));
    expect(find.text(l.forkUpdateNetwork), findsOneWidget);
    await back();
    await check(
        Abi.windowsX64,
        () async => throw DioException(
            requestOptions: options,
            response: Response(requestOptions: options, statusCode: 403)));
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    await back();

    await check(Abi.windowsX64, () async => throw StateError('offline'),
        manual: false);
    expect(find.byType(AlertDialog), findsNothing);
    expect(t.takeException(), isNull);
  });
}
