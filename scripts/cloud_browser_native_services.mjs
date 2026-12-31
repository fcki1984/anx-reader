// Local, isolated browser/real server check for the shared native web surface.
// Run with DART, BROWSER_TOOLS (Playwright Core, Chromium, Poppler), REPORT_DIR.
// Local synthetic HTTP destinations only. Never accepts an external hub or credentials.
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, rm, readFile } from 'node:fs/promises';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
import { request } from 'node:https';
import http from 'node:http';
import { randomBytes, createHash } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const tools = resolve(process.env.BROWSER_TOOLS || join(repo + '-review', 'work/pdf'));
const { chromium } = await import(join(tools, 'node_modules/playwright-core/index.mjs'));
const executable = process.env.DART || 'dart';
const env = {
  ...process.env,
  PATH: join(tools, 'root/usr/bin') + ':' + process.env.PATH,
  LD_LIBRARY_PATH: join(tools, 'root/usr/lib/x86_64-linux-gnu'),
  FONTCONFIG_FILE: join(tools, 'plain.conf'),
  no_proxy: '127.0.0.1',
  NO_PROXY: '127.0.0.1',
};
const work = await mkdtemp(join(tmpdir(), 'anx-host-services-'));
const report = process.env.REPORT_DIR;
const password = randomBytes(16).toString('hex');
const keys = Object.fromEntries(
  ['ai', 'tts', 'search'].map((name) => [name, randomBytes(20).toString('hex')]),
);
const confidential = [password, ...Object.values(keys)];
const violations = [],
  calls = [],
  writes = [],
  pageErrors = [];
const clean = (value, label) => {
  const raw = JSON.stringify(value);
  assert(!confidential.some((k) => raw.includes(k)), 'private data in ' + label);
};
const wait = async (check, label) => {
  for (let i = 0; i < 130; i++) {
    if (await check()) return;
    await delay(100);
  }
  throw Error('Timed out waiting for ' + label);
};
let dart, vite, browser, provider, focus;
const snap = async (p, name) => {
  if (!report) return;
  await mkdir(report, { recursive: true });
  await p.screenshot({ path: join(report, name + '.png') });
};
const serverSource = `
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf_io.dart' as shelf;
class LocalOnly extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client=super.createHttpClient(context);
    client.findProxy=(_) => 'DIRECT';
    client.connectionFactory=(uri,host,port) {
      if (uri.host!='127.0.0.1' || host!=null) {
        stderr.writeln('Blocked non-local upstream');
        throw const SocketException('Only loopback is allowed');
      }
      return Socket.startConnect(InternetAddress.loopbackIPv4,uri.port);
    };
    return client;
  }
}
Future<void> main(List<String> args) async {
  HttpOverrides.global=LocalOnly();
  final dir=args.single;
  final app=AnxCloudApp(dataDir:'$dir/mock',secureCookie:true);
  await app.auth.setMasterPassword(Platform.environment['FIXTURE_PASSWORD']!);
  final tls=SecurityContext()..useCertificateChain('$dir/cert.pem')..usePrivateKey('$dir/key.pem');
  final server=await shelf.serve(app.buildHandler(),'127.0.0.1',0,securityContext:tls);
  stdout.writeln(server.port);
  try { await stdin.first; } finally { await server.close(force:true); await app.close(); }
}`;
try {
  provider = http.createServer(async (req, res) => {
    try {
      const data = [];
      for await (const chunk of req) data.push(chunk);
      const body = JSON.parse(Buffer.concat(data).toString());
      const type = req.url === '/search' ? 'search' : req.url === '/v1/audio/speech' ? 'tts' : 'ai';
      assert.equal(req.method, 'POST');
      assert(req.headers.authorization === 'Bearer ' + keys[type], 'wrong mock service credential');
      assert(!req.headers.cookie && !req.headers['x-anx-device']);
      clean(body, 'upstream payload');
      if (type === 'tts') {
        assert.equal(body.input, '合成朗读样例');
        assert.equal(body.response_format, 'wav');
        calls.push({ type });
        // 100 ms of silence. Decode it in Chromium without audible output.
        const wav = Buffer.alloc(1644);
        wav.write('RIFF', 0);
        wav.writeUInt32LE(wav.length - 8, 4);
        wav.write('WAVEfmt ', 8);
        wav.writeUInt32LE(16, 16);
        wav.writeUInt16LE(1, 20);
        wav.writeUInt16LE(1, 22);
        wav.writeUInt32LE(8000, 24);
        wav.writeUInt32LE(16000, 28);
        wav.writeUInt16LE(2, 32);
        wav.writeUInt16LE(16, 34);
        wav.write('data', 36);
        wav.writeUInt32LE(wav.length - 44, 40);
        res.writeHead(200, { 'content-type': 'audio/wav' });
        return res.end(wav);
      }
      const json = (payload) => {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify(payload));
      };
      if (type === 'search') {
        assert.deepEqual(body, { query: 'only local synthetic results', max_results: 3 });
        calls.push({ type });
        return json({
          results: [
            {
              title: 'Synthetic hit',
              url: 'https://synthetic.invalid/fixture',
              content: 'No external request',
            },
          ],
        });
      }
      assert.equal(req.url, '/v1/chat/completions');
      const model = body.model;
      const tools = (body.tools || []).map((t) => t.function?.name);
      calls.push({ type: model, tools });
      let content;
      if (model === 'vision-fixture') {
        assert(body.messages.at(-1).content.at(-1).image_url.url.startsWith('data:image/png;base64,'));
        content = JSON.stringify([{ text: '合成识别样例', box: [0, 0, 1000, 1000] }]);
      } else if (model === 'translate-fixture') {
        assert(JSON.stringify(body.messages).includes('Local translation fixture'));
        content = JSON.stringify(['合成翻译样例']);
      } else {
        assert.equal(model, 'reader');
        content = '合成答复第' + calls.filter((c) => c.type === 'reader').length + '次';
      }
      if (body.stream) {
        res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
        res.end('data: ' + JSON.stringify({ choices: [{ delta: { content } }] }) + '\n\ndata: [DONE]\n\n');
      } else json({ choices: [{ message: { role: 'assistant', content } }] });
    } catch (err) {
      violations.push(
        'unexpected provider call ' +
          req.url +
          ' ' +
          err.stack.split('\n').find((line) => line.includes('.mjs:')),
      );
      console.error(violations.at(-1));
      res.writeHead(500);
      res.end();
    }
  });
  provider.listen(0, '127.0.0.1');
  await once(provider, 'listening');
  const upstream = 'http://127.0.0.1:' + provider.address().port;
  await writeFile(join(work, 'main.dart'), serverSource);
  execFileSync(
    'openssl',
    [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-sha256',
      '-nodes',
      '-days',
      '1',
      '-keyout',
      work + '/key.pem',
      '-out',
      work + '/cert.pem',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ],
    { stdio: 'ignore' },
  );
  const ca = await readFile(work + '/cert.pem');
  dart = spawn(
    executable,
    ['--packages=' + repo + '/server/.dart_tool/package_config.json', join(work, 'main.dart'), work],
    { cwd: repo + '/server', env: { ...env, FIXTURE_PASSWORD: password }, stdio: ['pipe', 'pipe', 'pipe'] },
  );
  dart.stderr.on('data', (part) => {
    const value = part.toString();
    if (value.includes('Blocked non-local')) violations.push('non-loopback service');
    if (!confidential.some((key) => value.includes(key))) process.stderr.write(value);
  });
  const lines = createInterface({ input: dart.stdout });
  const ready = await Promise.race([
    once(lines, 'line'),
    once(dart, 'exit').then(() => {
      throw Error('server startup failed');
    }),
  ]);
  const origin = 'https://127.0.0.1:' + Number(ready[0]);
  const post = (path, data, headers = {}) =>
    new Promise((resolve, reject) => {
      const req = request(
        origin + '/api/' + path,
        { ca, method: 'POST', headers: { 'content-type': 'application/json', ...headers } },
        (res) => {
          const text = [];
          res.on('data', (part) => text.push(part));
          res.on('end', () => {
            try {
              resolve({
                status: res.statusCode,
                data: JSON.parse(Buffer.concat(text).toString()),
                cookie: res.headers['set-cookie']?.[0],
              });
            } catch (error) {
              reject(error);
            }
          });
        },
      );
      req.on('error', reject);
      req.end(Buffer.isBuffer(data) ? data : JSON.stringify(data));
    });
  const native = async (platform) => {
    const login = await post('auth/login', {
      password,
      mode: 'device',
      platform,
      deviceName: 'Synthetic ' + platform,
    });
    assert.equal(login.status, 200);
    const { token, deviceId, libraryId, generation } = login.data;
    const identity = { deviceId, libraryId, generation };
    const headers = {
      authorization: 'Bearer ' + token,
      'X-Anx-Device': deviceId,
      'X-Anx-Library': libraryId,
      'X-Anx-Generation': generation,
    };
    const visit = await post('auth/native-visit', {}, headers);
    assert.equal(visit.status, 200);
    assert.deepEqual(visit.data, { ...identity, expiresIn: 7200 });
    assert.match(
      visit.cookie,
      /^anx_session=anx_web_[A-Za-z0-9_-]{43}; Path=\/; HttpOnly; SameSite=Strict; Max-Age=7200; Secure$/,
    );
    const [name, value] = visit.cookie.split(';')[0].split('=');
    confidential.push(token, value);
    return {
      identity,
      headers,
      cookie: { url: origin + '/', name, value, httpOnly: true, secure: true, sameSite: 'Strict' },
    };
  };
  vite = await createServer({
    root: repo + '/web_client',
    cacheDir: work + '/cache',
    logLevel: 'error',
    server: { host: '127.0.0.1', port: 0, proxy: false, watch: null, hmr: false },
  });
  await vite.listen();
  const assets = 'http://127.0.0.1:' + vite.httpServer.address().port;
  browser = await chromium.launch({
    executablePath: tools + '/chromium',
    env,
    args: [
      '--disable-gpu',
      '--no-sandbox',
      '--disable-background-networking',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    ],
  });
  console.log('Chromium', browser.version(), 'ephemeral HTTPS hub and local real Web modules');
  const open = async (platform, device) => {
    const ctx = await browser.newContext({
      ignoreHTTPSErrors: true,
      serviceWorkers: 'block',
      viewport: { width: platform === 'android' ? 390 : 1320, height: 844 },
    });
    if (device) {
      await ctx.addCookies([device.cookie]);
      await ctx.addInitScript((expected) => {
        window.fixtureMessages = [];
        window.flutter_inappwebview = {
          callHandler: async (name, msg) => {
            window.fixtureMessages.push([name, msg]);
            return (
              name === 'anxOnline' &&
              (msg.type !== 'ready' || Object.keys(expected).every((key) => msg[key] === expected[key]))
            );
          },
        };
      }, device.identity);
    }
    const p = await ctx.newPage();
    p.setDefaultTimeout(12500);
    p.platform = platform;
    p.device = device;
    p.on('pageerror', (err) => pageErrors.push(err.name + ' ' + err.stack?.split('\n')[1]));
    await ctx.route('**/*', async (r) => {
      const req = r.request(),
        url = new URL(req.url());
      if (url.origin !== origin) {
        violations.push('external browser request');
        return r.abort();
      }
      const headers = await req.allHeaders();
      if (headers.authorization || confidential.some((k) => req.url().includes(k)))
        violations.push('credentials on browser route');
      if (url.pathname.startsWith('/api/')) {
        if (req.method() !== 'GET') {
          if (headers['x-anx-device'] && device && headers['x-anx-device'] !== device.identity.deviceId)
            violations.push('mismatched device');
          const grants = url.pathname.includes('/chat/') ? req.postDataJSON()?.grants : undefined;
          writes.push({
            platform,
            path: url.pathname,
            device: headers['x-anx-device'],
            library: headers['x-anx-library'],
            generation: headers['x-anx-generation'],
            grants,
          });
        }
        return r.continue();
      }
      const res = await ctx.request.get(assets + url.pathname + url.search, { maxRedirects: 0 });
      return r.fulfill({ response: res });
    });
    if (!device) {
      await p.goto(origin);
      await p.locator('input[type=password]').fill(password);
      await p.locator('form button[type=submit]').click();
      await p.locator('nav.anx-rail').waitFor();
    }
    return p;
  };
  const goto = async (p, path) => {
    focus = p;
    await p.goto(origin + path + (p.device ? (path.includes('?') ? '&' : '?') + 'anxClient=1' : ''));
    if (p.device) await p.waitForFunction(() => window.fixtureMessages.some(([, m]) => m.type === 'ready'));
    await p.locator('nav.anx-rail').waitFor({ state: 'attached' });
  };
  const inspect = async (p) => {
    const state = await p.evaluate(async () => {
      const { api, requestJson } = await import('/src/api/client.ts');
      const me = await requestJson('/api/auth/me');
      return {
        id: { deviceId: me.deviceId, libraryId: me.libraryId, generation: me.generation },
        messages: window.fixtureMessages ?? [],
        cookie: document.cookie,
        local: [localStorage, sessionStorage],
        config: await api.getServicesConfig(),
      };
    });
    clean(state, p.platform + ' settings, messages or storage');
    assert(!state.cookie.includes('anx_session'));
    if (p.device) {
      assert.deepEqual(state.id, p.device.identity);
      assert(
        state.messages.some(
          ([name, msg]) => name === 'anxOnline' && msg.type === 'ready' && msg.deviceId === state.id.deviceId,
        ),
      );
    } else assert.equal(state.messages.length, 0);
    return state;
  };
  const field = (p, name) => p.getByLabel(name, { exact: true });
  const button = (p, name) => p.getByRole('button', { name, exact: true });
  const scene = (p, name) => p.getByRole('checkbox', { name, exact: true });
  const scenes = ['对话', '想法中的 @AI', 'AI 翻译与解释', 'AI 文字识别与校对', '会话标题与标签生成'];
  const flush = (p) =>
    p.evaluate(async () => {
      await (await import('/src/api/cloudState.ts')).cloudState.flush();
    });
  const checkScenes = async (p, expected) => {
    await wait(
      () =>
        p.evaluate(async (expected) => {
          const { sceneEnabled } = await import('/src/api/scenePermissions.ts');
          return ['chat', 'inline', 'translate', 'ocr', 'title'].every(
            (name, i) => sceneEnabled(name) === expected[i],
          );
        }, expected),
      'scene permissions on ' + p.platform,
    );
  };
  const save = async (p, control = p.getByTestId('settings-save-ai-btn')) => {
    const response = p.waitForResponse(
      (r) => r.request().method() === 'PUT' && r.url().endsWith('/api/services/config'),
    );
    await control.click();
    const res = await response;
    assert.equal(res.status(), 200);
    const result = await res.json();
    clean(result, 'save response');
    return result.config;
  };
  const android = await native('android');
  const phone = await open('android', android);
  const ai = (p, item) => goto(p, '/settings?section=ai&item=' + item);
  await ai(phone, 'providers');
  await button(phone, '新增供应商').waitFor();
  const fresh = (await inspect(phone)).config;
  assert.equal(fresh.ai.providers.length, 0);
  assert(!fresh.search.hasApiKey && !fresh.tts.hasApiKey);
  await checkScenes(phone, [true, true, true, true, true]);
  await button(phone, '新增供应商').click();
  await field(phone, '供应商名称').fill('合成云服务');
  await field(phone, '模型接口地址').fill(upstream + '/v1');
  await field(phone, '首个模型 ID').fill('reader');
  await phone.getByLabel(/其他模型（每行一个）/).fill('translate-fixture\nvision-fixture');
  await field(phone, '模型密钥').fill(keys.ai);
  await save(phone);
  await ai(phone, 'models');
  await field(phone, '文字识别模型').selectOption({ label: 'vision-fixture' });
  await field(phone, '翻译模型').selectOption({ label: 'translate-fixture' });
  const models = await save(phone);
  assert.equal(models.ai.scenes.translate.model, 'translate-fixture');
  assert.equal(models.ai.scenes.ocr.model, 'vision-fixture');
  await ai(phone, 'search');
  await field(phone, '搜索接口地址').fill(upstream + '/search');
  await field(phone, '搜索密钥').fill(keys.search);
  assert((await save(phone, button(phone, '保存搜索设置'))).search.hasApiKey);
  await goto(phone, '/settings?section=narration');
  await phone.getByLabel('朗读引擎类型').selectOption('openai');
  await field(phone, '接口地址').fill(upstream + '/v1');
  await field(phone, '朗读密钥').fill(keys.tts);
  const config = await save(phone, phone.getByTestId('settings-save-tts-btn'));
  assert(config.tts.hasApiKey && config.search.hasApiKey);
  await ai(phone, 'titles');
  const autoTitle = (p) => p.getByLabel(/首次回复后生成标题和标签/);
  await autoTitle(phone).check();
  await flush(phone);
  await ai(phone, 'tools');
  await phone.getByText('时间与计算器', { exact: true }).click();
  for (const [name, value] of [
    ['计算器', 'on'],
    ['当前时间', 'off'],
    ['查看书架', 'ask'],
  ]) {
    await field(phone, name + '默认权限').selectOption(value);
  }
  await flush(phone);
  await ai(phone, 'models');
  for (const name of scenes) await scene(phone, name).uncheck();
  await flush(phone);
  const allOff = [false, false, false, false, false];
  await checkScenes(phone, allOff);
  assert.equal(calls.length, 0);
  console.log(
    'PASS 390px Android native visit, empty configuration, real forms save AI routes, search, speech, tool defaults and disable all five scenes with zero calls',
  );
  const web = await open('browser');
  await ai(web, 'models');
  await scene(web, '对话').waitFor();
  const regular = await inspect(web);
  assert.notEqual(regular.id.deviceId, android.identity.deviceId);
  assert.equal(regular.id.libraryId, android.identity.libraryId);
  assert.equal(regular.id.generation, android.identity.generation);
  assert.deepEqual(regular.config, config);
  await checkScenes(web, allOff);
  for (const name of scenes) assert(!(await scene(web, name).isChecked()));
  await snap(web, 'browser-scenes-off');
  console.log(
    'PASS separate browser password login, distinct device and identical library, generation, redacted providers, scene routes and switches',
  );
  const blocked = async (p) => {
    const before = calls.length;
    const checks = await p.evaluate(async () => {
      const { api } = await import('/src/api/client.ts');
      const { requestOcr } = await import('/src/reader/pdfOcrEngines.ts');
      const { requireScene } = await import('/src/api/scenePermissions.ts');
      const result = [];
      for (const check of [
        () => api.streamAiChat({ messages: [] }, {}),
        () => api.streamAiChat({ messages: [], thought: { operationId: 'fixture', cfi: 'fixture' } }, {}),
        () => api.translateTexts({ texts: ['blocked'], provider: 'ai' }),
        () => requestOcr('unavailable-fixture', 1, { engine: 'vision', scope: 'fixture' }),
        () => requireScene('title'),
      ]) {
        try {
          await check();
          result.push('allowed');
        } catch (e) {
          result.push(e.code);
        }
      }
      return result;
    });
    assert.deepEqual(checks, Array(5).fill('scene_disabled'));
    assert.equal(calls.length, before);
  };
  await blocked(phone);
  await blocked(web);
  await ai(web, 'titles');
  await wait(
    async () => (await autoTitle(web).isChecked()) && (await autoTitle(web).isDisabled()),
    'previously selected automatic title paused by the library scene',
  );
  await snap(web, 'browser-title-paused');
  await ai(web, 'models');
  console.log(
    'PASS the account already enabled automatic titles; disabling its scene in the app leaves it checked but paused in ordinary browser',
  );
  const input = (p) => p.getByTestId('ai-chat-input');
  const send = (p) => p.getByTestId('ai-chat-send-btn');
  const toolMenu = (p) => p.locator('summary[aria-label^="工具"]').first();
  const openGrants = async (p) => {
    await toolMenu(p).click();
    if (!(await field(p, '计算器').isVisible())) await p.getByText('时间与计算器', { exact: true }).click();
    if (!(await field(p, '查看书架').isVisible())) await p.getByText('书架与阅读历史', { exact: true }).click();
    await field(p, '计算器').waitFor();
    assert(await field(p, '当前时间').isDisabled());
  };
  const draft = '从手机带到电脑的未发送草稿';
  const ask = '第一条样例提问';
  await goto(phone, '/ai');
  await input(phone).fill(ask);
  assert(await send(phone).isDisabled());
  await flush(phone);
  await scene(web, '对话').check();
  await flush(web);
  const chatOnly = [true, false, false, false, false];
  await checkScenes(phone, chatOnly);
  await wait(() => send(phone).isEnabled(), 'chat allowed live on phone');
  assert.equal(await input(phone).inputValue(), ask);
  assert.equal(calls.length, 0);
  console.log(
    'PASS scene-disabled blocks chat, inline thought, translation, OCR and title; explicit browser chat grant resumes phone draft alone, no auto-send',
  );
  await openGrants(phone);
  assert(await field(phone, '计算器').isChecked());
  assert(!(await field(phone, '查看书架').isChecked()));
  await field(phone, '计算器').uncheck();
  await field(phone, '查看书架').check();
  await toolMenu(phone).click();
  await flush(phone);
  await send(phone).click();
  const answer = (p, n) => p.getByText('合成答复第' + n + '次', { exact: true }).last();
  await answer(phone, 1).waitFor();
  await wait(
    async () => (await input(phone).isEnabled()) && !(await input(phone).inputValue()),
    'message acknowledged',
  );
  await input(phone).fill(draft);
  await flush(phone);
  const sid = new URL(phone.url()).searchParams.get('session');
  assert(sid);
  const chatPath = '/ai?session=' + encodeURIComponent(sid);
  await snap(phone, 'android-draft');
  // Unload each editor before the next device resumes its work from the hub.
  await phone.goto('about:blank');
  const grants = (platform) =>
    writes.filter((w) => w.platform === platform && w.path === '/api/ai/chat/stream').at(-1)?.grants;
  console.log('First stream grants', grants('android'), 'visible tools', calls[0]?.tools);
  assert.deepEqual(
    calls.map((c) => c.type),
    ['reader'],
  );
  await goto(web, chatPath);
  await answer(web, 1).waitFor();
  await wait(async () => (await input(web).inputValue()) === draft, 'phone draft in browser');
  await openGrants(web);
  assert(!(await field(web, '计算器').isChecked()));
  assert(await field(web, '查看书架').isChecked());
  await field(web, '查看书架').uncheck();
  await toolMenu(web).click();
  await flush(web);
  await web.getByTestId('ai-new-session-btn').click();
  await wait(
    async () => !new URL(web.url()).searchParams.has('session') && !(await input(web).inputValue()),
    'new session with no inherited draft',
  );
  await openGrants(web);
  assert(await field(web, '计算器').isChecked());
  assert(!(await field(web, '查看书架').isChecked()));
  await toolMenu(web).click();
  console.log(
    'PASS Android message and draft reopen in independent browser, per-session grants shared; fresh conversation uses defaults',
  );
  await web.goto('about:blank');
  const windows = await native('windows');
  const desktop = await open('windows', windows);
  await goto(desktop, chatPath);
  const win = await inspect(desktop);
  assert.equal(new Set([win.id.deviceId, regular.id.deviceId, android.identity.deviceId]).size, 3);
  assert.equal(win.id.libraryId, regular.id.libraryId);
  assert.equal(win.id.generation, regular.id.generation);
  assert.deepEqual(win.config, config);
  await checkScenes(desktop, chatOnly);
  await answer(desktop, 1).waitFor();
  await wait(async () => (await input(desktop).inputValue()) === draft, 'shared draft on Windows');
  await openGrants(desktop);
  assert(!(await field(desktop, '计算器').isChecked()));
  assert(!(await field(desktop, '查看书架').isChecked()));
  await snap(desktop, 'windows-grants');
  await toolMenu(desktop).click();
  await send(desktop).click();
  await answer(desktop, 2).waitFor();
  await wait(
    async () => (await input(desktop).isEnabled()) && !(await input(desktop).inputValue()),
    'shared draft submitted once',
  );
  await flush(desktop);
  console.log('Second stream grants', grants('windows'), 'visible tools', calls[1]?.tools);
  assert.deepEqual(
    calls.map((c) => c.type),
    ['reader', 'reader'],
  );
  await goto(web, chatPath);
  await answer(web, 2).waitFor();
  assert.equal(await input(web).inputValue(), '');
  await web.getByText(draft, { exact: true }).last().waitFor();
  await snap(web, 'browser-messages');
  await goto(phone, chatPath);
  await answer(phone, 2).waitFor();
  assert.equal(await input(phone).inputValue(), '');
  console.log(
    'PASS both prior editors unloaded, fresh Windows visit sees the shared configuration, respects revocation and sends draft once. Both peers recover both turns without a stale draft',
  );
  assert.deepEqual(grants('android'), ['bookshelf_lookup']);
  assert.deepEqual(grants('windows'), []);
  assert.deepEqual(
    calls.map((c) => c.tools),
    [['discover_tools'], []],
  );
  const imported = async (name, raw) => {
    const upload = await post('books/import', raw, {
      ...android.headers,
      'x-filename': name,
      'content-type': 'application/octet-stream',
    });
    assert.equal(upload.status, 201);
    const { bookKey, fileSha256 } = upload.data;
    assert(bookKey && fileSha256);
    return { bookKey, fileSha256 };
  };
  const txt = await imported(
    'synthetic.txt',
    Buffer.from('第一章 合成库\n\nThe local searchable fixture is nectarinequartz.\n\n第二章 本机测试。'),
  );
  const searchPassage = (p) =>
    p.evaluate(async () => {
      const { api } = await import('/src/api/client.ts');
      return (await api.searchLibrary({ scope: 'passages', q: 'nectarinequartz' })).hits.map(
        (h) => h.bookKey,
      );
    });
  await desktop.evaluate(async () => {
    await (await import('/src/api/client.ts')).api.reindexSearch();
  });
  for (const p of [desktop, phone, web]) assert((await searchPassage(p)).includes(txt.bookKey));
  assert.equal(calls.length, 2);
  console.log(
    'PASS synthetic TXT body indexed and found in three independent sessions; import, indexing and local search made no service calls',
  );
  const query = { query: 'only local synthetic results', max_results: 3 };
  const version = { 'X-Anx-Services-Version': String(config.revision) };
  const lookup = await post('services/search', query, { ...windows.headers, ...version });
  assert.equal(lookup.status, 200);
  assert.equal(lookup.data.results[0].title, 'Synthetic hit');
  clean(lookup.data, 'search results');
  for (const p of [web, phone]) {
    const rejected = await p.evaluate(
      async ({ version, query }) => {
        const { requestJson } = await import('/src/api/client.ts');
        try {
          await requestJson('/api/services/search', {
            method: 'POST',
            headers: version,
            body: JSON.stringify(query),
          });
          return 'allowed';
        } catch (e) {
          return e.code;
        }
      },
      { version, query },
    );
    assert.equal(rejected, 'device_required');
  }
  assert.equal(calls.filter((c) => c.type === 'search').length, 1);
  console.log(
    'PASS Windows authenticated native service used the search destination set on phone; browser and visit cookies both denied on device-only endpoint',
  );
  const speech = async (p) =>
    p.evaluate(async () => {
      const { api } = await import('/src/api/client.ts');
      const config = await api.getServicesConfig();
      const blob = await api.synthesizeTts(
        { text: '合成朗读样例', voice: 'nova', format: 'wav' },
        undefined,
        config.revision,
      );
      const decoded = await new OfflineAudioContext(1, 800, 8000).decodeAudioData(await blob.arrayBuffer());
      return [blob.type, decoded.numberOfChannels, decoded.length, decoded.sampleRate];
    });
  for (const p of [phone, web]) assert.deepEqual(await speech(p), ['audio/wav', 1, 800, 8000]);
  assert.equal(calls.filter((c) => c.type === 'tts').length, 2);
  console.log(
    'PASS same OpenAI-compatible speech destination and credential used by phone and browser; Chromium decoded both synthetic silent WAVs',
  );
  await ai(web, 'models');
  await scene(web, 'AI 翻译与解释').check();
  await scene(web, 'AI 文字识别与校对').check();
  await flush(web);
  const permissions = [true, false, true, true, false];
  for (const p of [web, phone, desktop]) await checkScenes(p, permissions);
  const translate = (p, cachedOnly = false) =>
    p.evaluate(
      async ({ cachedOnly, bookKey }) => {
        const { api, requestJson } = await import('/src/api/client.ts');
        const params = { bookKey, targetLang: 'zh-CN' };
        const profile = await requestJson('/api/translate/profile?' + new URLSearchParams(params));
        const data = await api.translateTexts({
          ...params,
          scope: profile.scope,
          provider: profile.provider,
          texts: ['Local translation fixture'],
          cachedOnly,
        });
        return {
          model: profile.model,
          translated: data.translatedCount,
          cached: data.cachedCount,
          result: data.translations,
        };
      },
      { cachedOnly, bookKey: txt.bookKey },
    );
  assert.deepEqual(await translate(phone), {
    model: 'translate-fixture',
    translated: 1,
    cached: 0,
    result: ['合成翻译样例'],
  });
  assert.deepEqual(await translate(web), {
    model: 'translate-fixture',
    translated: 0,
    cached: 1,
    result: ['合成翻译样例'],
  });
  assert.equal(calls.filter((c) => c.type === 'translate-fixture').length, 1);
  console.log(
    'PASS browser explicitly enabled translation and OCR only; phone AI translation and web re-read share one service call and one library cache',
  );
  const pdfPath = join(work, 'synthetic.pdf');
  execFileSync(executable, ['server/test/pdf_fixture.dart', pdfPath], { cwd: repo, env });
  const rawPdf = await readFile(pdfPath);
  const pdf = await imported('synthetic.pdf', rawPdf);
  assert.equal(pdf.fileSha256, createHash('sha256').update(rawPdf).digest('hex'));
  const recognized = await desktop.evaluate(async (book) => {
    const { requestJson } = await import('/src/api/client.ts');
    const { saveDefaultEngine, requestOcr } = await import('/src/reader/pdfOcrEngines.ts');
    const { changeJob, cacheScope } = await import('/src/reader/pdfOcrCache.ts');
    const { bookKey, fileSha256: sha } = book;
    const engine = (await requestJson('/api/pdf/engines')).engines.find((e) => e.name === 'vision');
    if (!engine) throw new Error('Configured vision engine was unavailable');
    await saveDefaultEngine(engine.name);
    const fresh = (await requestJson('/api/pdf/' + encodeURIComponent(bookKey) + '/corrections?sha=' + sha))
      .recognition;
    const work = await changeJob(cacheScope(book), fresh.revision, {
      pages: [3],
      total: 1,
      scope: engine.scope,
      engine: engine.name,
      failed: false,
    });
    const result = await requestOcr(bookKey, 3, {
      sha,
      engine: engine.name,
      scope: engine.scope,
      revision: work.revision,
    });
    return result.lines.map((line) => line.text);
  }, pdf);
  assert.deepEqual(recognized, ['合成识别样例']);
  const readOcr = (p) =>
    p.evaluate(async (book) => {
      const { requestJson } = await import('/src/api/client.ts');
      const { defaultEngine } = await import('/src/reader/pdfOcrEngines.ts');
      const { readCache, cacheScope } = await import('/src/reader/pdfOcrCache.ts');
      const { bookKey, fileSha256: sha } = book;
      const fresh = (await requestJson('/api/pdf/' + encodeURIComponent(bookKey) + '/corrections?sha=' + sha))
        .recognition;
      const page = fresh.pages.find((p) => p.page === 3);
      const result = await readCache(cacheScope(book), 3, page.revision);
      return { engine: defaultEngine(), text: result.lines.map((line) => line.text) };
    }, pdf);
  for (const p of [web, phone]) assert.deepEqual(await readOcr(p), { engine: 'vision', text: recognized });
  assert.equal(calls.filter((c) => c.type === 'vision-fixture').length, 1);
  console.log(
    'PASS Windows real raster-only PDF page to local vision fixture, revisioned page result and default OCR engine recovered by phone and browser without repeat call',
  );
  for (const name of scenes) await scene(web, name).uncheck();
  await flush(web);
  for (const p of [web, phone, desktop]) {
    await checkScenes(p, allOff);
    await blocked(p);
  }
  assert.deepEqual((await translate(desktop, true)).result, ['合成翻译样例']);
  assert.deepEqual((await readOcr(web)).text, recognized);
  await ai(desktop, 'providers');
  await field(desktop, '供应商名称').waitFor();
  await field(desktop, '供应商名称').fill('合成云服务已改名');
  const renamed = await save(desktop);
  await ai(phone, 'models');
  await ai(web, 'models');
  for (const p of [phone, web, desktop]) {
    const final = await inspect(p);
    assert.deepEqual(final.config, renamed);
    await checkScenes(p, allOff);
    await blocked(p);
    const stateWrites = writes.filter((w) => w.platform === p.platform && w.path === '/api/web/state');
    assert(
      stateWrites.length > 0 &&
        stateWrites.every(
          (w) =>
            w.device === final.id.deviceId &&
            w.library === final.id.libraryId &&
            w.generation === final.id.generation,
        ),
    );
  }
  for (const p of [web, phone]) for (const name of scenes) assert(!(await scene(p, name).isChecked()));
  assert.deepEqual(
    calls.map((c) => c.type),
    ['reader', 'reader', 'search', 'tts', 'tts', 'translate-fixture', 'vision-fixture'],
  );
  assert.deepEqual(violations, []);
  assert.deepEqual(pageErrors, []);
  console.log(
    'PASS re-disable all scenes, replay cached translation and OCR, rename provider on Windows and reopen settings on peers; no implicit grant, no additional model call',
  );
  console.log(
    'PASS no page errors, browser authorization, secret in settings response/storage/bridge or non-loopback request; all three /web/state writers carry the correct device id',
  );
  console.log('Exact upstream calls', JSON.stringify(calls.map((c) => c.type)));
} catch (error) {
  if (focus) {
    console.error('At ' + focus.platform + ' ' + new URL(focus.url()).pathname);
    const body = await focus
      .locator('body')
      .innerText({ timeout: 1500 })
      .catch(() => '');
    if (!confidential.some((k) => body.includes(k))) console.error(body.slice(-490));
  }
  throw error;
} finally {
  if (browser) await browser.close();
  if (vite) await vite.close();
  if (dart && dart.exitCode === null) {
    const closed = once(dart, 'exit');
    dart.stdin.end('quit\n');
    await closed;
  }
  if (provider) {
    provider.closeAllConnections();
    provider.close();
  }
  await rm(work, { recursive: true, force: true });
}
