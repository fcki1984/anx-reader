import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';

/// Multimodal Vision AI OCR service for extracting text and LaTeX formulas
/// from scanned/image-only PDF screenshots.
class AiOcrService {
  static Stream<String> recognizeImageStream(
    Uint8List imageBytes, {
    String? bookTitle,
    int? pageNumber,
    WidgetRef? ref,
  }) async* {
    final baseInstruction = generatePromptOcr().buildString().trim();
    final contextHint = <String>[
      if (bookTitle != null && bookTitle.trim().isNotEmpty)
        'Book: ${bookTitle.trim()}',
      if (pageNumber != null && pageNumber > 0) 'Page: $pageNumber',
    ].join(' | ');

    final promptText = contextHint.isEmpty
        ? baseInstruction
        : '$baseInstruction\n\n[$contextHint]';

    final humanMessage = ChatMessage.human(
      ChatMessageContent.multiModal([
        ChatMessageContent.text(promptText),
        ChatMessageContent.image(
          data: base64Encode(imageBytes),
          mimeType: 'image/png',
        ),
      ]),
    );

    final visionProviderId = Prefs().aiVisionProviderId;
    await for (final chunk in aiGenerateStream(
      [humanMessage],
      identifier: visionProviderId,
      useAgent: false,
      ref: ref,
    )) {
      final envelope = splitReasoningEnvelope(chunk);
      yield envelope.answerContent.trim();
    }
  }
}
