import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/widgets/reading_page/search_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('canceling a body match preview does not navigate the reader',
      (tester) async {
    var toolbarChanges = 0;
    var drawerCloses = 0;
    var progress = 0.42;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => previewReaderMatchAndResume(
              context,
              'Chapter One',
              SearchResultSubitemModel(
                cfi: 'epubcfi(/6/2!/4/2/1:0)',
                pre: 'the ',
                match: 'river',
                post: ' bends',
              ),
              onResume: () async {
                progress = 1.0;
                toolbarChanges++;
                drawerCloses++;
                return true;
              },
            ),
            child: const Text('Preview'),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(toolbarChanges, 0);
    expect(drawerCloses, 0);
    expect(progress, 0.42);
  });
}
