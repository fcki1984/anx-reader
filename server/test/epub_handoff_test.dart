import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/import/legacy_modules.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
      'a damaged local attachment blocks import while a missing one preserves the conversation',
      () {
    final dir = Directory.systemTemp.createTempSync('anx-epub-history-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fixture =
        jsonDecode(File('test/fixtures/frozen/export.json').readAsStringSync());
    final chat = fixture['docs/ai_history.json'].single;
    const name = 'img_0123456789abcdef.jpg';
    chat['messages'][0]['content'] = {
      'type': 'multi_modal',
      'parts': [
        {'type': 'text', 'content': '网页新想法的原文。'},
        {'type': 'image', 'data': 'anx-img-cache://$name'},
      ],
    };
    File(p.join(dir.path, 'ai_history.json'))
        .writeAsStringSync(jsonEncode([chat]));
    const book = {7: 'md5:cb81497a4290b9132b5689432655242f'};
    final missing = LegacyModules(dir.path)..readLocal(book);
    expect(missing.errors, isEmpty);
    expect(missing.history.missingImages, 1);
    final row = missing.history.rows.values.single;
    expect(row['bookKey'], book[7]);
    final messages = ConversationCodec.web(row, 1)['messages'];
    expect(messages[0]['content'], '网页新想法的原文。');
    expect(messages[0]['missingImage'], isTrue);
    expect(messages[1]['content'], '合成回答');
    final bad = File(p.join(dir.path, 'ai_history_images', name));
    bad.parent.createSync();
    bad.writeAsBytesSync([0, 1, 2]);
    final corrupt = LegacyModules(dir.path)..readLocal(book);
    expect(corrupt.errors, contains('ai_history.json'));
    expect(corrupt.history.rows, isEmpty);
    expect(corrupt.history.missingImages, 0);
  });
}
