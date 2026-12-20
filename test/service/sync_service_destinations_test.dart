import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

class _LocalOnly extends HttpOverrides {
  _LocalOnly(this.ports);
  final Set<int> ports;
  final unexpected = <Uri>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (uri) {
          if (uri.host != '127.0.0.1' || !ports.contains(uri.port)) {
            unexpected.add(uri);
            throw StateError('Unexpected destination: $uri');
          }
          return 'DIRECT';
        };
}

typedef _Request = ({String host, String path, String? auth, String? model});

class _WebView extends Fake implements EpubWebViewController {
  final handlers = <String, EpubJavaScriptHandler>{};
  final scripts = <String>[];

  @override
  Future<void> execute(String source) async => scripts.add(source);

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required EpubJavaScriptHandler callback,
  }) =>
      handlers[handlerName] = callback;

  Future<Object?> translate() async => handlers['translateText']!(['A page.']);
}

// Mount the production preference listener, selection popup and JS handlers.
// Only the platform view and unrelated database reads are replaced.
class _Reader extends EpubPlayer {
  _Reader()
      : super(
            book: Book.mock().copyWith(filePath: 'fixture.epub'),
            initialThemes: const [],
            showOrHideAppBarAndBottomBar: (_) {},
            onLoadEnd: () {},
            updateParent: () {});

  @override
  ConsumerState<EpubPlayer> createState() => _ReaderState();
}

class _ReaderState extends EpubPlayerState {
  Widget Function(Rect)? selection;

  @override
  void showSelection(Widget Function(Rect) builder) =>
      setState(() => selection = builder);

  @override
  Future<void> refreshThoughts() async {}

  @override
  Widget build(BuildContext context) => Stack(children: [
        if (selection case final builder?)
          Positioned.fill(
              child: builder(Offset.zero & MediaQuery.sizeOf(context))),
      ]);
}

class _ActiveBook extends Fake implements ActiveReaderBridge {
  @override
  final book = Book.mock();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final devices = <String, SharedPreferences>{};
  final stores = <String, SyncMetaStore>{};
  final services = <String, HttpServer>{};
  final requests = <_Request>[];
  late SettingsWebDav dav;
  Future<void> Function(HttpResponse)? beforeAnswer;
  var now = 100;

  String url(String host) => 'http://127.0.0.1:${services[host]!.port}';

  AiProvider provider(String host, {String? model}) => AiProvider(
      id: host,
      title: 'Identical title',
      url: '${url(host)}/v1',
      protocol: AiProtocol.responses,
      model: model ?? 'default-$host',
      models: const ['pinned', 'second'],
      apiKeys: [AiApiKey(id: 'k', key: 'dummy-$host')]);

  String deepL(String host) => jsonEncode({
        'api_url': '${url(host)}/v2/translate',
        'api_key': 'deepl-$host',
      });

  setUp(() async {
    requests.clear();
    beforeAnswer = null;
    dav = SettingsWebDav();
    final dir = await Directory.systemTemp.createTemp('reader-settings-');
    final overrides = HttpOverrides.current;
    addTearDown(() async {
      HttpOverrides.global = overrides;
      for (final service in services.values) {
        await service.close(force: true);
      }
      for (final store in stores.values) {
        await store.close();
      }
      await dir.delete(recursive: true);
    });
    for (final host in ['A', 'B']) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      services[host] = server;
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        requests.add((
          host: host,
          path: request.uri.path,
          auth: request.headers.value(HttpHeaders.authorizationHeader),
          model: body['model'] as String?,
        ));
        final response = request.response..persistentConnection = false;
        final pause = beforeAnswer;
        beforeAnswer = null;
        if (pause != null) {
          await pause(response);
        } else {
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(request.uri.path == '/v2/translate'
              ? {
                  'translations': [
                    {'text': 'DeepL $host'}
                  ]
                }
              : {'status': 'completed', 'output_text': 'AI $host'}));
        }
        await response.close();
      });
    }
    final local = _LocalOnly(services.values.map((s) => s.port).toSet());
    HttpOverrides.global = local;
    addTearDown(() => expect(local.unexpected, isEmpty));
    for (final id in ['a', 'b', 'c']) {
      stores[id] = SyncMetaStore(dbPathOverride: '${dir.path}/$id.db');
      SharedPreferences.setMockInitialValues({
        'aiProviders': jsonEncode([provider('A'), provider('B')]),
        'selectedAiService': 'A',
        'translateService': 'ai',
        'translateTo': 'fr',
        'fullTextTranslateTo': 'fr',
        'localReadingCache.translations': 0,
        'autoTranslateSelection': false,
      });
      await Prefs().initPrefs();
      devices[id] = Prefs().prefs;
    }
  });

  Future<void> sync(String id, {bool keys = false, bool general = true}) async {
    Prefs().prefs = devices[id]!;
    await SyncOptionalModules.syncSettings(
      client: dav,
      metaStore: stores[id]!,
      clock: HlcClock(nodeId: id, nowMs: () => now++),
      localDeviceId: id,
      remoteDeviceIds: devices.keys.toList(),
      syncGeneral: general,
      syncApiKeys: keys,
      syncAppearance: true,
    );
  }

  Future<void> restart(String id) async {
    await stores[id]!.close();
    final old = devices[id]!;
    SharedPreferences.setMockInitialValues({
      for (final key in old.getKeys()) key: old.get(key)!,
    });
    await Prefs().initPrefs();
    devices[id] = Prefs().prefs;
  }

  Future<String> ask([AiScenario scene = AiScenario.chat]) =>
      aiGenerateStream([ChatMessage.humanText('test')], scenario: scene).last;

  Future<void> route(String? model) async {
    final a = devices['a']!;
    await a.setString('selectedAiService', 'B');
    for (final scene in ['translate', 'chat', 'ocr']) {
      await a.setString('aiRoute_$scene',
          model == null ? '' : jsonEncode({'providerId': 'B', 'model': model}));
    }
  }

  test('a live response stays on A, later turns and a late joiner follow B',
      () async {
    await sync('a');
    await sync('b');
    final started = Completer<void>();
    final finish = Completer<void>();
    beforeAnswer = (response) async {
      response.headers.contentType = ContentType('text', 'event-stream');
      response.write(
          'data: {"type":"response.output_text.delta","delta":"early " }\n\n');
      await response.flush();
      started.complete();
      await finish.future;
      response.write(
          'data: {"type":"response.output_text.delta","delta":"A"}\n\n'
          'data: {"type":"response.completed","response":{"status":"completed"}}\n\n');
    };
    final old = ask();
    await started.future.timeout(const Duration(seconds: 5));
    try {
      await route('pinned');
      dav.failUpload = true;
      await expectLater(sync('a'), throwsA(isA<SocketException>()));
      dav.failUpload = false;
      await sync('a');
      dav.offline = true;
      await expectLater(sync('b'), throwsA(isA<SocketException>()));
      dav.offline = false;
      await sync('b');
      expect(requests, hasLength(1));
      expect(requests.single.host, 'A');
    } finally {
      finish.complete();
    }
    expect(await old, 'early A');
    for (final scene in [AiScenario.chat, AiScenario.ocr]) {
      expect(await ask(scene), 'AI B');
    }
    expect(await translateTextOnly('manual'), 'AI B');
    expect(
        requests.skip(1),
        everyElement((
          host: 'B',
          path: '/v1/responses',
          auth: 'Bearer dummy-B',
          model: 'pinned',
        )));
    await restart('b');
    await sync('b');
    expect(await ask(), 'AI B');
    await sync('c', general: false);
    expect(await ask(), 'AI A');
    await sync('c');
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'pinned');
    expect(dav.payload('c'), isNot(contains('dummy-')));
  });

  test('reset beats old translation/OCR IDs and inherits the synced default',
      () async {
    final desktop = provider('B', model: 'desktop')
        .copyWith(models: ['pinned', 'second', 'default-B']);
    await devices['b']!
        .setString('aiProviders', jsonEncode([provider('A'), desktop]));
    await route('pinned');
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'pinned');
    await route(null);
    await sync('a', keys: true);
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'default-B');
    final snapshot = jsonDecode(dav.payload('a'));
    for (final key in ['aiTranslateProviderId', 'aiVisionProviderId']) {
      snapshot['entries'][key] = {
        'hlc':
            HlcTimestamp(wallTimeMs: now++, counter: 1, nodeId: 'old').encode(),
        'entry': {'type': 'string', 'value': 'A'}
      };
    }
    await dav.writeBytesAtomic('anx/sync_v2/devices/a/settings.json',
        utf8.encode(jsonEncode(snapshot)));
    await sync('b', keys: true);
    await restart('b');
    for (final scene in [
      AiScenario.chat,
      AiScenario.translate,
      AiScenario.ocr
    ]) {
      expect(getAiRoute(scene), isNull);
      expect(await ask(scene), 'AI B');
      expect(requests.last.model, 'default-B');
    }
  });

  test(
      'general-only upgrade keeps local endpoint and key through changes, '
      'retry, restart and late join', () async {
    final desktop = provider('B', model: 'desktop').copyWith(
      url: '${url('A')}/desktop/v1',
      apiKeys: [const AiApiKey(id: 'desk', key: 'dummy-desktop')],
      models: ['second', 'pinned', 'default-B'],
    );
    final b = devices['b']!;
    final saved = jsonEncode([provider('A'), desktop]);
    await b.setString('aiProviders', saved);
    // 2.0.10 already synced the general group. Its cached settings have no
    // separate timestamps for the implicit provider defaults.
    await stores['b']!.setKv(
        'opt_settings_hlc_json',
        jsonEncode({
          'selectedAiService': {
            'hlc': HlcTimestamp(wallTimeMs: 42, counter: 0, nodeId: 'old')
                .encode(),
            'entry': {'type': 'string', 'value': 'A'},
          },
        }));
    await route(null);
    await sync('a');
    final payload = dav.payload('a');
    final defaults = jsonDecode(payload)['entries'];
    expect(defaults['aiDefaultModel_B']['entry']['value'], 'default-B');
    for (final secret in [
      'aiProviders',
      'http://',
      'dummy-',
      'Identical title'
    ]) {
      expect(payload, isNot(contains(secret)));
    }
    await sync('b');
    expect(b.getString('aiProviders'), saved);
    expect(await ask(), 'AI A');
    expect(requests.last, (
      host: 'A',
      path: '/desktop/v1/responses',
      model: 'default-B',
      auth: 'Bearer dummy-desktop',
    ));
    final unchanged = dav.payload('b');
    await restart('b');
    await sync('b');
    expect(dav.payload('b'), unchanged);
    expect(await ask(), 'AI A');
    expect(requests.last.model, 'default-B');
    await sync('a');
    final controller = ProviderContainer();
    addTearDown(controller.dispose);
    final editor = controller.read(aiProvidersProvider.notifier);
    editor.updateProvider(provider('B', model: 'second'));
    dav.failUpload = true;
    await expectLater(sync('a'), throwsA(isA<SocketException>()));
    dav.failUpload = false;
    await sync('a');
    await sync('b', general: false);
    expect(dav.payload('b'), isNot(contains('aiDefaultModel_')));
    expect(await ask(), 'AI A');
    expect(requests.last.model, 'default-B');
    await sync('b');
    expect(await ask(), 'AI A');
    expect(requests.last.model, 'second');
    expect(requests.last.auth, 'Bearer dummy-desktop');
    expect(Prefs().prefs.getString('aiProviders'), saved);
    await sync('c');
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'second');
    await devices['a']!.setString('selectedAiService', 'A');
    await sync('a');
    await sync('b');
    expect(await ask(), 'AI A');
    expect(requests.last.model, 'default-A');
    expect(requests.last.auth, 'Bearer dummy-A');
    await route(null);
    await sync('a');
    await sync('b');
    expect(await ask(), 'AI A');
    expect(requests.last.model, 'second');
    expect(requests.last.auth, 'Bearer dummy-desktop');
  });

  test(
      'missing default cannot issue requests or overwrite the remote choice '
      'and adding it needs no new selection', () async {
    await route(null);
    await sync('a');
    final desktop = provider('B', model: 'desktop');
    await devices['b']!
        .setString('aiProviders', jsonEncode([provider('A'), desktop]));
    await sync('b');
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    await expectLater(ask(), throwsStateError);
    expect(requests, isEmpty);
    await restart('b');
    await sync('b');
    await sync('a');
    expect(await ask(), 'AI B');
    expect(requests.single.model, 'default-B');
    await sync('b');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final editor = container.read(aiProvidersProvider.notifier);
    editor.updateProvider(desktop.copyWith(enabled: false));
    editor.toggleProvider('B', true);
    await expectLater(ask(), throwsStateError);
    expect(requests, hasLength(1));
    expect(
        loadAiProviders().last.availableModels, isNot(contains('default-B')));
    editor.updateProvider(
        desktop.copyWith(models: [...desktop.models, 'default-B']));
    await sync('b');
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'default-B');
    expect(requests.last.auth, 'Bearer dummy-B');
    await sync('a');
    expect(await ask(), 'AI B');
    expect(requests.last.model, 'default-B');
  });

  Future<void> waitForScaffold(WidgetTester t) async {
    for (var i = 0; i < 30 && find.byType(Scaffold).evaluate().isEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(find.byType(Scaffold), findsOneWidget);
  }

  testWidgets(
      'a missing model is visible and picking the old local default '
      'explicitly updates the other device', (t) async {
    await t.runAsync(() async {
      final phone = provider('B').copyWith(models: ['desktop', 'pinned']);
      await devices['a']!.setString('aiProviders', jsonEncode([phone]));
      await route(null);
      await sync('a');
      await devices['b']!.setString(
          'aiProviders', jsonEncode([provider('B', model: 'desktop')]));
      await sync('b');
    });
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            locale: Locale('zh', 'CN'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: AiProviderListPage())));
    await waitForScaffold(t);
    await t.pumpAndSettle();
    final l10n = L10n.of(t.element(find.byType(AiProviderListPage)));
    final warning = find.text('default-B · ${l10n.aiSceneUnavailable}');
    expect(warning, findsOneWidget);
    await t.tap(find.text('Identical title'));
    await t.pumpAndSettle();
    expect(warning, findsOneWidget);
    expect(find.byKey(const ValueKey('model:default-B')), findsNothing);
    // Saving another field cannot silently install the missing model or
    // change the synced default.
    await t.enterText(find.byType(TextField).first, 'Renamed');
    await t.pumpAndSettle();
    await t.tap(find.text(l10n.commonSave));
    await t.pumpAndSettle();
    expect(warning, findsOneWidget);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    await t.tap(find.text('Renamed'));
    await t.pumpAndSettle();
    final model = find.byKey(const ValueKey('model:desktop'));
    final star = find.descendant(
        of: model, matching: find.byIcon(Icons.star_border_rounded));
    await t.ensureVisible(star);
    await t.tap(star);
    await t.pumpAndSettle();
    await t.tap(find.text(l10n.commonSave));
    await t.pumpAndSettle();
    expect(warning, findsNothing);
    await t.runAsync(() async {
      await sync('b');
      await sync('a');
      expect(await ask(), 'AI B');
      expect(requests.single.model, 'desktop');
    });
  });

  test('missing, deleted, protocol-mismatched and keyless B never borrow A',
      () async {
    await route('pinned');
    await sync('a', keys: true);
    final b = devices['b']!;
    final withoutKey = provider('B').copyWith(apiKeys: []);
    final unavailable = throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        'AI service or model unavailable'));
    await b.setString('aiProviders', jsonEncode([provider('A'), withoutKey]));
    await sync('b');
    await expectLater(ask(), unavailable);
    for (final other in [
      withoutKey.copyWith(url: provider('A').url),
      withoutKey.copyWith(protocol: AiProtocol.openai),
      withoutKey.copyWith(modelProtocols: {'pinned': 'openai'}),
    ]) {
      await b.setString('aiProviders', jsonEncode([provider('A'), other]));
      await sync('b', keys: true);
      expect(loadAiProviders().last.hasValidKey, isFalse);
      await expectLater(ask(), unavailable);
    }
    await b.setString('aiProviders', jsonEncode([provider('A')]));
    await b.setStringList(removedProviderKeys, ['B']);
    await sync('b', keys: true);
    await expectLater(ask(), unavailable);
    await route(null);
    await sync('a', keys: true);
    await sync('b', keys: true);
    await expectLater(ask(), unavailable);
    expect(requests, isEmpty);
    final c = devices['c']!;
    await c.remove('aiProviders');
    await sync('c');
    await expectLater(ask(), unavailable);
    await sync('c', keys: true);
    expect(requests, isEmpty);
    expect(await ask(), 'AI B');
    expect(requests.single.auth, 'Bearer dummy-B');
  });

  test('DeepL import keeps address and key together, including first fill',
      () async {
    for (final device in devices.values) {
      await device.setString('translateService', 'deepl');
    }
    await devices['a']!.setString('translateServiceConfig_deepl', deepL('B'));
    await devices['b']!.setString('translateServiceConfig_deepl', deepL('A'));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(await translateTextOnly('local'), 'DeepL A');
    expect(requests.single.auth, 'DeepL-Auth-Key deepl-A');
    await sync('c');
    await expectLater(translateTextOnly('unconfigured'), throwsException);
    await sync('c', keys: true);
    expect(requests, hasLength(1));
    expect(await translateTextOnly('configured'), 'DeepL B');
    expect(requests.last.auth, 'DeepL-Auth-Key deepl-B');
  });

  test('a removed selection stays unconfigured until re-added locally',
      () async {
    Prefs().prefs = devices['b']!;
    expect(Prefs().removeTranslationService(TranslateService.deepl), isTrue);
    final a = devices['a']!;
    await a.setString('translateService', 'deepl');
    await a.setString('fullTextTranslateService', 'deepl');
    await a.setString('translateServiceConfig_deepl', deepL('B'));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(Prefs().translateService, TranslateService.deepl);
    expect(
        Prefs().translationServices, isNot(contains(TranslateService.deepl)));
    await expectLater(translateTextOnly('manual'), throwsStateError);
    final book = EpubTranslationSession(1)
      ..mode = TranslationModeEnum.bilingual;
    await expectLater(book.translate('active'), throwsStateError);
    expect(requests, isEmpty);
    Prefs().addTranslationService(TranslateService.deepl);
    await sync('b', keys: true);
    expect(await translateTextOnly('manual'), 'DeepL B');
  });

  for (final pinned in [true, false]) {
    test(
        'AI auto-resume requires the same local book and model (pinned=$pinned)',
        () async {
      await route(pinned ? 'pinned' : null);
      await devices['a']!.setString('fullTextTranslateService', 'ai');
      await sync('a');
      await sync('b');
      EpubTranslationSession open([String key = 'md5:original']) =>
          EpubTranslationSession(1, bookKey: key);
      final book = open()
        ..mode = TranslationModeEnum.bilingual
        ..setResume(TranslationResume.automatic);
      expect(await open('md5:other').translate('other'), isNull);
      expect(await open().translate('allowed'), 'AI B');
      expect(requests.single.model, pinned ? 'pinned' : 'default-B');
      if (pinned) {
        await route('second');
      } else {
        await devices['a']!.setString('aiProviders',
            jsonEncode([provider('A'), provider('B', model: 'second')]));
      }
      await sync('a');
      await sync('b');
      expect(book.refreshSettings(), isTrue);
      expect(await book.translate('in progress'), isNull);
      expect(await open().translate('re-opened'), isNull);
      expect(open().resume, TranslationResume.manual);
      expect(requests, hasLength(1));
      book.toggle();
      expect(await book.translate('explicit'), 'AI B');
      expect(requests.last.model, 'second');
    });
  }

  Future<_ReaderState?> mount(WidgetTester t, {bool pdf = false}) async {
    final book = _ActiveBook();
    ActiveReaderRegistry.attach(book);
    addTearDown(() => ActiveReaderRegistry.detach(book));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('zh', 'CN'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
                body: pdf
                    ? Stack(children: [
                        PdfContextMenuOverlay(
                          book: book.book,
                          chapterTitle: 'chapter',
                          selectedText: 'A selection.',
                          anchorCfi: 'anchor',
                          anchorPoint: const Offset(250, 130),
                          viewportSize: const Size(800, 600),
                          onNoteSaved: (_) {},
                          onNoteDeleted: (_) {},
                          onAskAi: (_) {},
                          onNarrateFromHere: (_) async {},
                          onDismiss: () {},
                        )
                      ])
                    : _Reader()))));
    await waitForScaffold(t);
    if (pdf) return null;
    return t.state<_ReaderState>(find.byType(_Reader));
  }

  for (final pdf in [false, true]) {
    for (final auto in [false, true]) {
      testWidgets(
          '${pdf ? "PDF" : "EPUB"} selection, local auto=$auto, follows B',
          (t) async {
        await t.runAsync(() async {
          await devices['a']!.setBool('autoTranslateSelection', !auto);
          await devices['b']!.setBool('autoTranslateSelection', auto);
          await devices['b']!
              .setString('translateServiceConfig_deepl', deepL('B'));
          await sync('a');
          await sync('b');
          await devices['a']!.setString('translateService', 'deepl');
          await sync('a');
          await sync('b');
        });
        expect(requests, isEmpty);
        final epub = await mount(t, pdf: pdf);
        if (epub != null) {
          await showContextMenu(epub, .1, .2, .5, .25, 'A selection.', 'anchor',
              null, false, Axis.horizontal);
        }
        await t.pump();
        if (!auto) {
          await t.pump(const Duration(seconds: 1));
          expect(find.byType(TranslationMenu), findsNothing);
          expect(requests, isEmpty);
          await t.tap(find.text('翻译').first);
          await t.pump();
        }
        expect(find.byType(TranslationMenu), findsOneWidget);
        await t.pump(const Duration(milliseconds: 220));
        final output = find.byKey(const ValueKey('selection-output'));
        for (var i = 0; i < 100 && output.evaluate().isEmpty; i++) {
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)));
          await t.pump(const Duration(milliseconds: 16));
        }
        expect(requests.single, (
          host: 'B',
          path: '/v2/translate',
          auth: 'DeepL-Auth-Key deepl-B',
          model: null,
        ));
        expect(t.widget<SelectableText>(output).data, 'DeepL B');
      });
    }
  }

  for (final state in ['off', 'running', 'keyless']) {
    testWidgets('open EPUB receives non-AI switch while $state', (t) async {
      await t.runAsync(() async {
        final b = devices['b']!;
        await b.setString(
            'translateServiceConfig_deepl',
            state == 'keyless'
                ? deepL('B').replaceAll('deepl-B', '   ')
                : deepL('B'));
        if (state != 'off') {
          await b.setString('bookTranslationModes', '{"1":"bilingual"}');
        }
        await sync('a');
        await sync('b');
        await devices['a']!.setString('fullTextTranslateService', 'deepl');
        await sync('a');
        Prefs().prefs = b;
      });
      final reader = (await mount(t))!;
      AnxToast.init(reader.context);
      await t.pump();
      final view = _WebView();
      reader.webViewController = view;
      await reader.setHandler(view);
      await view.handlers['onLoadEnd']!([]);
      view.scripts.clear();
      await t.runAsync(() => sync('b'));
      expect(
          view.scripts.single,
          contains(
              "setTranslationMode('${state == 'off' ? 'off' : 'bilingual'}', true,"));
      expect(requests, isEmpty);
      final result = await t.runAsync(view.translate);
      if (state == 'running') {
        expect(result, 'DeepL B');
        expect(requests.single.auth, 'DeepL-Auth-Key deepl-B');
      } else {
        expect(result, isNull);
        expect(requests, isEmpty);
      }
      expect(reader.ready, isTrue);
      if (state == 'keyless') {
        await t.pump();
        expect(find.text(L10n.of(reader.context).readerTranslationMissing),
            findsOneWidget);
        await t.pump(const Duration(seconds: 3));
        await t.pump(const Duration(seconds: 1));
      }
    });
  }
}
