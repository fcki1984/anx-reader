import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/certificate_trust_page.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    Prefs().prefs = await SharedPreferences.getInstance();
    Prefs().prefs.setString(
        'webdavInfo',
        jsonEncode({
          'url': 'https://reader.example:8443/path/dav',
          'username': 'private-user',
          'password': 'private-password',
        }));
    Prefs().saveAiProviders([
      const AiProvider(
        id: 'local-openai',
        title: 'Local OpenAI',
        url:
            'https://embedded-user:embedded-pass@ai.example:9443/v1/chat/completions?secret=value',
        protocol: AiProtocol.openai,
      ),
      const AiProvider(
        id: 'claude-service',
        title: 'Claude',
        url: 'https://claude.example/v1/messages',
        protocol: AiProtocol.claude,
      ),
    ]);
    await TavilySettings(enabled: true, url: 'https://search.example/search')
        .save();
  });

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: const CertificateTrustPage(),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('offers only connected service types and uses clean site URLs',
      (tester) async {
    await pumpPage(tester);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    expect(find.text('WebDAV'), findsNWidgets(2));
    expect(find.text('AI provider · Local OpenAI'), findsOneWidget);
    expect(find.text('Tavily search'), findsOneWidget);
    expect(find.text('AI provider · Claude'), findsNothing);
    await tester.tap(find.text('WebDAV').last);
    await tester.pumpAndSettle();
    expect(find.text('https://reader.example:8443'), findsOneWidget);
    expect(find.textContaining('private-user'), findsNothing);
    expect(find.textContaining('private-password'), findsNothing);
    expect(find.textContaining('embedded-user'), findsNothing);
    expect(find.textContaining('embedded-pass'), findsNothing);
    expect(find.textContaining('/path/dav'), findsNothing);
    expect(find.textContaining('secret=value'), findsNothing);
    expect(find.text('Read certificate'), findsOneWidget);
    expect(find.text('Trust this certificate'), findsNothing);
    expect(find.textContaining('no service request or credentials'),
        findsOneWidget);
  });

  testWidgets('selecting a service changes the prefilled HTTPS origin',
      (tester) async {
    await pumpPage(tester);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI provider · Local OpenAI').last);
    await tester.pumpAndSettle();
    expect(find.text('https://ai.example:9443'), findsOneWidget);
    expect(find.textContaining('/v1'), findsNothing);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.text('Trust this certificate'), findsNothing);
  });

  testWidgets('shows saved service and fingerprint with a revoke action',
      (tester) async {
    await CertificateTrustService.confirm(
      serviceId: 'webdav',
      preview: const CertificatePreview(
        url: 'https://reader.example:8443',
        host: 'reader.example',
        port: 8443,
        sha256:
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
      ),
    );
    await pumpPage(tester);
    expect(find.text('WebDAV'), findsNWidgets(2));
    expect(find.text('https://reader.example:8443'), findsNWidgets(2));
    expect(find.text('Revoke'), findsOneWidget);
    expect(find.textContaining('0123 4567 89AB CDEF'), findsOneWidget);
  });
}
