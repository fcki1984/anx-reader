import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Installer extends ModelInstall {
  final ready = <LocalModel>{};
  final partial = <LocalModel, int>{};
  final wifiValues = <bool>[];
  bool waitForPause = false;
  bool lostWifi = false;
  bool stall = false;
  void Function(int)? receive;
  bool fail = false;
  List<File>? imported;

  @override
  Future<bool> installed(LocalModel model) async => ready.contains(model);

  @override
  Future<int> downloadedBytes(LocalModel model) async => partial[model] ?? 0;

  @override
  Future<void> download(
    LocalModel model, {
    required CancelToken cancel,
    required void Function(int) progress,
    required bool wifiOnly,
  }) async {
    wifiValues.add(wifiOnly);
    if (fail) {
      throw DioException.receiveTimeout(
          timeout: const Duration(seconds: 20),
          requestOptions: RequestOptions());
    }
    if (stall) {
      receive = progress;
      throw await cancel.whenCancel;
    }
    if (waitForPause || lostWifi) {
      partial[model] = model.bytes ~/ 2;
      progress(partial[model]!);
      if (lostWifi) cancel.cancel('wifi');
      throw await cancel.whenCancel;
    }
    ready.add(model);
    partial.remove(model);
    progress(model.bytes);
  }

  @override
  Future<void> importFiles(LocalModel model, List<File> files) async {
    imported = files;
    ready.add(model);
  }

  @override
  Future<void> remove(LocalModel model) async {
    ready.remove(model);
    partial.remove(model);
  }
}

class _Picker extends FilePicker {
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    expect(type, FileType.any);
    expect(withData, isFalse);
    expect(allowMultiple, isTrue);
    return FilePickerResult([
      for (final name in ['tokenizer.json', 'model_quantized.onnx'])
        PlatformFile(path: '/models/$name', name: name, size: 1),
    ]);
  }
}

void main() {
  late _Installer installer;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    installer = _Installer();
  });

  Future<LocalModel?> selected() => selectedLocalModel(installer: installer);

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: EmbeddingSettingsPage(installer: installer),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('semantic batch size defaults to four and persists on reopen',
      (tester) async {
    installer.ready.add(LocalModel.bge);
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await open(tester);
    Set<int> selection() => tester
        .widget<SegmentedButton<int>>(find.byType(SegmentedButton<int>))
        .selected;
    expect(selection(), {4});
    await tap(tester, find.text('16'));
    await tester.pumpWidget(const SizedBox());
    await open(tester);
    expect(selection(), {16});
    await tap(tester, find.text('Keyword'));
    expect(find.byType(SegmentedButton<int>), findsNothing);
  });

  testWidgets('selection persists and falls back when a model is removed',
      (tester) async {
    await open(tester);
    expect(await selected(), isNull);
    await tap(tester, find.text('Download').last);
    expect(await selected(), LocalModel.e5);
    await tap(tester, find.text('Download'));
    expect(await selected(), LocalModel.e5);
    await tap(tester, find.text('Use this model'));
    expect(await selected(), LocalModel.bge);
    await tap(tester, find.byTooltip('Delete').first);
    await tap(tester, find.text('Delete'));
    expect(await selected(), LocalModel.e5);
    await tap(tester, find.text('Download'));
    expect(await selected(), LocalModel.e5);
    await tap(tester, find.byTooltip('Delete').first);
    await tap(tester, find.text('Delete'));
    await tap(tester, find.byTooltip('Delete'));
    await tap(tester, find.text('Delete'));
    expect(await selected(), isNull);
  });

  testWidgets(
      'waiting for the first byte and slow transfers do not show zero percent',
      (tester) async {
    installer.stall = true;
    await open(tester);
    await tester.tap(find.text('Download').first);
    await tester.pump();
    expect(find.textContaining('Connecting to Hugging Face'), findsOneWidget);
    expect(find.textContaining('0%'), findsNothing);
    installer.receive!(1024);
    await tester.pump();
    expect(find.text('1.0 KiB · <1%'), findsOneWidget);
    await tap(tester, find.text('Pause'));
    expect(find.text('Import files'), findsNWidgets(2));
  });

  testWidgets('timeout remains visible until another attempt', (tester) async {
    installer.fail = true;
    await open(tester);
    await tap(tester, find.text('Download').first);
    await tester.pump(const Duration(seconds: 10));
    expect(find.textContaining('Download timed out'), findsOneWidget);
    installer.fail = false;
    await tap(tester, find.text('Download').first);
    expect(find.textContaining('Download timed out'), findsNothing);
    expect(await selected(), LocalModel.bge);
  });

  testWidgets('keyword-only preference survives another installation',
      (tester) async {
    installer.ready.add(LocalModel.bge);
    await open(tester);
    await tap(tester, find.text('Keyword'));
    expect(await selected(), isNull);
    await tap(tester, find.text('Download'));
    expect(await selected(), isNull);
    await tap(tester, find.text('Semantic'));
    expect(await selected(), LocalModel.bge);
  });

  testWidgets('pause, reopen, resume with the saved network preference',
      (tester) async {
    installer.waitForPause = true;
    await open(tester);
    await tap(tester, find.text('Download only on Wi-Fi'));
    await tap(tester, find.text('Download').first);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tap(tester, find.text('Pause'));
    expect(find.text('Resume'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await open(tester);
    installer.waitForPause = false;
    await tap(tester, find.text('Resume'));
    expect(installer.wifiValues, [false, false]);
    expect(await selected(), LocalModel.bge);
  });

  testWidgets('Wi-Fi loss leaves a resumable partial download', (tester) async {
    installer.lostWifi = true;
    await open(tester);
    await tap(tester, find.text('Download').first);
    expect(installer.wifiValues, [true]);
    expect(find.textContaining('Connect to Wi-Fi'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
    expect(await selected(), isNull);
  });

  testWidgets('manual import passes both paths without loading model bytes',
      (tester) async {
    FilePicker.platform = _Picker();
    await open(tester);
    await tap(tester, find.text('Import files').first);
    expect(find.text('Copy tokenizer link'), findsOneWidget);
    await tap(tester, find.text('Select both files'));
    expect(installer.imported?.map((f) => f.path),
        ['/models/tokenizer.json', '/models/model_quantized.onnx']);
    expect(await selected(), LocalModel.bge);
  });

  testWidgets('compact settings page and import dialog fit a narrow screen',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await open(tester);
    await tester.drag(find.byType(ListView), const Offset(0, -350));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Import files').first);
    expect(find.text('Copy model link'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
