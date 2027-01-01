// Run from cloud_browser_chat_capture against the same temporary loopback hub.
// Use a second browser profile to rule out sessionStorage/localStorage restoration.
import assert from 'node:assert/strict';

export async function checkModelHistory({
  page,
  browser,
  password,
  url,
  api,
  read,
  headers,
  epubKey,
  wait,
  snap,
  open,
  ai,
  hits,
}) {
  const prior = hits.length;
  const old = (await read('services/config')).ai.providers[0];
  const second = {
    id: 'alternate',
    name: '手选服务',
    protocol: 'openai',
    model: 'not-picked',
    models: ['picked'],
    baseUrl: old.baseUrl,
  };
  const configure = (model, keepSecond = true, replacement = second) =>
    api(
      'PUT',
      'services/config',
      {
        ai: {
          activeProviderId: old.id,
          routes: { chat: { id: old.id, model } },
          efforts: { chat: 'high' },
          providers: [{ ...old, models: ['dialog', 'scene-next'] }, ...(keepSecond ? [replacement] : [])],
        },
      },
      headers,
    );
  await configure('dialog');
  const id = 'local-epub-extra';
  const chat = url + 'ai?session=' + id;
  const stored = async () => (await read('ai/sessions')).sessions.find((s) => s.id === id);
  const model = (p) => p.getByLabel('本次对话模型', { exact: true });
  const label = (p) => model(p).evaluate((element) => element.parentElement.querySelector('[data-resolved-choice]').textContent);
  const choose = (value) => model(page).selectOption(value);
  const selected = JSON.stringify(['alternate', 'picked']);
  const dialog = JSON.stringify([old.id, 'dialog']);
  const globalInput = page.getByTestId('ai-chat-input');
  const send = async (inside, text, expected) => {
    const input = page.getByTestId(inside ? 'inbook-ai-input' : 'ai-chat-input');
    const button = page.getByTestId(inside ? 'inbook-ai-send-btn' : 'ai-chat-send-btn');
    const count = hits.length;
    const finished = page.waitForEvent('requestfinished', (request) =>
      request.url().endsWith('/api/ai/chat/stream'),
    );
    await input.fill(text);
    await button.click();
    const turn = (await finished).postDataJSON();
    await button.waitFor();
    await wait(async () => (await stored()).messages.at(-1)?.content === '合成答复第' + (count + 1) + '次');
    assert.equal(hits.length, count + 1);
    assert.equal(hits.at(-1).model, expected);
    assert.equal(hits.at(-1).reasoning_effort, 'high');
    assert.equal(turn.sessionId, id);
    assert.equal(turn.sendImage, false);
    return turn;
  };
  await page.goto(chat);
  await wait(async () => (await globalInput.isEnabled()) && (await model(page).isEnabled()));
  const initialValue = await model(page).inputValue();
  assert([dialog, 'unavailable'].includes(initialValue));
  await choose(selected);
  assert.equal(await label(page), 'picked');
  await snap('model-selected');
  const initial = await send(false, '手选 B 的问题', 'picked');
  assert.equal(initial.providerId, 'alternate');
  assert.equal(initial.model, 'picked');
  const saved = await stored();
  assert.equal(saved.modelSelection, 'explicit');
  assert.equal(saved.serviceId, 'alternate');
  assert.equal(saved.model, 'picked');
  const bundle = await read('sync/ai-history');
  const native = bundle.conversations.find((s) => s.id === id);
  assert.equal(native.serviceId, 'alternate');
  assert.equal(native.model, 'picked');
  assert(!JSON.stringify(native).includes(old.baseUrl));
  console.log(
    'PASS scene A, manual B, header and actual local provider agree, also in native sync; high effort retained',
  );
  const peer = await browser.newContext({ viewport: { width: 390, height: 800 } });
  const errors = [];
  try {
    await peer.route('**/*', (route) => {
      if (new URL(route.request().url()).origin === new URL(url).origin) return route.continue();
      errors.push('external request');
      return route.abort();
    });
    const secondPage = await peer.newPage();
    secondPage.on('pageerror', (err) => errors.push(err.message));
    secondPage.setDefaultTimeout(15000);
    await secondPage.goto(url);
    await secondPage.locator('input[type=password]').fill(password);
    await secondPage.locator('form button[type=submit]').click();
    await secondPage.getByRole('navigation', { name: '主导航' }).waitFor();
    await secondPage.goto(chat);
    await wait(async () => (await label(secondPage)).includes('picked'));
    assert.equal(await model(secondPage).inputValue(), selected);
    assert.equal(await label(secondPage), 'picked');
    assert.deepEqual(errors, []);
    assert.equal(hits.length, prior + 1);
    console.log('PASS a new login in a clean browser profile restores B without generating a response');
  } finally {
    await peer.close();
  }
  await open(epubKey);
  await page.waitForFunction(
    () => document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
  );
  await ai();
  const picker = page.getByLabel('本书对话', { exact: true });
  // Entering from the shelf never implicitly resumes a book session.
  assert.equal(await picker.inputValue(), '');
  assert.equal(await model(page).inputValue(), dialog);
  await picker.selectOption(id);
  assert.equal(await model(page).inputValue(), selected);
  const other = (await read('ai/sessions')).sessions.find((s) => s.id !== id && s.bookKey === epubKey);
  await picker.selectOption(other.id);
  if (!other.model && !other.serviceId && (await model(page).inputValue()) === 'unavailable') {
    await choose(dialog);
  }
  assert.equal(await model(page).inputValue(), dialog);
  assert((await label(page)).includes('dialog'));
  await picker.selectOption(id);
  assert.equal(await model(page).inputValue(), selected);
  assert.equal(await label(page), 'picked');
  await snap('model-restored');
  const next = await send(true, '回到原会话', 'picked');
  assert.equal(next.providerId, 'alternate');
  assert.equal(next.webSearch, undefined);
  assert.equal(next.bookAgent, undefined);
  assert.deepEqual(next.grants, []);
  console.log(
    'PASS EPUB pick another session and reopen, keep B with no historical image or tool permissions',
  );
  for (const replacement of [
    { ...second, baseUrl: old.baseUrl + '/redirected' },
    { ...second, modelProtocols: { picked: 'responses' } },
  ]) {
    await configure('dialog', true, replacement);
    await page.goto(chat);
    await wait(async () => (await label(page)).includes('请重新选择对话模型'));
    assert.equal(await model(page).inputValue(), 'unavailable');
    assert.equal(hits.length, prior + 2);
  }
  console.log('PASS reopen after an endpoint or per-model protocol change requires a new selection');
  await configure('dialog', false);
  await page.goto(chat);
  await wait(async () => (await label(page)).includes('请重新选择对话模型'));
  await globalInput.fill('手动选回对话模型');
  assert(await page.getByTestId('ai-chat-send-btn').isDisabled());
  assert.equal(await model(page).inputValue(), 'unavailable');
  assert.equal(hits.length, prior + 2);
  await snap('model-unavailable');
  await choose(dialog);
  assert.equal(await globalInput.inputValue(), '手动选回对话模型');
  const follow = await send(false, '手动选回对话模型', 'dialog');
  assert.equal(follow.providerId, old.id);
  assert.equal(follow.model, 'dialog');
  assert.equal((await stored()).modelSelection, 'explicit');
  await configure('scene-next', false);
  await page.reload();
  await wait(async () => (await label(page)) === 'dialog');
  assert.equal(await model(page).inputValue(), dialog);
  const create = page.getByTestId('ai-new-session-btn');
  if (!(await create.isVisible())) {
    await page.getByRole('button', { name: '会话列表', exact: true }).click();
  }
  await create.click();
  await wait(async () => (await label(page)) === 'scene-next');
  assert.equal(hits.length, prior + 3);
  console.log(
    'PASS retired route blocks send and keeps the text, only the new conversation takes a later scene change',
  );
}
