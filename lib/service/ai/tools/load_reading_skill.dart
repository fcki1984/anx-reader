import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/tools/base_tool.dart';

/// Function-calling adapter. The model can load one published procedure.
/// No book text, user profile or writable storage is exposed to it.
class LoadReadingSkill extends RepositoryTool<JsonMap, JsonMap> {
  LoadReadingSkill()
      : super(
            name: id,
            description:
                'For book interpretation or reading advice, load the most useful genre skill before answering. Choose by the book and question. For pure lookup or a simple fact, skip. Fiction and drama use literature, essays use poetry, social science uses society. Use the procedure to help the reader, without reciting the procedure. Ask about the obstacle if unclear.',
            inputJsonSchema: {
              'type': 'object',
              'properties': {
                'genre': {
                  'type': 'string',
                  'enum': ReadingSkill.values.map((s) => s.name).toList()
                }
              },
              'required': ['genre'],
              'additionalProperties': false,
            });
  static const id = 'load_reading_skill';
  @override
  JsonMap parseInput(JsonMap json) => json;
  @override
  JsonMap run(JsonMap input) {
    if (!Prefs().useReadingSkills) throw StateError('Reading skills disabled');
    final match =
        ReadingSkill.values.where((s) => s.name == input['genre']).firstOrNull;
    if (input.length != 1 || match == null)
      throw const FormatException('Unknown reading skill');
    return {'genre': match.name, 'method': match.procedure};
  }
}
