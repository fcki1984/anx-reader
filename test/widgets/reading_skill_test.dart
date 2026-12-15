import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });
  test(
      'Skills are fixed, genre-specific and cannot store goals or create a method',
      () {
    final tool = LoadReadingSkill();
    final before = Prefs().prefs.getKeys();
    expect(ReadingSkill.values.length, greaterThanOrEqualTo(20));
    for (final skill in ReadingSkill.values) {
      expect(tool.run({'genre': skill.name})['method'], skill.procedure);
    }
    expect(ReadingSkill.values.map((s) => s.procedure).toSet().length,
        ReadingSkill.values.length);
    expect(() => tool.run({'genre': 'custom'}), throwsFormatException);
    expect(() => tool.run({'genre': 'history', 'goal': 'my goal'}),
        throwsFormatException);
    expect(Prefs().prefs.getKeys(), before);
    Prefs().useReadingSkills = false;
    expect(() => tool.run({'genre': 'history'}), throwsStateError);
  });
  test(
      'A book conversation only fetches the requested method. Free chat and disabled skills do not load methods.',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ref = _LocalRef();
    addTearDown(() async {
      ref.container.dispose();
      await server.close(force: true);
    });
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      final output = requests.length == 1
          ? {
              'type': 'function_call',
              'id': 'fc_1',
              'call_id': 'call_1',
              'name': LoadReadingSkill.id,
              'arguments': jsonEncode({'genre': 'philosophy'})
            }
          : {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': 'Try a counterexample.'}
              ]
            };
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [output]
      }));
      await request.response.close();
    });
    final provider = AiProvider(
        id: 'fixture',
        title: 'Fixture',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Prefs().enabledAiToolIds = [];
    final book = Book.mock().copyWith(title: 'Meditations');
    final sources = ChatBookSources(book.id, skillBook: book);
    Future<String> ask(ChatBookSources? sources) =>
        aiGenerateStream([ChatMessage.humanText('How can I test this claim?')],
                explicitProvider: provider,
                ref: ref,
                useAgent: true,
                sources: sources)
            .last;
    final result = await ask(sources);
    expect(requests, hasLength(2));
    expect(requests.first['tools'].toString(), contains(LoadReadingSkill.id));
    expect(requests.first.toString(),
        isNot(contains(ReadingSkill.philosophy.procedure)));
    expect(requests[1]['input'].toString(),
        contains(ReadingSkill.philosophy.procedure));
    expect(requests[1]['input'].toString(),
        isNot(contains(ReadingSkill.history.procedure)));
    final step = parseReasoningContent(result).toolSteps.single;
    expect(step.output, isNull);
    expect(step.input, contains('philosophy'));
    await ask(null);
    expect(requests.last['tools'].toString(),
        isNot(contains(LoadReadingSkill.id)));
    Prefs().useReadingSkills = false;
    await ask(sources);
    expect(requests.last['tools'].toString(),
        isNot(contains(LoadReadingSkill.id)));
  });
}
