import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/search/search_page.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Library extends Fake implements CloudSyncClient {
  final terms = <String>[];

  @override
  bool get isConfigured => true;

  @override
  Future<Map<String, dynamic>> searchPassages(String query,
      {int offset = 0, String? semanticModel}) async {
    terms.add(query);
    return {
      'status': {'indexedBooks': 1, 'totalBooks': 2},
      'hits': [
        {
          'entityType': 'passage',
          'bookKey': 'fixture',
          'title': 'No download required',
          'format': 'fb2',
          'chapter': 'Chapter one',
          'locator': 'fb2:1',
          'preview': 'A hidden harbor at sunset.',
        }
      ]
    };
  }
}

void main() {
  testWidgets(
      'cloud scope waits for submit, offers preview, and keeps offline search separate',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({'__anxLibrary.next': 'a' * 64});
    await Prefs().initPrefs();
    final library = _Library();
    SyncClientFactory.setClientForTesting(library);
    addTearDown(() {
      SyncClientFactory.resetCurrentClient();
      LibraryWorkspace.simulateRestart();
    });
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: SearchPage())));
    await t.pumpAndSettle();
    await t.tap(find.text('Full text'));
    await t.pumpAndSettle();
    expect(find.text('Cloud library'), findsOneWidget);
    expect(find.text('On this device'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'hidden harbor');
    await t.pump(const Duration(seconds: 1));
    expect(library.terms, isEmpty);
    await t.tap(find.text('Search'));
    await t.pumpAndSettle();
    expect(library.terms, ['hidden harbor']);
    expect(find.text('Cloud library · 1/2 books indexed'), findsOneWidget);
    expect(find.text('Exact matches'), findsOneWidget);
    await t.tap(find.text('A hidden harbor at sunset.'));
    await t.pumpAndSettle();
    expect(find.textContaining('Preview only.'), findsOneWidget);
    expect(find.text('Download and open passage'), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.tap(find.text('On this device'));
    await t.pumpAndSettle();
    expect(find.textContaining('Search downloaded EPUBs and PDFs'),
        findsOneWidget);
    expect(find.text('A hidden harbor at sunset.'), findsNothing);
    await t.enterText(find.byType(TextField), 'private text');
    await t.pump(const Duration(seconds: 1));
    expect(library.terms, ['hidden harbor']);
    expect(t.takeException(), isNull);
  });
}
