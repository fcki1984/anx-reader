import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/widgets/ai/book_glossary.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('prefill, edit, reject duplicate, and remove a book term',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    const to = LangListEnum.simplifiedChinese;
    Prefs().fullTextTranslateTo = to;
    final book = Book.mock();
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showBookGlossary(context, book, term: ' Alice '),
            child: const Text('Open'),
          ),
        ),
      ),
    ));
    Future<void> tap(String label) async {
      await tester.pump();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tap('Open');
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Book glossary · 简体中文'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
        isFalse);
    await tester.enterText(fields.last, ' 爱丽丝 ');
    await tap('Save');
    await tap('OK');
    await tap('Open');
    expect(find.text('爱丽丝'), findsOneWidget);
    await tester.enterText(fields.last, '艾丽思');
    await tap('Save');
    await tap('Add entry');
    await tester.enterText(fields.first, 'Alice');
    await tester.enterText(fields.last, '重复');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
        isFalse);
    await tester.enterText(fields.first, 'Wonderland');
    await tester.enterText(fields.last, '仙境');
    await tester.pump();
    await tap('Save');
    expect(find.text('艾丽思'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(decodeBookGlossary(Prefs().bookGlossary(glossaryBookKey(book), to)),
        {'Wonderland': '仙境'});
  });
}
