import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_detail_page.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/widgets/ai/model_picker_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _provider = AiProvider(
  id: 'existing',
  title: 'Gateway',
  url: 'https://proxy.test/v1/responses',
  protocol: AiProtocol.responses,
  apiKeys: [AiApiKey(id: 'k', key: 'fake')],
  model: 'alpha',
  keyIndex: 9,
  isBuiltin: true,
  logoAsset: 'logo',
);

Future<void> _open(
    WidgetTester tester, VoidCallback Function(BuildContext) action) async {
  await tester.pumpWidget(ProviderScope(
    child: MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(
        body: Builder(
            builder: (context) => TextButton(
                  onPressed: action(context),
                  child: const Text('Open'),
                )),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  await _tap(tester, find.text('Open'));
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _edit(WidgetTester tester, AiProvider provider) async {
  await Prefs().prefs.setString('aiProviders', jsonEncode([provider]));
  await _open(
      tester,
      (context) => () {
            Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) =>
                      AiProviderDetailPage(providerId: provider.id),
                ));
          });
}

AiProvider _readProvider() => AiProvider.fromJson(
    jsonDecode(Prefs().prefs.getString('aiProviders')!).single
        as Map<String, dynamic>);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('changing a provider endpoint clears every draft key before save',
      (tester) async {
    await _edit(
        tester,
        _provider.copyWith(apiKeys: [
          ..._provider.apiKeys,
          const AiApiKey(id: 'disabled', key: 'secret', enabled: false),
        ]));
    final field = find.byType(TextField).at(1);
    await tester.enterText(field, 'https://account:password@other.example');
    await tester.pumpAndSettle();
    expect(find.textContaining('Enter an HTTP'), findsOneWidget);
    expect(find.byKey(const ValueKey('key:k')), findsNothing);
    expect(find.byKey(const ValueKey('key:disabled')), findsNothing);
    await _tap(tester, find.text('Save'));
    expect(_readProvider().url, _provider.url);
    expect(_readProvider().apiKeys, hasLength(2));
    await tester.enterText(field, 'https://other.example/v1');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Save'));
    expect(_readProvider().url, 'https://other.example/v1');
    expect(_readProvider().apiKeys, isEmpty);
  });

  testWidgets('model windows validate independently and follow provider save',
      (tester) async {
    await _edit(
        tester,
        _provider.copyWith(
          models: ['alpha', 'beta'],
          modelContextLimits: {'beta': 64000},
        ));
    await _tap(tester, find.byKey(const ValueKey('model:alpha')));
    final field = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField));
    expect(find.textContaining('still reject long requests'), findsOneWidget);
    await tester.enterText(field, '12');
    await _tap(tester, find.text('Save').last);
    expect(find.textContaining('Enter a whole number'), findsOneWidget);
    await tester.enterText(field, '128000');
    await _tap(tester, find.text('Save').last);
    expect(find.textContaining('128000 tokens'), findsOneWidget);
    expect(_readProvider().modelContextLimits, {'beta': 64000});
    await _tap(tester, find.text('Save'));
    expect(
        _readProvider().modelContextLimits, {'alpha': 128000, 'beta': 64000});
    final updated = _readProvider()
        .copyWith(modelContextLimits: {'alpha': 8000, 'beta': 32000});
    expect(AiContextWindow.forProvider(updated).limit, 128000);
    expect(AiContextWindow.forProvider(updated.copyWith(model: 'beta')).limit,
        32000);
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.keys.where((key) => key.startsWith(localChatBudgetPrefix)),
        isEmpty);
  });

  testWidgets(
      'multiple selections survive filtering and manual additions are deduplicated',
      (tester) async {
    List<String>? result;
    await _open(
        tester,
        (context) => () async {
              result = await showModelPickerDialog(
                  context: context, provider: _provider);
            });
    await http.runWithClient(
      () => _tap(tester, find.text('Fetch Models')),
      () => MockClient(
          (_) async => http.Response('{"data":["alpha","beta","gamma"]}', 200)),
    );
    expect(
        tester
            .widget<CheckboxListTile>(find.byType(CheckboxListTile).first)
            .onChanged,
        isNull);
    await _tap(tester, find.text('beta'));
    await tester.enterText(find.byType(TextField).last, 'GAM');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('gamma'));
    await tester.enterText(
        find.byType(TextField).first, 'alpha\n beta\n delta\n');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Add (3)'));
    expect(result, ['beta', 'gamma', 'delta']);
  });

  testWidgets(
      'failed /models request never leaks the body and still allows manual IDs',
      (tester) async {
    List<String>? result;
    await _open(
        tester,
        (context) => () async {
              result = await showModelPickerDialog(
                  context: context, provider: _provider);
            });
    await http.runWithClient(
      () => _tap(tester, find.text('Fetch Models')),
      () => MockClient((_) async => http.Response('secret-body', 403)),
    );
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.textContaining('secret-body'), findsNothing);
    await tester.enterText(find.byType(TextField), ' custom-id ');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Add (1)'));
    expect(result, ['custom-id']);
  });

  testWidgets(
      'small screen supports adding models, default and per-model protocol without re-enabling',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _edit(tester, _provider.copyWith(enabled: false));
    await _tap(tester, find.text('Add models'));
    await tester.enterText(
        find.descendant(
            of: find.byType(Dialog), matching: find.byType(TextField)),
        'beta\n gamma');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Add (2)'));
    await _tap(tester, find.byTooltip('Set as Default').first);
    await _tap(tester, find.byIcon(Icons.more_vert).last);
    await _tap(
        tester,
        find.ancestor(
          of: find.text('OpenAI Chat Completions').last,
          matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
        ));
    expect(find.textContaining('Model override'), findsOneWidget);
    expect(_readProvider().model, 'alpha');
    await _tap(tester, find.text('Save'));
    final saved = _readProvider();
    expect(saved.model, 'beta');
    expect(saved.availableModels, ['beta', 'alpha', 'gamma']);
    expect(saved.protocolFor('gamma'), AiProtocol.openai);
    expect(saved.protocolFor('beta'), AiProtocol.responses);
    expect(saved.enabled, isFalse);
    expect(saved.logoAsset, 'logo');
    expect(saved.keyIndex, 9);
    expect(saved.isBuiltin, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'removal confirms next default and clears only the removed override',
      (tester) async {
    await _edit(
        tester,
        _provider.copyWith(
          models: ['alpha', 'beta'],
          modelProtocols: {'alpha': 'openai', 'beta': 'openai'},
        ));
    await _tap(tester, find.byIcon(Icons.more_vert).first);
    await _tap(tester, find.text('Remove'));
    expect(
        find.textContaining('The new default will be beta.'), findsOneWidget);
    await _tap(tester, find.text('Remove').last);
    await _tap(tester, find.text('Save'));
    final saved = _readProvider();
    expect(saved.model, 'beta');
    expect(saved.availableModels, ['beta']);
    expect(saved.modelProtocols, {'beta': 'openai'});
  });

  test(
      'per-model test uses the draft URL, protocol override and only a fixed prompt',
      () async {
    final draft = _provider.copyWith(
      url: 'https://draft.test/v1',
      models: ['alpha', 'beta'],
      modelProtocols: {'beta': 'openai'},
    );
    final requests = <http.Request>[];
    final result = await http.runWithClient(
      () => testAiProviderModel(draft, 'beta', CancelableLangchainRunner())
          .toList(),
      () => MockClient((request) async {
        requests.add(request);
        return http.Response(
            'data: {"id":"test","created":1,"model":"beta","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}\n\n'
            'data: [DONE]\n\n',
            200,
            headers: {'Content-Type': 'text/event-stream'});
      }),
    );
    expect(requests, hasLength(1));
    final request = requests.single;
    expect(request.url.toString(), 'https://draft.test/v1/chat/completions');
    final body = jsonDecode(request.body);
    expect(body['model'], 'beta');
    expect(body['messages'], [
      {'role': 'user', 'content': 'Reply with OK.'},
    ]);
    expect(result, ['OK']);
  });

  testWidgets(
      'a failed model test uses an edited key without saving or exposing it',
      (tester) async {
    await _edit(tester, _provider.copyWith(protocol: AiProtocol.openai));
    final requests = <http.Request>[];
    await tester.enterText(find.byType(TextFormField), 'new-key');
    await tester.pumpAndSettle();
    await http.runWithClient(
      () => _tap(tester, find.byTooltip('Test text generation').last),
      () => MockClient((request) async {
        requests.add(request);
        return http.Response('{"error":{"message":"new-key"}}', 401);
      }),
    );
    expect(requests, hasLength(1));
    expect(requests.last.headers['Authorization'], 'Bearer new-key');
    expect(find.text('Success'), findsNothing);
    expect(find.textContaining('No text received'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('new-key')),
        findsNothing);
    expect(_readProvider().currentApiKey, 'fake');
  });

  testWidgets('key secrets start hidden and removal counts only usable keys',
      (tester) async {
    await _edit(
        tester,
        _provider.copyWith(apiKeys: const [
          AiApiKey(id: 'primary', label: 'Main', key: 'secret'),
          AiApiKey(id: 'disabled', key: 'other', enabled: false),
          AiApiKey(id: 'empty', key: '  '),
          AiApiKey(id: 'backup', key: 'second'),
        ]));
    final l = L10n.of(tester.element(find.byType(AiProviderDetailPage)));
    expect(
        tester
            .widgetList<TextField>(find.descendant(
                of: find.byType(TextFormField),
                matching: find.byType(TextField)))
            .every((field) => field.obscureText),
        isTrue);
    await _tap(tester, find.byIcon(Icons.delete_outline).first);
    expect(find.textContaining('${l.aiRemainingKeys} · 1'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('secret')),
        findsNothing);
    await _tap(tester, find.text(l.commonCancel));
    expect(find.byKey(const ValueKey('key:primary')), findsOneWidget);
    await _tap(tester, find.byIcon(Icons.delete_outline).first);
    await _tap(tester, find.byType(FilledButton));
    await _tap(tester, find.byIcon(Icons.delete_outline).last);
    expect(find.textContaining('${l.aiRemainingKeys} · 0'), findsOneWidget);
    await _tap(tester, find.text(l.commonCancel));
    await _tap(tester, find.text(l.commonSave));
    expect(_readProvider().currentApiKey, 'second');
  });

  testWidgets('short text success makes no claim about vision or tools',
      (tester) async {
    await _edit(tester, _provider.copyWith(protocol: AiProtocol.openai));
    final requests = <http.Request>[];
    final test = find.byTooltip('Test text generation');
    await tester.ensureVisible(test);
    await tester.pumpAndSettle();
    await http.runWithClient(
      () async {
        await tester.tap(test);
        for (var i = 0; i < 80; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          if (find.text('OK').evaluate().isNotEmpty) break;
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)));
        }
        await tester.pumpAndSettle();
      },
      () => MockClient((request) async {
        requests.add(request);
        return http.Response(
            'data: {"id":"test","created":1,"model":"alpha","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}\n\n'
            'data: [DONE]\n\n',
            200,
            headers: {'Content-Type': 'text/event-stream'});
      }),
    );
    expect(requests, hasLength(1));
    expect(find.text('Success'), findsOneWidget,
        reason: tester
            .widgetList<Text>(find.descendant(
                of: find.byType(AlertDialog), matching: find.byType(Text)))
            .map((text) => text.data)
            .join(' / '));
    expect(find.textContaining('Vision and tool use are untested'),
        findsOneWidget);
  });
}
