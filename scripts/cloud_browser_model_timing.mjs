// Run from the 2.1 root, with local Dart, nginx, CHROME and PLAYWRIGHT.
// The proxy, upstream, data directory and browser are disposable loopback fixtures.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import { once } from 'node:events';
import path from 'node:path';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { setTimeout as delay } from 'node:timers/promises';
const { chromium } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const root = process.cwd();
const web = path.join(root, 'web_client');
const { createServer } = await import(web + '/node_modules/vite/dist/node/index.js');
const dir = await fs.mkdtemp(path.join(tmpdir(), 'anx-model-timing-'));
const prefix = dir + '/proxy';
const output = process.env.EVIDENCE;
const host = '127.0.0.1';
const password = crypto.randomUUID();
const runs = new Map(),
  endpoints = [],
  failures = [],
  children = new Set(),
  active = new Set();
const quick = !!process.env.QUICK;
const slow = process.env.SLOW === '1';
const timeout = quick ? 500 : 65000;
const started = Date.now();
const log = (...args) => console.log((Date.now() - started) / 1000, ...args);
const check = (v, msg, detail = '') => {
  log(v ? 'PASS' : 'FAIL', msg, detail);
  if (!v) failures.push(msg);
};
let upstream, browser, page, vite, proxy, server;
async function wait(check, ms = 10000) {
  const end = Date.now() + ms;
  do {
    if (await check()) return;
    await delay(50);
  } while (Date.now() < end);
  throw Error('timeout: ' + check);
}
const port = async () => {
  const s = http.createServer().listen(0, host);
  await once(s, 'listening');
  const p = s.address().port;
  await new Promise((resolve) => s.close(resolve));
  return p;
};
const start = (exe, args, cwd = root) => {
  const child = spawn(exe, args, { cwd, detached: true, stdio: ['ignore', 'inherit', 'inherit'] });
  children.add(child);
  child.once('exit', () => children.delete(child));
  return child;
};
const protocols = {
  openai: ['/chat/completions', (text) => ({ choices: [{ delta: { content: text } }] }), '[DONE]'],
  responses: [
    '/responses',
    (delta) => ({ type: 'response.output_text.delta', delta }),
    { type: 'response.completed' },
  ],
  anthropic: [
    '/messages',
    (text) => ({ type: 'content_block_delta', delta: { type: 'text_delta', text } }),
    { type: 'message_stop' },
  ],
  gemini: [
    '/models/fake:streamGenerateContent?alt=sse',
    (text) => ({ candidates: [{ content: { parts: [{ text }] } }] }),
    { candidates: [{ finishReason: 'STOP' }] },
  ],
};
const token = (name) => 'SYNTHETIC-' + name;
const frame = (obj) => 'data: ' + (typeof obj === 'string' ? obj : JSON.stringify(obj)) + '\r\n\r\n';
const timed = (delayMs, fn) => {
  const t = setTimeout(fn, delayMs);
  t.unref();
};
const provider = async (req, res) => {
  const blocks = [];
  for await (const b of req) blocks.push(b);
  const raw = Buffer.concat(blocks).toString();
  const task = raw
    .match(/SYNTHETIC-([a-z0-9]+)/g)
    ?.at(-1)
    ?.slice(10);
  const protocol = Object.keys(protocols).find((p) => req.url.endsWith(protocols[p][0]));
  if (!task || !protocol) {
    log('unexpected request', req.url);
    res.writeHead(400);
    res.end();
    return;
  }
  const spec = protocols[protocol];
  const mark = { start: Date.now(), protocol, url: req.url, writes: [], stream: JSON.parse(raw).stream };
  runs.set(task, mark);
  endpoints.push(task);
  log('upstream', task, protocol, req.url, mark.stream);
  res.on('close', () => {
    mark.closed = Date.now();
    mark.aborted = !res.writableEnded;
    log('upstream close', task, mark.closed - mark.start, mark.aborted ? 'cancelled' : 'finished');
  });
  const header = () => {
    if (!res.destroyed && !res.headersSent) {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8', 'cache-control': 'no-cache' });
      res.flushHeaders();
    }
  };
  const emit = (text, split = false) => {
    if (res.destroyed) return;
    header();
    const bytes = Buffer.from(frame(spec[1](text)));
    mark.writes.push(Date.now());
    if (split) {
      const i = bytes.indexOf(Buffer.from('小')) + 1;
      res.write(bytes.subarray(0, i));
      timed(35, () => {
        if (!res.destroyed) res.write(bytes.subarray(i));
      });
    } else res.write(bytes);
  };
  const finish = () => {
    if (!res.destroyed) {
      emit('潮落。');
      res.end(frame(spec[2]));
    }
  };
  if (task === 'late' || task === 'emptyidle' || task === 'precancel') {
    timed(task === 'late' ? timeout : 220000, () => {
      emit('小舟，');
      timed(600, finish);
    });
    return;
  }
  header();
  if (task === 'bodyidle') {
    timed(timeout, () => {
      emit('小舟，');
      timed(600, finish);
    });
    return;
  }
  if (task === 'forever') {
    timed(220000, finish);
    return;
  }
  emit('小舟，', true);
  if (task === 'long') {
    const end = quick ? 1600 : Math.max(71000, Number(process.env.LONG_MS || 0));
    const gap = quick ? 500 : 10000;
    for (let n = 1; n * gap < end; n++) timed(n * gap, () => emit('浪' + n + '，'));
    timed(end, finish);
  } else if (
    task === 'native' ||
    task === 'uistop' ||
    task === 'stop' ||
    task === 'revoke' ||
    task === 'logout' ||
    task === 'uirevoke'
  ) {
    timed(3600, finish);
  } else if (task === 'interrupted') {
    timed(700, () => res.end());
  } else if (task === 'stall') {
    timed(220000, finish);
  } else if (task === 'navigate') {
    timed(2500, finish);
  } else timed(750, finish);
};
try {
  if (output) await fs.mkdir(output, { recursive: true });
  await fs.mkdir(prefix);
  const dart = (...args) =>
    start('dart', ['bin/server.dart', '--data-dir', dir + '/data', ...args], root + '/server');
  assert.equal((await once(dart('init-auth', '--password', password), 'exit'))[0], 0);
  const hp = await port(),
    np = await port(),
    vf = await port();
  const hub = 'http://' + host + ':' + hp,
    url = 'http://' + host + ':' + np;
  server = dart('serve', '--host', host, '--port', String(hp));
  await wait(
    async () =>
      fetch(hub + '/api/health')
        .then((r) => r.ok)
        .catch(() => false),
    180000,
  );
  vite = await createServer({
    root: web,
    cacheDir: dir + '/vite',
    server: { host, port: vf, strictPort: true, watch: null, hmr: false },
    logLevel: 'error',
  });
  await vite.listen();
  const sample = (await fs.readFile(root + '/deploy/cloud/nginx.conf.example', 'utf8'))
    .replaceAll('http://127.0.0.1:8080', hub)
    .replace('location / {', 'location /api/ {');
  const conf = [
    'daemon off;',
    'master_process off;',
    'worker_processes 1;',
    'pid ' + prefix + '/nginx.pid;',
    'error_log ' + prefix + '/error.log warn;',
    'events { worker_connections 128; }',
    'http {',
    'client_body_temp_path ' + prefix + '/body;',
    'proxy_temp_path ' + prefix + '/cache;',
    'fastcgi_temp_path ' + prefix + '/fcgi;',
    'uwsgi_temp_path ' + prefix + '/uwsgi;',
    'scgi_temp_path ' + prefix + '/scgi;',
    'access_log off;',
    'server {',
    'listen ' + host + ':' + np + ';',
    sample,
    'location / { proxy_pass http://' + host + ':' + vf + '; }',
    '} }',
  ].join('\n');
  await fs.writeFile(prefix + '/nginx.conf', conf);
  proxy = start(process.env.NGINX || 'nginx', [
    '-p',
    prefix + '/',
    '-c',
    prefix + '/nginx.conf',
    '-e',
    prefix + '/startup.log',
  ]);
  await wait(async () =>
    fetch(url + '/api/health')
      .then((r) => r.ok)
      .catch(() => false),
  );
  log('nginx ready', url, 'service', hub);
  upstream = http.createServer((req, res) =>
    provider(req, res).catch((e) => {
      log('provider', e.message);
      res.destroy();
    }),
  );
  upstream.listen(0, host);
  await once(upstream, 'listening');
  const call = (device, route, body, method = body ? 'POST' : 'GET', signal, extra = {}) =>
    fetch(url + '/api/' + route, {
      method,
      signal,
      headers: { 'content-type': 'application/json', ...device?.headers, ...extra },
      body: body ? JSON.stringify(body) : undefined,
    });
  const json = async (...args) => {
    const r = await call(...args);
    if (!r.ok) throw Error(args[1] + ' ' + r.status + ' ' + (await r.text()).slice(0, 200));
    return r.json();
  };
  const login = async (name) => {
    const d = await json(null, 'auth/login', {
      mode: 'device',
      password,
      platform: 'android',
      deviceName: name,
    });
    return {
      id: d.deviceId,
      headers: {
        authorization: 'Bearer ' + d.token,
        'x-anx-library': d.libraryId,
        'x-anx-generation': d.generation,
      },
    };
  };
  const a = await login('A'),
    b = await login('B');
  await json(
    a,
    'services/config',
    {
      ai: {
        activeProviderId: 'openai',
        providers: Object.keys(protocols).map((protocol) => ({
          protocol,
          id: protocol,
          name: protocol,
          baseUrl: 'http://' + host + ':' + upstream.address().port + '/v1',
          model: 'fake',
        })),
      },
    },
    'PUT',
  );
  const stream = async (device, name, protocol = 'openai', events = null, extra = {}) => {
    const abort = new AbortController();
    active.add(abort);
    const start = Date.now(),
      received = [];
    const r =
      events !== null
        ? await call(device, 'events?since=' + events, null, 'GET', abort.signal, extra)
        : await call(
            device,
            'ai/chat/stream',
            { providerId: protocol, messages: [{ role: 'user', content: token(name) }], ...extra },
            'POST',
            abort.signal,
          );
    if (!r.ok) throw Error(name + ' ' + r.status + ' ' + (await r.text()).slice(0, 180));
    const state = {
      start,
      abort,
      received,
      name,
      data: () =>
        received
          .filter((e) => e.type === 'delta')
          .map((e) => e.data.text)
          .join(''),
    };
    state.done = (async () => {
      let raw = '';
      const decoder = new TextDecoder();
      try {
        for await (const bytes of r.body) {
          raw += decoder.decode(bytes, { stream: true });
          let pos;
          while ((pos = raw.indexOf('\n\n')) >= 0) {
            const item = raw.slice(0, pos);
            raw = raw.slice(pos + 2);
            const type = item.match(/^event: (\w+)/m)?.[1] || 'heartbeat';
            const data = JSON.parse(item.match(/^data: (.*)/m)?.[1] || '{}');
            const id = item.match(/^id: (\d+)/m)?.[1];
            const at = Date.now();
            received.push({ type, data, at, id });
            if (type !== 'citations') log('frame', name, type, id || '', at - start, data.interruption || '');
          }
        }
      } catch (e) {
        if (!abort.signal.aborted) state.error = e.message;
      } finally {
        state.closed = Date.now();
        active.delete(abort);
      }
    })();
    return state;
  };
  const seq = (await json(a, 'sync/status')).latestSeq;
  const events = await stream(a, 'events', 'openai', seq);
  const old = await stream(b, 'old', 'openai', seq);
  const slowRuns = [];
  for (const name of ['long', 'late', 'bodyidle', ...(slow ? ['emptyidle', 'forever'] : [])]) {
    slowRuns.push(await stream(a, name));
  }
  const revoked = await stream(b, 'revoke', 'openai', null, { sessionId: 'revoked-task' });
  await wait(() => revoked.data().length > 0);
  await json(a, 'devices/' + b.id, null, 'DELETE');
  const atRevoke = Date.now();
  const stale = await call(b, 'ai/chat/stream', { messages: [{ role: 'user', content: token('stale') }] });
  check(
    stale.status === 401 && !runs.has('stale'),
    'device cannot start another generation after revocation',
    stale.status,
  );
  const firstRevoked = revoked.data();
  const same = await stream(a, 'stop');
  await wait(() => same.data().length > 0);
  const id = same.received.find((e) => e.type === 'started').data.requestId;
  const thirdLogin = login('C');
  const loginProbe = Date.now();
  await delay(120);
  const healthy = await fetch(url + '/api/health');
  const healthMs = Date.now() - loginProbe;
  const c = await thirdLogin;
  check(healthy.ok && healthMs < 1200, 'parallel health request while a third device logs in', healthMs);
  check(
    (await call(c, 'ai/chat/stop', { requestId: id })).status === 409,
    'other device cannot cancel active request',
  );
  await json(a, 'ai/chat/stop', { requestId: id });
  await same.done;
  check(same.data() === '小舟，' && !same.data().includes('潮落'), 'stop retains only displayed prefix');
  const pending = await stream(a, 'precancel');
  await wait(() => runs.has('precancel'));
  await json(a, 'ai/chat/stop', {
    requestId: pending.received.find((e) => e.type === 'started').data.requestId,
  });
  await wait(() => pending.closed && runs.get('precancel').closed, 4000);
  check(
    pending.received.some((e) => e.type === 'stopped') && runs.get('precancel').aborted,
    'stop before first header closes upstream',
  );
  for (const protocol of Object.keys(protocols)) {
    const state = await stream(a, protocol, protocol);
    await state.done;
    const mark = runs.get(protocol);
    const first = state.received.find((e) => e.type === 'delta');
    check(
      mark?.protocol === protocol &&
        first &&
        first.at < mark.closed &&
        first.at - mark.writes[0] < 600 &&
        state.data() === '小舟，潮落。' &&
        state.received.some((e) => e.type === 'done'),
      protocol + ' real SSE, split UTF-8 arrives before completion',
      first?.at - mark?.writes[0],
    );
  }
  await revoked.done;
  check(
    revoked.data() === firstRevoked && runs.get('revoke').aborted && revoked.closed - atRevoke < 2200,
    'authority loss closes chat and upstream before any late output',
    revoked.closed - atRevoke,
  );
  const history = async () => (await json(a, 'ai/sessions')).sessions;
  const savedRevoke = (await history()).find((s) => s.id === 'revoked-task');
  check(
    !savedRevoke?.messages?.some((m) => m.content?.includes('潮落')),
    'revoked call cannot commit late reply',
  );
  // Direct device SDK proxy also uses the configured local service and version.
  const native = await login('Native');
  const revision = String((await json(a, 'services/config')).revision);
  const modelCall = (device, name, signal) =>
    call(
      device,
      'services/model/openai',
      {
        model: 'fake',
        stream: true,
        messages: [{ role: 'user', content: token(name) }],
      },
      'POST',
      signal,
      {
        'x-anx-services-version': revision,
        'x-anx-protocol': 'openai',
        'x-anx-model': Buffer.from('fake').toString('base64').replaceAll('/', '_').replaceAll('+', '-'),
        'x-anx-stream': '1',
      },
    );
  const nativeResponse = await modelCall(native, 'native');
  assert.equal(nativeResponse.status, 200);
  const nativeReader = nativeResponse.body.getReader();
  const nativeDecoder = new TextDecoder();
  let nativeText = '';
  while (!nativeText.includes('小舟，')) {
    const next = await nativeReader.read();
    if (next.done) break;
    nativeText += nativeDecoder.decode(next.value, { stream: true });
  }
  check(
    !runs.get('native').closed && nativeText.includes('小舟，'),
    'device receives first bytes before completion',
    Date.now() - runs.get('native').start,
  );
  const nativeDel = Date.now();
  await json(a, 'devices/' + native.id, null, 'DELETE');
  try {
    while (true) {
      const next = await nativeReader.read();
      if (next.done) break;
      nativeText += nativeDecoder.decode(next.value, { stream: true });
    }
  } catch {}
  await wait(() => runs.get('native').closed);
  check(
    !nativeText.includes('潮落。') &&
      runs.get('native').aborted &&
      runs.get('native').closed - nativeDel < 2200,
    'device revocation also terminates upstream SDK request',
    runs.get('native').closed - nativeDel,
  );
  browser = await chromium.launch({
    executablePath: process.env.CHROME || '/tmp/chromium',
    headless: true,
    args: [
      '--no-sandbox',
      '--disable-gpu',
      '--disable-dev-shm-usage',
      '--disable-background-networking',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    ],
  });
  log('browser', browser.version());
  page = await browser.newPage({ viewport: { width: 420, height: 810 } });
  page.setDefaultTimeout(30000);
  await page.route('**/*', (route) => {
    const target = new URL(route.request().url());
    if (target.protocol.startsWith('http') && target.origin !== url) {
      failures.push('external browser request');
      return route.abort();
    }
    return route.continue();
  });
  page.on('pageerror', (e) => {
    failures.push('browser ' + e.message);
    log('browser error', e.message);
  });
  const snap = async (label) => {
    if (output) await page.screenshot({ path: output + '/' + label + '.png' });
  };
  await page.goto(url);
  const passwordInput = page.locator('input[type=password]');
  await passwordInput.fill(password);
  await passwordInput.press('Enter');
  const nav = page.getByRole('navigation', { name: '主导航' });
  await nav.waitFor();
  await nav.getByRole('link', { name: 'AI 对话', exact: true }).click();
  const input = page.getByTestId('ai-chat-input');
  const stopButton = page.getByRole('button', { name: '停止', exact: true });
  const browserSend = async (name) => {
    await input.waitFor();
    await input.click();
    await input.pressSequentially(token(name), { delay: 12 });
    await wait(async () => (await input.inputValue()) === token(name));
    await page.getByTestId('ai-chat-send-btn').click();
    await wait(() => runs.has(name));
    await wait(async () => (await page.locator('body').innerText()).includes('小舟，'));
    return new URL(page.url()).searchParams.get('session');
  };
  const idStop = await browserSend('uistop');
  check(
    !runs.get('uistop').closed && (await stopButton.isVisible()),
    'browser renders partial answer while stop is available',
  );
  await snap('in-progress');
  await stopButton.click();
  await page
    .getByText(/已停止.*已保留部分回复/)
    .first()
    .waitFor();
  await page.reload();
  await page
    .getByText(/已停止.*已保留部分回复/)
    .first()
    .waitFor();
  await snap('stopped');
  const record = async (id) => (await history()).find((s) => s.id === id);
  const partial = (await record(idStop)).messages.at(-1);
  check(
    partial.content === '小舟，' && partial.interruption === 'stopped' && runs.get('uistop').aborted,
    'browser stop and reload retain exact displayed prefix and interrupted status',
  );
  const newChat = async () => {
    await page.getByRole('button', { name: '会话列表', exact: true }).click();
    await page.getByTestId('ai-new-session-btn').click();
    await page.waitForURL('**/ai');
    await page.getByText('直接提问，或选择一本书继续讨论。', { exact: true }).waitFor();
    await wait(async () => !(await input.inputValue()));
  };
  await newChat();
  const idLost = await browserSend('interrupted');
  await page
    .getByText(/生成中断.*已保留部分回复/)
    .first()
    .waitFor();
  check(
    (await record(idLost)).messages.at(-1).interruption === 'interrupted',
    'browser marks upstream EOF and retains partial answer',
  );
  await newChat();
  const idAway = await browserSend('navigate');
  await nav.getByRole('link', { name: '书架', exact: true }).click();
  await wait(async () => (await record(idAway)).messages.some((m) => m.content === '小舟，潮落。'));
  await page.goto(url + '/ai?session=' + encodeURIComponent(idAway));
  await page.getByText('小舟，潮落。', { exact: true }).first().waitFor();
  check(
    !runs.get('navigate').aborted,
    'navigation leaves authorized generation running, reopening shows complete reply',
  );
  await snap('reopened');
  if (slow) {
    await newChat();
    const idStall = await browserSend('stall');
    await page
      .getByText(/生成中断.*已保留部分回复/)
      .first()
      .waitFor({ timeout: 192000 });
    await wait(() => runs.get('stall').closed, 2200);
    const last = (await record(idStall)).messages.at(-1);
    check(
      last.interruption === 'interrupted' && last.content === '小舟，' && runs.get('stall').aborted,
      '180s silent stream saves displayed prefix and releases upstream',
    );
    await snap('idle-timeout');
  }
  await newChat();
  const account = await page.evaluate(async () => await (await fetch('/api/auth/me')).json());
  const idRevoked = await browserSend('uirevoke');
  await json(a, 'devices/' + account.deviceId, null, 'DELETE');
  await wait(() => runs.get('uirevoke').closed);
  await delay(400);
  const rev = (await record(idRevoked)).messages;
  const oldStatus = await page.evaluate(async () => (await fetch('/api/auth/me')).status);
  check(
    oldStatus === 401 &&
      runs.get('uirevoke').aborted &&
      rev.length === 1 &&
      rev[0].role === 'user' &&
      !(await page.locator('body').innerText()).includes('潮落。'),
    'cookie revoke ends chat, leaves only committed question and prevents new requests',
    oldStatus,
  );
  await browser.close();
  browser = undefined;
  page = undefined;

  const resume = events.received.filter((e) => e.id).at(-1)?.id || seq;
  const persisted = await stream(a, 'saved', 'openai', null, { sessionId: 'valid-task' });
  await persisted.done;
  await wait(() => events.received.some((e) => e.type === 'sync' && Number(e.id) > Number(resume)));
  await wait(() => old.closed, 30000);
  check(
    !old.received.some((e) => e.type === 'sync' && Number(e.id) > Number(resume)),
    'revoked device receives no new sync events',
  );
  const current = (await json(a, 'sync/status')).latestSeq;
  const replay = await stream(c, 'resume', 'openai', current, { 'last-event-id': String(resume) });
  await wait(() => replay.received.some((e) => e.type === 'sync'));
  check(
    replay.received.filter((e) => e.type === 'sync').some((e) => Number(e.id) === current),
    'SSE Last-Event-ID replays missed change',
  );
  replay.abort.abort();
  const logout = await stream(c, 'logout');
  await wait(() => logout.data() === '小舟，');
  await json(c, 'auth/logout', {});
  await logout.done;
  // The downstream can finish before Node dispatches the upstream close event.
  await wait(() => runs.get('logout').closed, 2200);
  check(
    logout.data() === '小舟，' && runs.get('logout').aborted && (await call(c, 'events')).status === 401,
    'logout closes generation and blocks reconnect',
  );
  for (const s of slowRuns) {
    await s.done;
    const mark = runs.get(s.name),
      ms = s.closed - mark.start;
    if (['emptyidle', 'forever'].includes(s.name)) {
      await wait(() => mark.closed, 2200);
      check(
        s.received.some((e) => e.type === 'error') && ms >= 178500 && ms < 191000 && mark.aborted,
        'idle timeout closes ' + s.name + ' transport',
        ms,
      );
    } else {
      check(
        s.received.some((e) => e.type === 'done') &&
          s.data().endsWith('潮落。') &&
          s.data().startsWith('小舟，'),
        s.name + ' survives ' + (quick ? 'short delay' : '60s boundary'),
        ms,
      );
    }
  }
  check(
    !events.closed && (quick || events.received.filter((e) => e.type === 'heartbeat').length >= 2),
    quick ? 'short SSE remains open' : 'long-lived SSE remains open and sends keepalives',
    events.received.filter((e) => e.type === 'heartbeat').length,
  );
  check(!endpoints.includes('stale'), 'no upstream use from revoked principal');
  assert.deepEqual(failures, []);
  log('PASS all timing checks');
} catch (e) {
  console.error('run failed:', e.message);
  if (page)
    console.error(
      (
        await page
          .locator('body')
          .innerText()
          .catch(() => '')
      ).slice(-600),
    );
  process.exitCode = 1;
} finally {
  for (const abort of active) abort.abort();
  await browser?.close();
  for (const child of children)
    try {
      process.kill(-child.pid, 'SIGTERM');
    } catch {}
  await vite?.close();
  upstream?.closeAllConnections();
  upstream?.close();
  await delay(350);
  const errors = await fs.readFile(prefix + '/error.log', 'utf8').catch(() => '');
  if (errors) log('nginx error log', errors.slice(-550));
  await fs.rm(dir, { recursive: true, force: true });
}
