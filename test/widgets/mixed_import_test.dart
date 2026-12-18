import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OfflineSync extends Notifier<SyncStateModel> implements Sync {
  @override
  SyncStateModel build() => Sync().build();

  @override
  Future<void> syncData(SyncDirection direction, WidgetRef? ref,
      {SyncTrigger trigger = SyncTrigger.auto}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Shelf extends BookList {
  @override
  Future<List<List<Book>>> build() async => [];
}

void main() {
  for (final fail in [false, true]) {
    testWidgets('mixed import closes only on complete success, failure=$fail',
        (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      final files = [File('north-pier.epub'), File('page-check.cbz')];
      final calls = <String>[];
      await t.pumpWidget(ProviderScope(
          overrides: [
            bookListProvider.overrideWith(_Shelf.new),
            syncProvider.overrideWith(_OfflineSync.new),
          ],
          child: MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Consumer(builder: (context, ref, _) {
              final comics = ref.watch(comicsShelfProvider);
              return Scaffold(
                  body: TextButton(
                onPressed: () {
                  AnxToast.fToast.init(context);
                  showImportDialog(files, [], {}, {}, [], files, ref,
                      importer: (file, ref, {digest}) async {
                    calls.add(file.path);
                    if (fail && file == files.first) {
                      throw const FormatException('bad epub');
                    }
                  });
                },
                child: Text(comics == true ? 'comic shelf' : 'open'),
              ));
            }),
          )));
      await t.pumpAndSettle();
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      final l = L10n.of(navigatorKey.currentContext!);
      await t.tap(find.text(l.importImportNBooks(2)));
      await t.pumpAndSettle();
      expect(calls, ['north-pier.epub', 'page-check.cbz']);
      expect(find.text('comic shelf'), findsOneWidget);
      expect(find.byType(AlertDialog), fail ? findsOneWidget : findsNothing);
      if (fail) {
        expect(find.text(l.commonCancel), findsNothing);
        expect(find.byIcon(Icons.error), findsOneWidget);
        await t.tap(find.text(l.commonOk));
        await t.pumpAndSettle();
      }
      AnxToast.fToast.removeQueuedCustomToasts();
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });
  }
}
