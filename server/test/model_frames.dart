import 'dart:convert';
import 'package:anx_cloud_server/services/model_transport.dart' show Json;

Json toolCall(String id, String name) => {
      'call_id': id,
      'type': 'function_call',
      'name': name,
      'arguments': '{}',
    };

Json modelFrame(String protocol, List<Json> calls) {
  switch (protocol) {
    case 'responses':
      return {
        'output': calls.isNotEmpty
            ? calls
            : [
                {
                  'type': 'message',
                  'content': [
                    {'type': 'output_text', 'text': 'done'}
                  ]
                }
              ]
      };
    case 'gemini':
      return {
        'candidates': [
          {
            'content': {
              'role': 'model',
              'parts': [
                if (calls.isEmpty) {'text': 'done'},
                for (final c in calls)
                  <String, dynamic>{
                    'functionCall': {
                      'id': c['call_id'],
                      'name': c['name'],
                      'args': jsonDecode(c['arguments'])
                    }
                  }
              ]
            }
          }
        ]
      };
    case 'anthropic':
      return {
        'content': [
          if (calls.isEmpty) {'type': 'text', 'text': 'done'},
          for (final c in calls)
            {
              'type': 'tool_use',
              'id': c['call_id'],
              'name': c['name'],
              'input': jsonDecode(c['arguments'])
            }
        ]
      };
    default:
      return {
        'choices': [
          {
            'message': {
              'role': 'assistant',
              if (calls.isEmpty)
                'content': 'done'
              else
                'tool_calls': [
                  for (final c in calls)
                    {
                      'id': c['call_id'],
                      'type': 'function',
                      'function': {
                        'name': c['name'],
                        'arguments': c['arguments']
                      }
                    }
                ]
            }
          }
        ]
      };
  }
}
