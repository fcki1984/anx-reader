import 'package:anx_sync_core/memory_candidates.dart';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';

enum MemoryCheckResult {
  saved,
  noNew,
  skippedInput,
  skippedDuplicate,
  skippedModel,
  stopped,
  failed,
  invalidResult,
}

typedef MemoryCheck = ({
  DateTime time,
  MemoryCheckResult result,
  AiFailure? failure
});

/// Explicitly local settings. Syncing a model choice or enabling ordinary
/// chat must never authorize background requests on another installation.
abstract final class MemoryBackground {
  static const _base = 'localReadingMemory.personal.background.';
  static String get _prefix => CloudAi.receiptKey(_base);
  static String get _config => CloudAi.scopedKey('${_base}config');
  static String get _usage => '${_prefix}usage';
  static String get _lastCheck => '${_prefix}lastCheck';
  static final _running = <CancelableLangchainRunner, String>{};

  static void cancelSession(String session) {
    for (final runner in _running.keys.toList()) {
      if (_running[runner] == session) {
        _running.remove(runner);
        runner.cancel();
      }
    }
  }

  static void cancelAll() {
    for (final session in _running.values.toSet()) {
      cancelSession(session);
    }
  }

  static Map _read(String key) {
    try {
      return jsonDecode(Prefs().prefs.getString(key) ?? '{}') as Map;
    } catch (_) {
      return const {};
    }
  }

  static AiRoute? get route {
    if (cloudTaskManaged('memory')) return cloudOptionalRoute('memory');
    final value = _read(_config);
    if (value case {'providerId': String id, 'model': String model}) {
      if (id.isNotEmpty && model.isNotEmpty) {
        return AiRoute(
            providerId: id,
            model: model,
            endpoint: value['endpoint']?.toString());
      }
    }
    return null;
  }

  static bool get enabled => _read(_config)['enabled'] == true;
  static AiReasoningEffort get effort => cloudTaskManaged('memory')
      ? cloudOptionalEffort('memory')
      : AiReasoningEffort.fromCode(_read(_config)['effort']?.toString());

  static AiProvider? get target {
    final selection = route;
    if (selection == null) return null;
    final provider = resolveAiProvider(loadAiProviders(), AiScenario.chat,
        override: selection);
    if (provider == null ||
        !CloudAi.available(provider) ||
        provider.url.trim().isEmpty) {
      return null;
    }
    return provider.copyWith(
        reasoningEffort:
            supportsScenarioEffort(AiScenario.chat, provider, provider.model)
                ? effort
                : AiReasoningEffort.auto);
  }

  static Future<void> configure(AiRoute? selection,
      {required bool enabled,
      AiReasoningEffort effort = AiReasoningEffort.auto}) async {
    await _saveConfig({
      if (!cloudTaskManaged('memory'))
        ...?selection?.localSelection(loadAiProviders()),
      'enabled': selection != null && enabled,
      if (!cloudTaskManaged('memory')) 'effort': effort.code,
      if (customRules != null) 'rules': customRules,
    });
  }

  static String? get customRules {
    final value = _read(_config)['rules'];
    return value is String && value.trim().isNotEmpty ? value.trim() : null;
  }

  static Future<void> setRules(String rules) {
    final config = Map.of(_read(_config))..remove('rules');
    if (rules.trim().isNotEmpty) config['rules'] = rules.trim();
    return _saveConfig(config);
  }

  static Future<void> _saveConfig(Map config) async {
    cancelAll();
    await Prefs().prefs.setString(_config, jsonEncode(config));
    PersonalMemory.changes.value++;
  }

  static MemoryCheck? get lastCheck {
    final data = _read(_lastCheck);
    if (data case {'time': String time, 'result': String result}) {
      final date = DateTime.tryParse(time);
      final status =
          MemoryCheckResult.values.where((r) => r.name == result).firstOrNull;
      if (date != null && status != null) {
        return (
          time: date.toLocal(),
          result: status,
          failure: AiFailure.values
              .where((f) => f.name == data['failure'])
              .firstOrNull,
        );
      }
    }
    return null;
  }

  static int get calls => _read(_usage)['calls'] as int? ?? 0;
  static AiMessageUsage get usage => AiMessageUsage.fromJson(_read(_usage));

  /// Called after a successful ordinary text reply. Each invocation examines
  /// only its final turn, including when the chat predates opt-in.
  static Future<void> schedule(
      String session, List<ChatMessage> messages) async {
    if (!enabled || session.isEmpty || messages.length < 2) return;
    final statusKey = _lastCheck;
    late final MemoryCheckResult result;
    AiFailure? failure;
    try {
      result = await _extract(session, messages);
    } catch (error) {
      failure = AiFailure.classify(error);
      result = MemoryCheckResult.failed;
    }
    try {
      // Keep only the latest local outcome, never the reader's text, session
      // identifier, model output or a provider error that might contain them.
      await Prefs().prefs.setString(
          statusKey,
          jsonEncode({
            'time': DateTime.now().toUtc().toIso8601String(),
            'result': result.name,
            if (failure != null) 'failure': failure.name,
          }));
      PersonalMemory.changes.value++;
    } catch (_) {
      // Local status reporting must never interrupt the chat.
    }
  }

  static Future<MemoryCheckResult> _extract(
      String session, List<ChatMessage> messages) async {
    final runner = CancelableLangchainRunner();
    var claimed = false;
    try {
      final user = messages[messages.length - 2];
      final reply = messages.last;
      if (user is! HumanChatMessage ||
          user.content is! ChatMessageContentText ||
          reply is! AIChatMessage ||
          reply.content.trim().isEmpty ||
          parseReasoningContent(chatMessageDisplayContent(reply))
              .toolSteps
              .any((step) => step.name == 'personal_memory')) {
        return MemoryCheckResult.skippedInput;
      }
      final sentences = MemoryCandidates.sentences(user.contentAsString);
      if (sentences.isEmpty) return MemoryCheckResult.skippedInput;
      final provider = target;
      if (provider == null) return MemoryCheckResult.skippedModel;
      final marker = '${_prefix}last.${sha256.convert(utf8.encode(session))}';
      final fingerprint = sha256
          .convert(utf8.encode(jsonEncode([messages.length, sentences])))
          .toString();
      final prefs = Prefs().prefs;
      if (prefs.getString(marker) == fingerprint) {
        return MemoryCheckResult.skippedDuplicate;
      }
      // Claim before the first network await so duplicate completions and
      // later retries cannot bill twice or recreate an entry after deletion.
      _running[runner] = session;
      claimed = true;
      bool current() =>
          _running.containsKey(runner) && enabled && target == provider;
      if (!await prefs.setString(marker, fingerprint)) {
        return MemoryCheckResult.failed;
      }
      if (!current()) return MemoryCheckResult.stopped;
      final usageKey = _usage;
      String result;
      try {
        result = await aiGenerateStream([
          ChatMessage.system(
              '${customRules ?? MemoryCandidates.defaultRules} ${MemoryCandidates.constraints}'),
          ChatMessage.humanText(jsonEncode(sentences)),
        ], explicitProvider: provider, isCurrent: current, runner: runner)
            .last
            .timeout(const Duration(seconds: 60));
      } finally {
        runner.cancel();
        final previous = _read(usageKey);
        await prefs.setString(
            usageKey,
            jsonEncode({
              'calls': (previous['calls'] as int? ?? 0) + 1,
              ...AiMessageUsage.fromJson(previous).plus(runner.usage).toJson(),
            }));
        PersonalMemory.changes.value++;
      }
      if (!current()) return MemoryCheckResult.stopped;
      final answer = parseReasoningContent(result)
          .answerTimeline
          .map((e) => e.text ?? '')
          .join();
      final Set<int> valid;
      try {
        valid = MemoryCandidates.selected(answer, sentences.length);
      } on FormatException {
        return MemoryCheckResult.invalidResult;
      }
      var saved = false;
      for (final i in valid) {
        if (!current()) return MemoryCheckResult.stopped;
        final text = sentences[i];
        if (PersonalMemory.all()
            .any((m) => m.text.toLowerCase() == text.toLowerCase())) {
          continue;
        }
        await PersonalMemory(PersonalMemory.newId(), text, const [], true, null,
                automatic: true)
            .save();
        saved = true;
      }
      return saved ? MemoryCheckResult.saved : MemoryCheckResult.noNew;
    } catch (_) {
      if (claimed && !_running.containsKey(runner)) {
        return MemoryCheckResult.stopped;
      }
      rethrow;
    } finally {
      _running.remove(runner);
    }
  }
}
