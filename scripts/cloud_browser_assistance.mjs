// Run at the 2.1 repo root. All instances, libraries and accounts are temporary.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import { once } from 'node:events';
import path from 'node:path';
import http from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
const root = process.cwd();
const web = path.join(root, 'web_client');
const { createServer } = await import(web + '/node_modules/vite/dist/node/index.js');
const work = process.env.TMPDIR || (await import('node:os')).tmpdir();
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || 'playwright-core');
const output = process.env.EVIDENCE;
if (!output) throw new Error('Set EVIDENCE to a disposable directory');
await fs.mkdir(output, { recursive: true });
const dir = await fs.mkdtemp(path.join(work, 'anx-assist-'));
const host = '127.0.0.1';
const password = crypto.randomUUID();
const serverDir = path.join(root, 'server');
const args = ['bin/server.dart', '--data-dir', dir];
let server, browser, vite, page, upstream;
const wait = async (f, ms = 40000) => {
  const end = Date.now() + ms;
  let last;
  do {
    try {
      if (await f()) return;
    } catch (e) {
      last = e;
    }
    await delay(120);
  } while (Date.now() < end);
  throw last || Error('timed out ' + f);
};
const port = async () => {
  const s = http.createServer();
  s.listen(0, host);
  await once(s, 'listening');
  const p = s.address().port;
  s.close();
  await once(s, 'close');
  return p;
};
try {
  const init = spawn('dart', [...args, 'init-auth', '--password', password], {
    cwd: serverDir,
    stdio: 'ignore',
  });
  assert.equal((await once(init, 'exit'))[0], 0);
  const p = await port(),
    address = 'http://' + host + ':' + p;
  server = spawn('dart', [...args, 'serve', '--host', host, '--port', String(p)], {
    cwd: serverDir,
    detached: true,
    stdio: 'ignore',
  });
  await wait(async () => (await fetch(address + '/api/health')).ok, 120000);
  vite = await createServer({
    root: web,
    configFile: path.join(web, 'vite.config.ts'),
    cacheDir: dir + '/vite-cache',
    server: {
      host,
      port: await port(),
      strictPort: true,
      watch: { ignored: ['**/*'] },
      proxy: { '/api': { target: address } },
    },
    logLevel: 'error',
  });
  await vite.listen();
  const url = vite.resolvedUrls.local[0];
  browser = process.env.WEBKIT
    ? await webkit.launch({ executablePath: process.env.WEBKIT })
    : await chromium.launch({
        executablePath: process.env.CHROME || '/tmp/chromium',
        headless: true,
        args: [
          '--no-sandbox',
          '--disable-gpu',
          '--disable-background-networking',
          '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
        ],
      });
  const version = browser.version();
  console.log(process.env.WEBKIT ? 'WebKit' : 'Chromium', version);
  const context = await browser.newContext({ viewport: { width: 390, height: 800 }, timezoneId: 'Asia/Shanghai' });
  page = await context.newPage();
  const errors = [];

  page.on('request', (req) => {
    const u = new URL(req.url());

    if (u.origin !== new URL(url).origin && u.protocol.startsWith('http')) errors.push('external request');
  });
  page.on('response', async (res) => {
    const { pathname } = new URL(res.url());
    if (
      pathname.startsWith('/api/ai/') &&
      !res.ok() &&
      !(pathname === '/api/ai/attachment' && res.status() === 409)
    )
      errors.push(pathname + ' ' + res.status());
    if (pathname.startsWith('/api/ai/') && process.env.DETAIL)
      console.log(res.status(), pathname, res.ok() ? '' : (await res.text().catch(() => '')).slice(0, 100));
  });
  page.on('requestfailed', (req) => {
    if (process.env.DETAIL && (req.url().includes('/api/ai/') || req.resourceType() === 'script'))
      console.log('CLOSED', new URL(req.url()).pathname, req.failure().errorText);
  });
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.error(e.message);
  });
  page.setDefaultTimeout(40000);
  const snap = async (name) => {
    await page.waitForTimeout(300);
    const widths = await page.evaluate(() => [document.documentElement.scrollWidth, innerWidth]);
    assert(widths[0] <= widths[1]);
    await page.screenshot({ path: output + '/' + version.split('.')[0] + '-' + name + '.png' });
  };
  const api = async (method, path, body, headers = {}) => {
    const r = await fetch(address + '/api/' + path, {
      method,
      headers: { 'Content-Type': 'application/json', ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const json = await r.json();
    assert(r.ok, path + ' ' + JSON.stringify(json));
    return json;
  };
  const phone = await api('POST', 'auth/login', {
    mode: 'device',
    password,
    deviceName: '合成手机',
    platform: 'android',
  });
  const headers = {
    authorization: 'Bearer ' + phone.token,
    'x-anx-library': phone.libraryId,
    'x-anx-generation': phone.generation,
  };
  const read = (path) => api('GET', path, undefined, headers);
  const patch = (group, data) => api('PATCH', 'preferences/' + group, data, headers);
  const button = (name) => page.getByRole('button', { name, exact: true });
  const nav = page.getByRole('navigation', { name: '主导航' });
  const tab = (name) => nav.getByRole('link', { name, exact: true }).click();
  const width = (width) => page.setViewportSize({ width, height: width > 900 ? 870 : 800 });
  await page.goto(url);
  await page.locator('input[type=password]').waitFor();

  await page.locator('input[type=password]').fill(password);
  await page.locator('form button[type=submit]').click();
  await nav.waitFor();
  assert.equal(await nav.getByRole('link').count(), 5);
  assert.deepEqual((await read('preferences/values/appearance')).values, {});
  console.log('PASS empty library login and no default write');

  const freshReader = async () => {
    const next = await browser.newPage({ viewport: { width: 1180, height: 850 }, serviceWorkers: 'block' });
    next.on('pageerror', (err) => errors.push(err.message));
    await next.route('**/*', (route) => {
      const loc = new URL(route.request().url());
      if (loc.protocol.startsWith('http') && loc.origin !== new URL(url).origin) {
        errors.push('external request');
        return route.abort();
      }
      return route.continue();
    });
    await next.goto(url);
    await next.locator('input[type=password]').fill(password);
    await next.locator('form button[type=submit]').click();
    await next.getByRole('navigation', { name: '主导航' }).waitFor();
    return next;
  };

  if (process.env.CHECK_FLAT_THOUGHTS) {
    const { checkFlatThoughts } = await import('./cloud_browser_flat_thoughts.mjs');
    await checkFlatThoughts({ page, read, api, headers, address, wait, snap, url, freshReader });
    assert.deepEqual(errors, []);
    console.log('PASS flat thoughts with no page errors, unexpected AI errors or external traffic');
  } else if (process.env.CHECK_SEARCH_RETRY) {
    const { checkSearchRetry } = await import('./cloud_browser_search_retry.mjs');
    await checkSearchRetry({ page, read, api, headers, wait, snap, url });
    assert.deepEqual(errors, []);
    console.log('PASS no page errors, unexpected AI errors or external traffic');
  } else if (process.env.CHECK_BACKGROUND_HUB) {
    const { checkThoughtHub } = await import('./cloud_browser_background_reply.mjs');
    await checkThoughtHub({ page, read, api, headers, address, wait, snap, url, freshReader });
    assert.deepEqual(errors, []);
    console.log('PASS no page errors, unexpected AI errors or external traffic');
  } else if (process.env.CHECK_SCENE_PERMISSIONS) {
    const {checkScenePermissions} = await import('./cloud_browser_scene_permissions.mjs');
    await checkScenePermissions({page, tab, button, read, api, headers, wait, snap, width, url, freshReader});
    assert.deepEqual(errors, []);
    console.log('PASS no page errors, unexpected AI errors or external traffic');
  } else if (process.env.CHECK_AI_OPTIONS) {
    const {checkAiOptions} = await import('./cloud_browser_ai_options.mjs');
    await checkAiOptions({page, tab, button, read, wait, snap, width});
    assert.deepEqual(errors, []);
    console.log('PASS model probes and inline suggestions without external traffic');
  } else if (process.env.CHECK_READING_TOOLS) {
    const {checkReadingTools} = await import('./cloud_browser_reading_tools.mjs');
    await checkReadingTools({page, tab, button, read, api, headers, address, wait, snap, width, url, freshReader});
    assert.deepEqual(errors, []);
    console.log('PASS no page errors, unexpected AI errors or external traffic');
  } else if (process.env.CHECK_SHELF_PROPOSALS) {
    const {checkShelfProposals} = await import('./cloud_browser_shelf_proposals.mjs');
    await checkShelfProposals({page, tab, button, read, api, headers, address, wait, snap});
    assert.deepEqual(errors, ['/api/ai/proposals 409']);
    console.log('PASS exactly one deliberate stale refusal, no external traffic');
  } else if (process.env.CHECK_APPEARANCE) {
    const {checkAppearance} = await import('./cloud_browser_appearance.mjs');
    await checkAppearance({page, tab, button, read, api, headers, address, patch, wait, snap, width});
    assert.deepEqual(errors, []);
    console.log('PASS custom themes, controls, help, shelf transitions, no external traffic');
  } else if (process.env.CHECK_STORAGE) {
    const {checkStorage} = await import('./cloud_browser_storage.mjs');
    await checkStorage({page, tab, button, read, api, headers, wait, snap, width, address, url});
    assert.deepEqual(errors, []);
    console.log('PASS isolated storage controls and no external traffic');
  } else if (process.env.CHECK_SERVICES) {
    const {checkServiceForms} = await import('./cloud_browser_service_forms.mjs');
    await checkServiceForms({page, tab, button, read, api, headers, wait, snap, width});
    assert.deepEqual(errors, []);
    console.log('PASS isolated service settings and no external traffic');
  } else {
  const hits = [];
  const image = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
    'base64',
  );
  upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    assert.equal(req.url, '/v1/chat/completions');
    const body = JSON.parse(Buffer.concat(chunks).toString());
    hits.push(body);
    const tool = body.messages.some((m) => m.role === 'tool');
    const aux = body.model !== 'dialog';
    const toolRequest = !aux && body.tools?.length && !tool;
    const message = {
      role: 'assistant',
      content:
        body.model === 'titles'
          ? JSON.stringify({ title: '叙事视角的变化', tags: ['叙事', '观察'] })
          : body.model === 'suggest'
            ? JSON.stringify(['换成第一人称会怎样？', '还有别的线索吗？'])
            : '**观察叙述者**，先读第一段。',
    };
    if (toolRequest) {
      message.content = null;
      message.tool_calls = body.tools.find((t) => t.function.name === 'search_notes')
        ? [
            {
              id: 'notes1',
              type: 'function',
              function: {
                name: 'search_notes',
                arguments: JSON.stringify({ query: '观察细节' }),
              },
            },
          ]
        : [
            [
              'companion_catalog',
              {
                action: 'create',
                kind: 'role',
                name: '叙事观察者',
                instructions: '根据人物的视角变化提出小问题。',
              },
            ],
            [
              'render_visualization',
              {
                title: '试着观察',
                text: '关注叙述者',
                html: '<p>第一人称和第三人称</p><button id="next">继续</button><script>document.getElementById("next").addEventListener("click",()=>openwebui.sendMessage("请比较两个人物的视角"))</script>',
              },
            ],
          ].map(([name, value], i) => ({
            id: 'c' + i,
            type: 'function',
            function: { name, arguments: JSON.stringify(value) },
          }));
    }
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(
      JSON.stringify({
        choices: [{ message }],
        usage: { prompt_tokens: 100, completion_tokens: 10, prompt_tokens_details: { cached_tokens: 75 } },
      }),
    );
  });
  upstream.listen(0, host);
  await once(upstream, 'listening');
  await api(
    'PUT',
    'services/config',
    {
      ai: {
        activeProviderId: 'test',
        providers: [
          {
            id: 'test',
            name: '本地模拟',
            model: 'dialog',
            models: ['dialog', 'titles', 'suggest'],
            protocol: 'openai',
            baseUrl: 'http://127.0.0.1:' + upstream.address().port + '/v1',
          },
        ],
        routes: { title: { id: 'test', model: 'titles' } },
      },
    },
    headers,
  );
  const titleSwitch = page.getByLabel(/首次回复后生成标题/);
  const suggestionSelect = page.locator('label').filter({ hasText: '智能追问建议' }).locator('select');
  const changeAiItem = async (label) => {
    await button('返回AI 设置').click();
    await button(label).click();
    await page.getByRole('heading', { name: label, exact: true }).waitFor();
  };
  const savePreference = async () => {
    const saved = page.waitForResponse((response) =>
      response.request().method() === 'PATCH' && response.url().endsWith('/api/preferences/ai'));
    await button('保存').click();
    assert((await saved).ok());
  };
  await tab('设置');
  await button('AI 设置').click();
  await button('伴读角色（系统提示词）').click();
  await page.getByLabel('默认伴读角色').selectOption('scholar');
  await savePreference();
  await changeAiItem('自定义全局系统指令');
  await page.getByRole('textbox', { name: '自定义全局系统指令', exact: true }).fill('合成的个人指令');
  await savePreference();
  await changeAiItem('会话标题与标签');
  await wait(async () => await titleSwitch.isEnabled());
  assert(!(await titleSwitch.isChecked()));
  await titleSwitch.check();
  await changeAiItem('智能追问建议');
  assert.equal(await suggestionSelect.inputValue(), '');
  await page.getByLabel('智能追问默认模型', { exact: true }).selectOption({ label: 'suggest' });
  const effort = page.getByLabel('智能追问推理强度', { exact: true });
  assert.equal(await effort.locator('option:checked').innerText(), '自动');
  await effort.selectOption('medium');
  await page.getByTestId('settings-save-ai-btn').click();
  await wait(async () => (await read('services/config')).ai.taskDefaults?.followUp?.effort === 'medium');
  await suggestionSelect.selectOption('default');
  // Another device reconfigures the same provider ID and model names.
  const source = await read('services/config');
  const draft = source.ai.providers[0];
  const baseUrl = draft.baseUrl;
  const changeDestination = async (target) => {
    const snapshot = await read('services/config');
    await api('PUT', 'services/config', {
      revision: snapshot.revision,
      ai: { activeProviderId: draft.id, providers: [{...draft, baseUrl: target}] }
    }, headers);
    await page.reload();
    await changeAiItem('会话标题与标签');
    await wait(async () => await titleSwitch.isEnabled());
  };
  await changeDestination(baseUrl + '/alternate');
  assert(!(await titleSwitch.isChecked()));
  await changeAiItem('智能追问建议');
  assert.equal(await suggestionSelect.inputValue(), 'default');
  await changeDestination(baseUrl);
  assert(await titleSwitch.isChecked());
  await changeAiItem('智能追问建议');
  assert.equal(await suggestionSelect.inputValue(), 'default');
  assert.equal(await effort.inputValue(), 'medium');
  console.log('PASS automatic titles pause on endpoint change; separate suggestions follow the cloud default');
  await snap('settings');
  assert.equal(hits.length, 0);
  await tab('AI 会话');
  const ai = page.getByTestId('ai-chat-input');
  await ai.fill('观察这张图片，有哪些线索？');
  await page
    .locator('input[aria-label="选择对话附图"]')
    .setInputFiles({ name: 'one.png', mimeType: 'image/png', buffer: image });
  await page.getByAltText('待发送的图片').waitFor();
  await page.getByTestId('ai-chat-send-btn').click();
  const next = button('换成第一人称会怎样？');
  if (process.env.DETAIL) {
    await delay(2600);
    console.log(
      'models',
      hits.map((h) => h.model),
      'after',
      JSON.stringify(
        (await read('ai/sessions')).sessions.map((s) => [s.title, s.revision, s.messages.length]),
      ),
    );
  }
  await next.waitFor();
  assert.equal(hits.length, 3);
  assert.equal(hits[0].model, 'dialog');
  assert(JSON.stringify(hits[0]).includes('合成的个人指令'));
  assert(JSON.stringify(hits[0]).includes('Read closely'));
  assert(JSON.stringify(hits[0]).includes(image.toString('base64')));
  assert.deepEqual(
    hits
      .slice(1)
      .map((m) => m.model)
      .sort(),
    ['suggest', 'titles'],
  );
  assert.equal(hits.find((m) => m.model === 'suggest').reasoning_effort, 'medium');
  assert.equal(hits.find((m) => m.model === 'titles').reasoning_effort, undefined);
  for (const a of hits.slice(1))
    assert(
      !a.tools &&
        !JSON.stringify(a).includes('合成的个人指令') &&
        !JSON.stringify(a).includes(image.toString('base64')),
    );
  const first = (await read('ai/sessions')).sessions[0];
  assert.equal(first.title, '叙事视角的变化');
  assert.deepEqual(first.generatedTags, ['叙事', '观察']);
  assert.equal(first.messages.length, 2);
  assert(!JSON.stringify(first).includes('还有别的线索吗'));
  assert(!JSON.stringify(first).includes(image.toString('base64')));
  await wait(() => page.getByAltText('对话附图').evaluate((el) => el.naturalWidth === 1));
  await snap('suggestions');
  await ai.fill('我的疑问');
  await next.click();
  assert.equal(await ai.inputValue(), '我的疑问\n换成第一人称会怎样？');
  await page.getByTestId('ai-chat-send-btn').click();
  await wait(() => hits.length === 5);
  await next.waitFor();
  assert.equal(hits[3].model, 'dialog');
  assert(!JSON.stringify(hits[3]).includes(image.toString('base64')));
  assert.equal(hits[4].model, 'suggest');
  console.log(
    'PASS new image only, shared role and instruction, isolated title and follow-up models, 2nd turn, original draft retained',
  );
  await page.reload();
  await ai.waitFor();
  assert.equal(await next.count(), 0);
  assert.equal(hits.length, 5);
  await tab('设置');
  await button('AI 设置').click();
  await button('会话标题与标签').click();
  await titleSwitch.uncheck();
  await changeAiItem('智能追问建议');
  await suggestionSelect.selectOption('');
  await tab('AI 会话');
  await page.locator('summary[aria-label=回答操作]').last().waitFor();
  await ai.fill('稍后再发送的草稿');
  await page.locator('summary[aria-label=回答操作]').last().press('Enter');
  await button('重新生成').last().click();
  await wait(() => hits.length === 6);
  await button('上一版本').waitFor();
  let active = (await read('ai/sessions')).sessions.find((s) => s.id === first.id);
  assert.deepEqual(active.leaves, [3, 4]);
  assert.equal(active.messages[4].parent, 2);
  assert.equal(await ai.inputValue(), '稍后再发送的草稿');
  assert(!JSON.stringify(hits[5]).includes('稍后再发送的草稿'));
  assert(!JSON.stringify(hits[5]).includes(image.toString('base64')));
  assert.equal(hits[5].messages.filter((m) => m.role === 'assistant').length, 1);
  await button('上一版本').click();
  await page.locator('summary[aria-label=问题操作]').first().press('Enter');
  await button('编辑并重发').first().click();
  const edit = page.getByRole('dialog', { name: '编辑并重发' });
  await edit.getByLabel('编辑问题').fill('请核对图片里的字体。');
  assert(await edit.getByLabel('重新发送原图').isChecked());
  await snap('edit');
  await button('发送到新分支').click();
  await page.locator('summary[aria-label=回答操作]').last().press('Enter');
  await button('连同原图重新生成').waitFor();
  await page.keyboard.press('Escape');
  await wait(() => hits.length === 7);
  assert(JSON.stringify(hits[6]).includes(image.toString('base64')));
  active = (await read('ai/sessions')).sessions.find((s) => s.id === first.id);
  assert.deepEqual(active.leaves, [3, 4, 6]);
  assert.equal(active.messages[5].parent, -1);
  assert.equal(active.messages[5].content, '请核对图片里的字体。');
  assert.equal(active.messages[0].content, '观察这张图片，有哪些线索？');
  assert.equal(await ai.inputValue(), '稍后再发送的草稿');
  await snap('branches');
  console.log(
    'PASS regenerate creates a sibling, editing reuses original image on selected branch without replacing draft or prior messages',
  );
  await width(1180);
  await page.getByTestId('ai-new-session-btn').click();
  await page.locator('summary[aria-label^="工具"]').first().click();
  await page.getByText('角色、技能与记忆', { exact: true }).click();
  await page.getByLabel('编辑自定义角色或技能').check();
  await page.getByLabel('交互展示').check();
  await page.locator('summary').filter({ hasText: '工具 · 2' }).click();
  await ai.fill('希望创建一个讨论角色，展示叙事视角的对照。');
  await page.getByTestId('ai-chat-send-btn').click();
  const view = button('打开交互视图');
  await view.waitFor();
  assert.equal(hits.length, 9);
  assert.deepEqual(hits[7].tools.map((t) => t.function.name).sort(), [
    'companion_catalog',
    'render_visualization',
  ]);
  assert.equal((await read('reading-data/roles')).items.length, 0);
  await view.click();
  await page.getByRole('dialog', { name: '试着观察' }).waitFor();
  await wait(
    async () =>
      await page
        .frameLocator('dialog iframe')
        .frameLocator('iframe')
        .getByText('第一人称和第三人称')
        .isVisible(),
  );
  await snap('visualization');
  await page.getByTitle('关闭交互视图').click();
  await page.getByRole('dialog', { name: '试着观察' }).waitFor({ state: 'hidden' });
  const confirm = button('确认应用');
  if (!(await confirm.isVisible())) await page.locator('summary').filter({ hasText: '待确认的修改' }).click();
  await snap('proposal');
  await confirm.click();
  await wait(async () => (await read('reading-data/roles')).items[0]?.data?.name === '叙事观察者');
  await page.reload();
  await ai.waitFor();
  await wait(async () => (await page.getByText('已应用', { exact: true }).count()) > 0);
  await view.waitFor();
  await page.locator('summary[aria-label^="工具"]').first().click();
  const visualization = page.getByLabel('交互展示', { exact: true });
  assert(await visualization.isChecked());
  await visualization.uncheck();
  await view.waitFor({ state: 'detached' });
  assert.equal(hits.length, 9);
  console.log(
    'PASS role proposal confirmed once, saved interaction permission survives reload, revoking hides the view without new calls',
  );
  await tab('设置');
  await button('AI 设置').click();
  await button('技能管理').click();
  await page.locator('summary').filter({ hasText: '内置技能' }).click();
  assert.equal(await page.locator('details dl dt').count(), 8);
  await page.getByText('批判阅读', { exact: true }).waitFor();
  await page.getByPlaceholder('名称 / 标题').fill('核对原话');
  await page.getByPlaceholder('详细指令…').fill('先找到书里的原话，再复述。');
  await button('保存条目').click();
  const enabled = page.getByLabel('在当前云库启用技能 核对原话');
  await enabled.waitFor();
  assert.equal(await enabled.isChecked(), false);
  await enabled.check();
  const custom = async () =>
    page.evaluate(async () => (await import('/src/api/skillSelection.ts')).enabledSkills());
  const original = (await read('reading-data/skills')).items[0];
  assert.deepEqual(await custom(), { [original.id]: original.revision });
  await snap('skills');
  await page
    .locator('section[aria-label=技能管理]')
    .filter({ has: enabled })
    .getByRole('button', { name: '编辑', exact: true })
    .click();
  await page.getByPlaceholder('详细指令…').fill('核对说话人和原话，区分引用。');
  await button('保存修改').click();
  await page.getByText('内容已更新，核对后可重新启用。').waitFor();
  assert.equal(await enabled.isChecked(), false);
  await enabled.check();
  const modified = (await read('reading-data/skills')).items[0];
  assert.notEqual(modified.revision, original.revision);
  assert.deepEqual(await custom(), { [original.id]: modified.revision });
  await enabled.uncheck();
  assert.deepEqual(await custom(), {});
  await tab('AI 会话');
  assert.equal(hits.length, 9);
  console.log(
    'PASS 8 built-in methods, custom skill off until enabled for this library, edit invalidates trust, disable without model calls',
  );
  const uploaded = await fetch(address + '/api/books/import', {
    method: 'POST',
    headers: { ...headers, 'x-filename': 'reader.txt' },
    body: '第一章 启程\n春天的原野上。\n山中鸟鸣。',
  });
  assert(uploaded.ok);
  const key = (await uploaded.json()).bookKey;
  const open = async () => {
    await page.goto(url + 'read/' + encodeURIComponent(key));
    await wait(() =>
      page.evaluate(() =>
        document
          .querySelector('iframe')
          ?.contentWindow.reader?.view?.renderer?.getContents()?.[0]
          ?.doc?.body?.innerText.includes('春天'),
      ),
    );
    await page.waitForTimeout(600);
  };
  await open();
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  const inside = page.getByTestId('inbook-ai-input');
  await wait(async () => await inside.isEnabled());

  await inside.fill('这本书的第一句是什么？');
  await page.getByTestId('inbook-ai-send-btn').click();
  await wait(async () =>
    (await read('ai/sessions')).sessions.some((s) => s.bookKey === key && s.messages.length === 2),
  );
  await page.getByText('观察叙述者', { exact: true }).last().waitFor();
  await snap('inbook');
  assert.equal(hits.length, 10);
  await inside.fill('尚未发送的书内问题');
  await page.locator('summary[aria-label=回答操作]').last().press('Enter');
  await button('重新生成').last().click();
  await button('上一版本').waitFor();
  await wait(() => hits.length === 11);
  const bookThread = (await read('ai/sessions')).sessions.find((s) => s.bookKey === key);
  assert.deepEqual(bookThread.leaves, [1, 2]);
  assert.equal(bookThread.messages[2].parent, 0);
  assert(!JSON.stringify(hits.at(-1)).includes('尚未发送的书内问题'));
  assert.equal(await inside.inputValue(), '尚未发送的书内问题');
  assert.equal(hits.at(-1).tools, undefined);
  const note = (type, cfi, readerNote, extra = {}) =>
    api(
      'POST',
      'books/' + encodeURIComponent(key) + '/notes',
      { type, cfi, content: '观察细节', chapter: '第一章', readerNote, ...extra },
      headers,
    );
  await note('highlight', 'here', '普通笔记');
  const rootPost = await note('thought', 'elsewhere', '读者私密文字');
  await note('thought', 'elsewhere', '论坛人工智能回复', { replyTo: rootPost.thoughtId, isAi: true });
  await page.locator('summary[aria-label="对话参数"]').click();
  await page.getByTestId('inbook-ai-scope-notes').click();
  const tools = page.locator('summary[aria-label^="工具"]').first();
  const consent = page.getByRole('checkbox', { name: '搜索笔记', exact: true });
  const question = async (enabled) => {
    const before = hits.length;
    await inside.fill('观察细节');
    await page.getByTestId('inbook-ai-send-btn').click();
    await wait(() => hits.length >= before + (enabled ? 2 : 1));
    await wait(async () => (await inside.isEnabled()) && (await inside.inputValue()) === '');
    const turn = hits.slice(before);
    assert.equal(turn.length, enabled ? 2 : 1);
    assert.equal(!!turn[0].tools?.some((t) => t.function.name === 'search_notes'), enabled);
    for (const text of ['普通笔记', '读者私密文字', '论坛人工智能回复']) {
      assert(!JSON.stringify(turn[0]).includes(text), 'no lookup before a tool call');
      assert.equal(JSON.stringify(turn.at(-1)).includes(text), enabled, text);
    }
  };
  await question(false);
  await tools.click();
  await consent.check();
  await tools.click();
  await question(true);
  await question(true);
  await tools.click();
  assert(await consent.isChecked());
  await consent.uncheck();
  await tools.click();
  await question(false);
  console.log('PASS notes scope alone grants no access. One saved switch includes notes, thoughts and AI replies until disabled.');
  assert.deepEqual(errors, []);
  console.log(
    'PASS in-book turn in a separate thread, no opt-in model or inherited tool calls, no external traffic',
  );
  }
} catch (e) {
  if (page && !page.isClosed()) {
    console.error((await page.locator('body').innerText()).slice(0, 600));
    await page.screenshot({ path: output + '/error.png' }).catch(() => {});
  }
  throw e;
} finally {
  await browser?.close();
  if (server?.exitCode === null) {
    process.kill(-server.pid, 'SIGTERM');
    await Promise.race([once(server, 'exit'), delay(3000)]);
  }
  upstream?.closeAllConnections();
  upstream?.close();
  await vite?.close();
  await fs.rm(dir, { recursive: true, force: true });
}
