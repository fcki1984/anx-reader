// Run via CHECK_STORAGE=1 node scripts/cloud_browser_assistance.mjs.
// Uses its throwaway library, generated titles, and this silent WAV provider.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';

function silence() {
  const pcm = Buffer.alloc(8000 * 2 * 12);
  const bytes = Buffer.alloc(44 + pcm.length);
  bytes.write('RIFF', 0);
  bytes.writeUInt32LE(36 + pcm.length, 4);
  bytes.write('WAVEfmt ', 8);
  bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20);
  bytes.writeUInt16LE(1, 22);
  bytes.writeUInt32LE(8000, 24);
  bytes.writeUInt32LE(16000, 28);
  bytes.writeUInt16LE(2, 32);
  bytes.writeUInt16LE(16, 34);
  bytes.write('data', 36);
  bytes.writeUInt32LE(pcm.length, 40);
  return bytes;
}

export async function checkStorage({
  page,
  tab,
  button,
  read,
  api,
  headers,
  wait,
  snap,
  width,
  address,
  url,
}) {
  let speech = 0,
    translated = 0;
  const local = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    if (req.url === '/audio') {
      speech++;
      res.setHeader('content-type', 'audio/wav');
      res.end(silence());
    } else {
      translated++;
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ translations: body.texts.map((t) => '译' + t) }));
    }
  });
  local.listen(0, '127.0.0.1');
  await once(local, 'listening');
  try {
    const base = 'http://127.0.0.1:' + local.address().port;
    await api(
      'PUT',
      'services/config',
      {
        translate: { provider: 'custom', baseUrl: base + '/translate' },
        tts: { engine: 'custom', baseUrl: base + '/audio', voice: 'test', speed: 1 },
      },
      headers,
    );
    const keys = [];
    for (const name of ['One', 'Two']) {
      const result = await fetch(address + '/api/books/import', {
        method: 'POST',
        headers: { ...headers, 'x-filename': name + '.txt' },
        body: name + '\nOnce upon a time. A traveller came by.',
      });
      assert.equal(result.status, 201);
      const key = (await result.json()).bookKey;
      keys.push(key);
      await api(
        'POST',
        'translate',
        { bookKey: key, texts: name === 'One' ? ['Alpha', 'Beta'] : ['Gamma'] },
        headers,
      );
    }
    const report = () => read('storage');
    const storage = async () => {
      await page.getByText('云库空间与阅读缓存', { exact: true }).click();
      await page.getByText(/其中译文缓存/).waitFor();
    };
    const clear = button('清除《One》的译文缓存');
    const limit = page.getByLabel('全库译文缓存上限', { exact: true });
    const audio = page.getByLabel('浏览器音频缓存上限', { exact: true });
    const count = async () => (await report()).translations.count;
    const edits = [];
    page.on('request', (req) => {
      if (req.url().includes('/api/translate/cache')) edits.push(req.method());
    });
    await tab('设置');
    await button('存储').click();
    await storage();
    await width(320);
    await page.getByText(/云库已登记用量/).scrollIntoViewIfNeeded();
    await snap('storage-overview');
    await clear.scrollIntoViewIfNeeded();
    assert.equal(await limit.inputValue(), '20000');
    assert.equal(await audio.inputValue(), '8');
    assert.equal(await count(), 3);
    await snap('storage-narrow');
    const filter = page.getByLabel('筛选有译文缓存的书');
    await filter.fill('two');
    assert.equal(await clear.count(), 0);
    await filter.fill('');
    page.once('dialog', (d) => d.dismiss());
    await clear.click();
    page.once('dialog', (d) => d.dismiss());
    await limit.selectOption('0');
    await button('刷新用量').click();
    await wait(() => limit.isEnabled());
    assert.deepEqual(edits, []);
    assert.equal(await count(), 3);
    console.log('PASS 320px, two titles, filter, cancel, refresh, no implicit writes');
    const panel = page.locator('details').filter({ has: limit });
    const apply = panel.getByRole('button', { name: '应用', exact: true });
    const custom = async (control) => {
      await control.selectOption('custom');
      return panel.getByLabel('自定义' + await control.getAttribute('aria-label'), { exact: true });
    };
    const draft = await custom(limit);
    for (const invalid of ['', ' ', '-1', '1.2', '1e3', '9007199254740992']) {
      await draft.fill(invalid);
      assert(await apply.isDisabled());
    }
    await draft.fill('0');
    await draft.blur();
    await button('刷新用量').click();
    await wait(() => limit.isEnabled());
    assert.deepEqual(edits, []);
    assert.equal(await count(), 3);
    await draft.fill('50001');
    await snap('storage-custom');
    await apply.click();
    await wait(async () => await limit.inputValue() === '50001' && await limit.isEnabled());
    const budget = await custom(audio);
    await budget.fill('4096');
    await budget.press('Enter');
    await wait(async () => await audio.inputValue() === '4096');
    await page.reload();
    await storage();
    assert.equal(await limit.inputValue(), '50001');
    assert.equal(await audio.inputValue(), '4096');
    await (await custom(audio)).fill('0');
    page.once('dialog', (d) => d.dismiss());
    await apply.click();
    assert.equal(await audio.inputValue(), '4096');
    await (await custom(limit)).fill('1');
    await api('PATCH', 'translate/cache', { previous: 50001, limit: 60002 }, headers);
    page.once('dialog', (d) => d.accept());
    await apply.click();
    await page.getByText('操作未确认，请核对最新用量后重试。').waitFor();
    assert.equal(await limit.inputValue(), '60002');
    assert.equal(await count(), 3);
    assert.deepEqual(edits.splice(0), ['PATCH', 'PATCH']);
    console.log('PASS custom capacities survive reload, unsubmitted zero, invalid input, cancelled audio clear and stale reduction');
    await width(1180);
    page.once('dialog', (d) => d.accept());
    await clear.click();
    await clear.waitFor({ state: 'detached' });
    assert.equal(await count(), 1);
    assert.equal((await report()).translations.books[0].bookKey, keys[1]);
    assert.deepEqual(edits, ['DELETE']);
    await snap('storage-cleared');
    page.once('dialog', (d) => d.accept());
    await limit.selectOption('0');
    await wait(async () => (await count()) === 0);
    await wait(() => limit.isEnabled());
    await api('POST', 'translate', { bookKey: keys[1], text: 'Delta' }, headers);
    assert.equal(await count(), 0);
    await limit.selectOption('1000');
    await wait(async () => (await report()).translations.limit === 1000);
    page.once('dialog', (d) => d.dismiss());
    await audio.selectOption('1');
    assert.equal(await audio.inputValue(), '4096');
    page.once('dialog', (d) => d.accept());
    await audio.selectOption('1');
    await page.reload();
    await storage();
    assert.equal(await limit.inputValue(), '1000');
    assert.equal(await audio.inputValue(), '1');
    assert.equal(translated, 3);
    assert.equal(speech, 0);
    assert.deepEqual(edits, ['DELETE', 'PATCH', 'PATCH']);
    console.log(
      'PASS only edited book cleared; stop, restore, reload and audio limit with no calls from settings',
    );
    const other = await page.context().newPage();
    try {
      await other.goto(url + 'read/' + encodeURIComponent(keys[0]));
      await other.waitForFunction(
        () => !!document.querySelector('iframe')?.contentWindow.reader?.view?.lastLocation?.cfi,
      );
      const id = (n) => other.getByTestId('tts-' + n + '-btn');
      const bar = other.getByTestId('tts-control-bar');
      await other.getByTestId('epub-tts-btn').click();
      await id('play').click();
      await bar.getByText(/本次音频 · 188 KiB/).waitFor();
      await id('stop').click();
      await id('play').click();
      await other.waitForTimeout(300);
      assert.equal(speech, 1);
      other.once('dialog', (d) => d.dismiss());
      await id('clear-memory').click();
      await bar.getByText(/本次音频 · 188 KiB/).waitFor();
      other.once('dialog', (d) => d.accept());
      await id('clear-memory').click();
      await bar.getByText(/本次音频 · 0 KiB/).waitFor();
      await id('stop').click();
      await id('play').click();
      await bar.getByText(/本次音频 · 188 KiB/).waitFor();
      assert.equal(speech, 2);
      page.once('dialog', (d) => d.accept());
      await audio.selectOption('0');
      await bar.getByText(/本次音频 · 0 KiB/).waitFor();
      await id('stop').click();
      await id('play').click();
      await wait(() => speech === 3);
      await id('stop').click();
      assert.equal(
        await other.evaluate(() => JSON.stringify(localStorage).includes('Once upon a time.')),
        false,
      );
      console.log(
        'PASS actual synthetic WAV replay, manual clear, another tab disables memory, replay refetches.',
      );
    } finally {
      await other.close();
    }
  } finally {
    local.closeAllConnections();
    local.close();
  }
}
