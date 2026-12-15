import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:freezed_annotation/freezed_annotation.dart';

part 'ai_provider.freezed.dart';
part 'ai_provider.g.dart';

/// AI protocol type enumeration
enum AiProtocol {
  openai('openai'),
  responses('responses'),
  claude('claude'),
  gemini('gemini');

  const AiProtocol(this.code);
  final String code;

  static AiProtocol fromCode(String code) {
    return AiProtocol.values.firstWhere(
      (e) => e.code == code,
      orElse: () => AiProtocol.openai,
    );
  }
}

@freezed
abstract class AiProvider with _$AiProvider {
  const AiProvider._();

  @JsonSerializable(explicitToJson: true)
  const factory AiProvider({
    // UUID for custom providers, fixed id for built-in ones
    @JsonKey(required: true, disallowNullValue: true, fromJson: _requiredString)
    required String id,
    // Display name
    @JsonKey(required: true, disallowNullValue: true, fromJson: _requiredString)
    required String title,
    // Asset path for built-in providers
    @JsonKey(fromJson: _nullableString) String? logoAsset,
    // API endpoint URL
    @JsonKey(required: true, disallowNullValue: true, fromJson: _requiredString)
    required String url,
    // Protocol type
    @_AiProtocolConverter() required AiProtocol protocol,
    // Whether this provider is enabled
    @Default(true) bool enabled,
    // Whether this is a built-in provider (cannot be deleted)
    @Default(false) bool isBuiltin,
    // List of API keys
    @Default([]) List<AiApiKey> apiKeys,
    // Current selected model
    @JsonKey(fromJson: _stringOrEmpty) @Default('') String model,
    @Default(<String>[]) List<String> models,
    @Default(<String, String>{}) Map<String, String> modelProtocols,
    @JsonKey(fromJson: _contextLimits)
    @Default(<String, int>{})
    Map<String, int> modelContextLimits,
    // OpenAI reasoning effort
    @_AiReasoningEffortConverter()
    @Default(AiReasoningEffort.auto)
    AiReasoningEffort reasoningEffort,
    // Current round-robin key index
    @Default(0) int keyIndex,
    // Creation time
    @_LenientDateTimeConverter() DateTime? createdAt,
    // Last update time
    @_LenientDateTimeConverter() DateTime? updatedAt,
  }) = _AiProvider;

  factory AiProvider.fromJson(Map<String, dynamic> json) =>
      _$AiProviderFromJson(json);

  List<String> get availableModels => {
        for (final id in [model, ...models])
          if (id.trim().isNotEmpty) id.trim(),
      }.toList();

  AiProtocol protocolFor(String model) {
    final code = modelProtocols[model.trim()];
    return AiProtocol.values.where((p) => p.code == code).firstOrNull ??
        protocol;
  }

  /// Get the current active API key (based on enabled keys and keyIndex)
  String? get currentApiKey {
    final enabledKeys =
        apiKeys.where((k) => k.enabled && k.key.trim().isNotEmpty).toList();
    if (enabledKeys.isEmpty) return null;
    final index = keyIndex % enabledKeys.length;
    return enabledKeys[index].key;
  }

  /// Check if this provider has any enabled API keys
  bool get hasValidKey {
    return apiKeys.any((k) => k.enabled && k.key.trim().isNotEmpty);
  }
}

@freezed
abstract class AiApiKey with _$AiApiKey {
  const AiApiKey._();

  const factory AiApiKey({
    // UUID; generated from the current time when missing or empty
    @JsonKey(fromJson: _apiKeyId) required String id,
    // API key value
    @JsonKey(required: true, disallowNullValue: true, fromJson: _requiredString)
    required String key,
    // Whether this key is enabled
    @Default(true) bool enabled,
    // Optional label/note for this key
    @JsonKey(fromJson: _nullableString) String? label,
    // Creation time
    @_LenientDateTimeConverter() DateTime? createdAt,
  }) = _AiApiKey;

  factory AiApiKey.fromJson(Map<String, dynamic> json) =>
      _$AiApiKeyFromJson(json);
}

// Lenient JSON helpers: stored configs may come from older versions or be
// hand-edited, so coerce scalars to strings instead of failing on type casts.
// Required keys are enforced by `required`/`disallowNullValue` above, which
// isolate malformed entries when reading the provider list.

String _requiredString(Object? value) {
  if (value == null) {
    throw const FormatException('Required string value was null');
  }
  return value.toString();
}

String? _nullableString(Object? value) => value?.toString();

String _stringOrEmpty(Object? value) => value?.toString() ?? '';

bool isValidContextLimit(int tokens) => tokens >= 1024 && tokens <= 10000000;

Map<String, int> _contextLimits(Object? data) => data is Map
    ? {
        for (final entry in data.entries)
          if (entry.value case int tokens when isValidContextLimit(tokens))
            entry.key.toString(): tokens,
      }
    : {};

String _apiKeyId(Object? value) {
  final id = value?.toString() ?? '';
  return id.isEmpty ? DateTime.now().microsecondsSinceEpoch.toString() : id;
}

class _AiProtocolConverter implements JsonConverter<AiProtocol, Object?> {
  const _AiProtocolConverter();

  @override
  AiProtocol fromJson(Object? json) =>
      AiProtocol.fromCode(json?.toString() ?? AiProtocol.openai.code);

  @override
  Object? toJson(AiProtocol object) => object.code;
}

class _AiReasoningEffortConverter
    implements JsonConverter<AiReasoningEffort, Object?> {
  const _AiReasoningEffortConverter();

  @override
  AiReasoningEffort fromJson(Object? json) =>
      AiReasoningEffort.fromCode(json?.toString());

  @override
  Object? toJson(AiReasoningEffort object) => object.code;
}

class _LenientDateTimeConverter implements JsonConverter<DateTime?, Object?> {
  const _LenientDateTimeConverter();

  @override
  DateTime? fromJson(Object? json) =>
      json == null ? null : DateTime.tryParse(json.toString());

  @override
  Object? toJson(DateTime? object) => object?.toIso8601String();
}
