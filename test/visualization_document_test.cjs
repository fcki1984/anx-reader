// Invoked by test/service/visualization_document_test.dart with CHROMIUM_BIN.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { chromium } = require('playwright-core');

async function run() {
  const documents = JSON.parse(fs.readFileSync(0, 'utf8'));
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM_BIN,
    headless: true,
    args: ['--disable-background-networking', '--host-resolver-rules=MAP * ~NOTFOUND'],
  });
  try {
    const context = await browser.newContext({ offline: true, serviceWorkers: 'block' });
    const attempted = [];
    context.on('request', request => {
      if (!request.url().startsWith('data:')) attempted.push(request.url());
    });
    await context.route('**/*', route => route.abort());
    for (const [name, doc] of Object.entries(documents)) {
      const page = await context.newPage();
      page.setDefaultTimeout(3000);
      if (name === 'hostile' || name === 'static') {
        await page.setContent(doc);
      } else {
        await page.goto('data:text/html;base64,' + Buffer.from(doc).toString('base64'));
      }
      // Playwright waitForFunction uses eval, which the document policy denies.
      for (let i = 0; i < 80; i++) {
        if (await page.evaluate(() => anxReady() || anxFailed())) break;
        await page.waitForTimeout(100);
      }
      const frame = page.frames()[1];
      assert.equal(frame.url(), 'about:srcdoc');
      assert.equal(await frame.evaluate(() => origin), 'null');
      assert.equal(await frame.evaluate(() => {
        try { return !!parent.document; } catch (_) { return false; }
      }), false);
      if (['busy', 'error', 'quota', 'oversize'].includes(name)) {
        assert.equal(await page.evaluate(() => anxFailed()), true);
        assert.equal(await page.locator('#notice').isVisible(), true);
        if (name === 'oversize') {
          assert.equal(await frame.locator('main').textContent(), '');
        } else {
          assert.equal(await frame.locator('p').textContent(), 'Static text');
        }
      } else {
        assert.equal(await page.evaluate(() => anxReady()), true, name);
      }
      if (name === 'bond') {
        const price = frame.locator('#price');
        assert.equal(await price.textContent(), '1000.00 元');
        for (let i = 0; i < 4; i++) await frame.locator('#rate').press('ArrowRight');
        await frame.getByText('913.41 元', { exact: true }).waitFor();
        assert.equal(await page.evaluate(() => anxTakeDraft()), '');
        await frame.locator('#ask').click();
        await page.waitForTimeout(150);
        assert.equal(await page.evaluate(() => anxTakeDraft()),
          '利率是 5% 时，为什么债券值 913.41 元？');
      }
      if (name === 'ui') {
        assert.equal(await frame.locator('#out').textContent(), 'zh-CN');
        assert.equal(await frame.locator('#dot').getAttribute('fill'), 'blue');
        assert.equal(await frame.locator('p').textContent(), 'dark');
        assert.deepEqual(await frame.evaluate(() =>
          [...document.querySelector('canvas').getContext('2d').getImageData(5, 5, 1, 1).data]
        ), [255, 0, 0, 255]);
        await frame.locator('#year').press('ArrowRight');
        await frame.locator('#ask').click();
        await page.waitForTimeout(150);
        assert.equal(await frame.locator('#out').textContent(), '1991');
        assert.deepEqual(await page.evaluate(() => [anxTakeDraft(), anxTakeDraft()]), ['继续讨论 🛶', '']);
      }
      if (name === 'hostile') {
        await page.evaluate(() => window.postMessage({draft:'spoof'}, '*'));
        await page.waitForTimeout(250);
        assert.equal(await page.evaluate(() => anxTakeDraft()), '');
        assert.equal(await frame.locator('#status').textContent(), Array(11).fill('undefined').join(' '));
        assert.equal(await frame.locator('iframe,form,a,object,base,link,[onload],[onclick],[onerror],[href],[src]').count(), 0);
        assert.equal(await frame.locator('main').innerHTML().then(s => s.includes('example.invalid')), false);
        await frame.locator('#safe').click();
        await page.waitForTimeout(150);
        assert.equal(await page.evaluate(() => anxTakeDraft()), '');
      }
      if (name === 'static') {
        await frame.locator('summary').click();
        assert.equal(await frame.locator('details').getAttribute('open'), '');
      }
      if (name === 'exit') {
        await frame.locator('#leave').click();
        await page.locator('#notice').waitFor({ state: 'visible', timeout: 6000 });
        assert.deepEqual(await page.evaluate(() => [anxFailed(), anxReady(), anxTakeDraft()]),
          [true, false, '']);
      }
      assert.equal(context.pages().length, 1);
      assert.equal(page.frames().length, 2);
      await page.close();
    }
    assert.deepEqual(attempted, []);
    console.log('PASS');
  } finally { await browser.close(); }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
