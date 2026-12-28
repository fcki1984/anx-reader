import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_sync_core/chat_transcript.dart' show chatImagePlaceholder;
import 'package:test/test.dart';

void main() {
  test('a missing attachment preserves the book, excerpt and answer', () {
    const key = 'md5:cb81497a4290b9132b5689432655242f';
    final session = ConversationCodec.web({
      'id': 'discussion',
      'bookKey': key,
      'updatedAt': 123000,
      'completed': true,
      'messages': [
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'text', 'content': '网页新想法的原文。'},
              {'type': 'text', 'content': chatImagePlaceholder},
            ],
          },
        },
        {'type': 'ai', 'content': '合成回答', 'toolCalls': []},
      ],
    }, 1);
    expect(session['bookKey'], key);
    final messages = session['messages'];
    expect(messages[0]['content'], '网页新想法的原文。');
    expect(messages[0]['missingImage'], isTrue);
    expect(messages[1]['content'], '合成回答');
  });
}
