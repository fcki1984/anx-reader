import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_sync_core/reading_skill.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('native reading catalog has a reviewed web counterpart', () {
    final catalog = jsonDecode(
      File('scripts/fixtures/reading_capabilities.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    // Search and skills are bound separately from the ordinary registry.
    final tools = [
      for (final definition in AiToolRegistry.definitions) definition.id,
      TavilySearchTool.id,
      LoadReadingSkill.id,
    ];
    expect(tools, unorderedEquals((catalog['tools'] as Map).keys));
    expect(ReadingSkill.values.map((skill) => skill.name),
        unorderedEquals(catalog['skills'] as List));
    expect(OcrEngine.values.map((e) => e.name),
        unorderedEquals((catalog['ocr'] as Map).keys));
    expect({
      for (final model in LocalModel.values)
        model.key: {'dimensions': model.dimensions, 'bytes': model.bytes},
    }, catalog['models']);
  });
}
