import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/library_copy_picker.dart';
import 'package:anx_reader/service/sync/cloud/library_copy.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

BookCopyItem item(int i, String title, CopyStatus status) => BookCopyItem(
    RawBookRow(
        localId: i,
        bookKey: 'key$i',
        title: title,
        author: '作者 $i',
        filePath: 'file/$i.epub',
        coverPath: '',
        rating: 0,
        groupKey: 'group:root',
        lastReadPosition: '',
        readingPercentage: 0,
        isDeleted: false,
        createTimeIso: '',
        updateTimeIso: ''),
    status,
    i * 1200000,
    i);

void main() {
  testWidgets(
      'No default upload, blocked duplicates, filter, cancel and confirm only the chosen edition',
      (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 680);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Set<String>? selected;
    await t.pumpWidget(MaterialApp(
      locale: const Locale('zh', 'CN'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Builder(
          builder: (c) => Scaffold(
              body: FilledButton(
                  onPressed: () async {
                    selected = await Navigator.push<Set<String>>(
                        c,
                        MaterialPageRoute(
                            builder: (_) => LibraryCopyPicker(
                                    destination: 'https://reader.example.com',
                                    items: [
                                      item(1, '长夜', CopyStatus.available),
                                      item(2, '群山', CopyStatus.sameTitle),
                                      item(3, '海边的清晨', CopyStatus.duplicate),
                                      item(4, '一座城', CopyStatus.deleted),
                                      item(5, '山谷', CopyStatus.unavailable),
                                    ])));
                  },
                  child: const Text('测试')))),
    ));
    Future<void> tap(Finder f) async {
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await t.pumpAndSettle();
    await tap(find.text('测试'));
    final review = find.textContaining('核对所选书籍');
    expect(
        t
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, t.widget<Text>(review).data!))
            .onPressed,
        isNull);
    await tap(find.text('海边的清晨'));
    expect(find.textContaining('· 0 ·'), findsOneWidget);
    await tap(find.text('群山'));
    await t.enterText(find.byType(TextField), '作者 1');
    await t.pumpAndSettle();
    expect(find.text('群山'), findsNothing);
    await tap(find.text('长夜'));
    await tap(review);
    expect(find.text('群山 · 2.epub'), findsOneWidget);
    expect(find.text('长夜 · 1.epub'), findsOneWidget);
    await tap(find.text('取消'));
    expect(selected, isNull);
    await tap(find.byType(CloseButton));
    expect(selected, isNull);
    await tap(find.text('测试'));
    await tap(find.text('长夜'));
    await tap(review);
    final confirm = find.textContaining('复制并在下次启动时打开云书库');
    await t.ensureVisible(confirm);
    await tap(confirm);
    expect(selected, {'key1'});
    expect(t.takeException(), isNull);
  });
}
