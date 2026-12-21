import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/azure_tts_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('escapes XML special characters in Azure SSML text', () async {
    SharedPreferences.setMockInitialValues({'ttsService': 'azure'});
    await Prefs().initPrefs();
    final provider = AzureTtsProvider();
    provider.saveConfig({'key': 'offline-test', 'region': 'westus'});
    const text = 'Q&A <book> says "read" and it\'s fine';

    final audio = await http.runWithClient(
      () => provider.speak(text, "en-US-Test'&", 0.8, 1.3),
      () => MockClient((request) async {
        expect(request.url.host, 'westus.tts.speech.microsoft.com');
        expect(request.headers['Content-Type'],
            startsWith('application/ssml+xml'));
        final ssml = utf8.decode(request.bodyBytes);
        expect(
            ssml,
            contains(
                'Q&amp;A &lt;book&gt; says &quot;read&quot; and it&apos;s fine'));
        expect(ssml, isNot(contains('Q&A <book>')));
        expect(ssml, contains("name='en-US-Test&apos;&amp;'"));
        expect(ssml, contains("rate='-20%' pitch='+30%'"));
        return http.Response.bytes([1, 2, 3], 200);
      }),
    );

    expect(audio, [1, 2, 3]);
  });
}
