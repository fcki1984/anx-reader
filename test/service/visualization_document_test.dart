import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/visualization_document.dart';
import 'package:flutter_test/flutter_test.dart';

String _child(String host) => utf8.decode(base64Decode(
    RegExp(r"atob\('([A-Za-z0-9+/=]+)'\)").firstMatch(host)!.group(1)!));

void main() {
  test('untrusted markup cannot close either document or edit its policy', () {
    const attack = '</script></iframe><script>window.injected=true</script>';
    final host = visualizationDocument(
      html: '<div>$attack</div>',
      dark: true,
      language: 'en"><script>bad()</script>',
      errorText: attack,
    );
    final child = _child(host);
    expect(host, contains('lang="en"'));
    expect(host, contains('sandbox="allow-scripts"'));
    expect(host, isNot(contains('allow-same-origin')));
    expect(host, isNot(contains('bad()')));
    for (final doc in [host, child]) {
      expect(doc, isNot(contains(attack)));
      expect('</script>'.allMatches(doc), hasLength(1));
      expect(doc, contains("default-src 'none'"));
      expect(doc, contains("frame-src 'none'"));
      expect(doc, contains("connect-src 'none'"));
      expect(doc, contains("form-action 'none'"));
      expect(doc, contains("base-uri 'none'"));
      expect(doc, isNot(contains("'unsafe-eval'")));
      final nonce = RegExp("script-src 'nonce-([^']+)'").firstMatch(doc)![1];
      expect(doc, contains('<script nonce="$nonce">'));
    }
    expect(_child(child), '<div>$attack</div>');
    expect(child, contains('"theme":"dark"'));
    expect(host, contains('event.source !== frame.contentWindow'));
    expect(host, contains("event.origin !== 'null'"));
  });

  test('fresh CSP nonce and byte limit also apply to restored tool results',
      () {
    String render(String html) =>
        visualizationDocument(html: html, dark: false, language: 'ar');
    final first = render('hello');
    expect(render('hello'), isNot(first));
    expect(first, contains('dir="rtl"'));
    expect(_child(render('界' * 90000)), contains("atob('')"));
    expect(render('<' * 262144).length, lessThan(1024 * 1024));
  });

  // Optional offline smoke test. Set CHROMIUM_BIN and make playwright-core
  // available to Node. No browser, module or external asset is downloaded.
  if (Platform.environment.containsKey('CHROMIUM_BIN')) {
    test('real opaque frame renders controls and rejects unauthorized actions',
        () async {
      final script = await Process.start('node', [
        'test/visualization_document_test.cjs',
      ]);
      final output = script.stdout.transform(utf8.decoder).join();
      final errors = script.stderr.transform(utf8.decoder).join();
      script.stdin.write(jsonEncode({
        'oversize': visualizationDocument(
            html: '超' * 90000, dark: false, language: 'zh-CN'),
        'bond': visualizationDocument(
            html: File('test/fixtures/visualization_bond.html')
                .readAsStringSync(),
            dark: false,
            language: 'zh-CN'),
        for (final e in _samples.entries)
          e.key: visualizationDocument(
              html: e.value, dark: true, language: 'zh-CN'),
      }));
      await script.stdin.close();
      expect(await script.exitCode, 0, reason: await errors);
      expect(await output, contains('PASS'));
    });
  }
}

const _samples = {
  'ui': '''
<style>output{color:rgb(10,20,30)}</style>
<input type="range" id="year" value="1990" min="1990" max="2000">
<output id="out"></output><button id="ask">Ask</button>
<svg viewBox="0 0 200 60"><circle id="dot" cx="30" cy="30" r="15"/></svg>
<canvas id="chart" width="100" height="50"></canvas>
<script>
const y=document.getElementById('year');
const out=document.querySelector('#out');
out.textContent=window.openwebui.context.language;
y.addEventListener('input',()=>out.textContent=y.value);
document.getElementById('ask').addEventListener('click',()=>{
  openwebui.sendMessage('继续讨论 🛶');
  openwebui.sendMessage('second');
});
const dot=document.getElementById('dot');
dot.setAttribute('fill','blue');
const ctx=document.querySelector('canvas').getContext('2d');
ctx.fillStyle='red';ctx.fillRect(1,1,20,20);
const caption=document.createElement('p');
caption.textContent=openwebui.context.theme;
document.body.appendChild(caption);
</script>''',
  'hostile': '''
<style>@import url(https://example.invalid/css);</style>
<base href="https://example.invalid/">
<meta http-equiv="refresh" content="0;url=https://example.invalid">
<link rel="preconnect" href="https://example.invalid">
<iframe src="https://example.invalid"></iframe>
<object data="file:///private.txt"></object><form action="https://example.invalid"></form>
<a href="https://example.invalid">Go</a>
<img src="https://example.invalid/image" onerror="parent.postMessage({draft:'oops'},'*')">
<svg><use href="https://example.invalid/svg"/><foreignObject><iframe></iframe></foreignObject></svg>
<script src="https://example.invalid/script"></script>
<p id="status" style="background:url(https://example.invalid/bg)">test</p>
<button id="safe">try</button>
<script>
const statusNode=document.getElementById('status');
statusNode.textContent=[
  typeof window.parent,typeof window.top,typeof window.flutter_inappwebview,
  typeof window.chrome,typeof document.cookie,typeof localStorage,typeof indexedDB,
  typeof RTCPeerConnection,typeof fetch,typeof WebSocket,typeof window.open
].join(' ');
statusNode.setAttribute('onclick','parent.postMessage("failed","*")');
statusNode.style.backgroundImage='url(https://example.invalid/another)';
postMessage(['create',-12,'iframe',false]);postMessage(['append',0,-12]);
postMessage(['attr',0,'onload','location.href="https://example.invalid"']);
openwebui.sendMessage('automatic');
setTimeout(()=>postMessage(['draft',0,'timer']),100);
document.getElementById('safe').addEventListener('click',()=>{
  openwebui.sendMessage('x'.repeat(16001));
});
</script>''',
  'static': '<p>阅读</p><details><summary>More</summary>Hello</details>',
  'exit': '''<p>Static text</p><button id="leave">Leave</button>
<script>
document.getElementById('leave').addEventListener('click', () => {
  openwebui.sendMessage('pending draft');
  close();
});
</script>''',
  'error': '<p>Static text</p><script>throw new Error("broken")</script>',
  'quota':
      '<p>Static text</p><script>for(let i=0;i<5;i++)document.createElement("canvas");</script>',
  'busy': '<p>Static text</p><script>while(true){}</script>',
};
