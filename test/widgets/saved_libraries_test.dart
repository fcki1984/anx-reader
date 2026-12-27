import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/saved_libraries.dart';
import 'package:anx_reader/service/sync/cloud/cloud_book_files.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'Only current library is cleanable, confirm then reopen another offline',
      (t) async {
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    String? selected;
    var count = 0;
    await t.pumpWidget(MaterialApp(
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Builder(
            builder: (ctx) => Scaffold(
                body: TextButton(
                    onPressed: () async {
                      selected = await Navigator.push<String>(
                          ctx,
                          MaterialPageRoute(
                              builder: (_) => SavedLibrariesPage(
                                  current: 'a66bf891',
                                  load: () async => [
                                        SavedCloudLibrary(
                                            'a66bf891',
                                            'shelf.example.org',
                                            DateTime(2026, 12, 15)),
                                        SavedCloudLibrary(
                                            '3d2488af',
                                            'shelf.example.org',
                                            DateTime(2026, 12, 10)),
                                      ],
                                  clean: (cancelled) async {
                                    expect(cancelled(), isFalse);
                                    count++;
                                    return const ReleaseResult(2, 4500000, 1);
                                  })));
                    },
                    child: const Text('测试'))))));
    await t.pumpAndSettle();
    Future<void> tap(String text) async {
      final b = find.text(text);
      await t.ensureVisible(b);
      await t.pumpAndSettle();
      await t.tap(b);
      await t.pumpAndSettle();
    }

    await tap('测试');
    expect(find.text('shelf.example.org'), findsNWidgets(2));
    expect(find.text('清理已下载的原件'), findsOneWidget);
    await tap('清理已下载的原件');
    await tap('取消');
    expect(count, 0);
    await tap('清理已下载的原件');
    await tap('确认');
    expect(count, 1);
    expect(find.textContaining('已保留原件 · 1'), findsOneWidget);
    await tap('下次启动时离线打开');
    expect(selected, '3d2488af');
    expect(t.takeException(), isNull);
  });
  testWidgets('stop a running cleanup and keep the result visible', (t) async {
    final waiting = Completer<void>();
    await t.pumpWidget(MaterialApp(
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: SavedLibrariesPage(
            current: 'a66bf891',
            load: () async => [
                  SavedCloudLibrary(
                      'a66bf891', 'shelf.example.org', DateTime(2026, 12, 15))
                ],
            clean: (cancelled) async {
              await waiting.future;
              return ReleaseResult(0, 0, 0, cancelled: cancelled());
            })));
    await t.pumpAndSettle();
    await t.tap(find.text('清理已下载的原件'));
    await t.pumpAndSettle();
    await t.tap(find.text('确认'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    await t.tap(find.text('取消'));
    waiting.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('已取消'), findsOneWidget);
  });
}
