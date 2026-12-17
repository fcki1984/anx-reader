import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/widgets/bookshelf/book_opened_folder.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('drag to the last position, save, then restore shelf order',
      (t) async {
    final books = [
      for (final i in [1, 2, 3]) Book.mock().copyWith(id: i, title: 'Volume $i')
    ];
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: const Scaffold(),
    ));
    await t.pumpAndSettle();
    final context = t.element(find.byType(Scaffold));
    final l = L10n.of(context);
    final first = showFolderOrder(context, books, manual: false);
    await t.pumpAndSettle();
    expect(find.text(l.folderShelfOrder), findsNothing);
    final grip = find.byIcon(Icons.drag_handle).first;
    final drag = await t.startGesture(t.getCenter(grip));
    await drag.moveBy(const Offset(0, 30));
    await t.pump(const Duration(milliseconds: 300));
    await drag.moveBy(const Offset(0, 172));
    await t.pump(const Duration(milliseconds: 300));
    await drag.up();
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonSave));
    await t.pumpAndSettle();
    expect(await first, isTrue);
    expect(books.map((b) => b.id), [2, 3, 1]);
    final restore = showFolderOrder(context, books, manual: true);
    await t.pumpAndSettle();
    await t.tap(find.text(l.folderShelfOrder));
    await t.pumpAndSettle();
    expect(await restore, isFalse);
  });
}
