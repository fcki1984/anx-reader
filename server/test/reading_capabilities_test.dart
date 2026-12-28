import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_sync_core/reading_skill.dart';
import 'package:test/test.dart';

void main() {
  test('cloud indexes use the same release, width and file sizes as clients',
      () {
    final catalog = jsonDecode(
      File('../scripts/fixtures/reading_capabilities.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect({
      for (final model in SemanticModel.values)
        model.key: {
          'dimensions': model.width,
          'bytes': model.modelBytes + model.tokenizerBytes,
        },
    }, catalog['models']);
    expect(ReadingSkill.values.map((skill) => skill.name),
        unorderedEquals(catalog['skills'] as List));
  });
}
