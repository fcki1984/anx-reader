// CHECK_CONVERSATION=1 node scripts/cloud_browser_chat_drafts.mjs
// Synthetic sessions, browser-only stream and an isolated Vite server.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

export async function checkConversation({
  page,
  sessions,
  books,
  button,
  snap,
  url,
  root,
  flush,
  sent,
  save,
}) {
  const branch = [];
  for (let turn = 1; turn <= 14; turn++) {
    branch.push({
      role: 'user',
      id: 'q' + turn,
      content: turn === 3 ? '如何用铜镜反射阳光？' : '阅读问题 ' + turn,
    });
    if (turn === 4) branch.push({ role: 'assistant', id: 'tool', content: '隐藏工具回执', internal: true });
    const text =
      turn === 5
        ? '## 光的传播\n\nİstanbul 🌊 城市历史。\n\n' +
          '第一组实验先记录相同的测量距离。\n\n'.repeat(30) +
          '蓝宝石折射。\n\n' +
          '第二组实验记录相同的入射角度。\n\n'.repeat(15)
        : turn === 6
          ? '```text\n开头' + '很宽的代码行'.repeat(50) + 'İstanbul 横向命中\n```'
          : '这是一组离线的讨论样本，检查字号、定位和滚动。'.repeat(3);
    branch.push({ role: 'assistant', id: 'a' + turn, content: text });
  }
  const mainTip = branch.length - 1;
  Object.assign(sessions[0], {
    messages: [
      ...branch,
      { role: 'user', id: 'alternate-q', parent: 1, content: '历史分支的琥珀' },
      { role: 'assistant', id: 'alternate-a', content: '历史版本的答复' },
    ],
    leaves: [mainTip, mainTip + 2],
    activeTip: mainTip,
    contextSummary: { throughId: 'a7', text: '只给模型的压缩内容' },
  });
  sessions[1].messages = branch;
  const target = url + '/ai?session=a1';
  const nav = page.locator('.anx-turn-nav > summary');
  const search = page.getByLabel('输入轮次或关键词');
  const input = page.locator('.anx-composer textarea');
  const results = page.locator('.anx-turn-matches > button');
  const row = (id) => page.locator('[data-chat-row="' + id + '"]');
  const paint = () =>
    page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
  const latest = async () => {
    await button('回到最新消息').click();
    await page.waitForFunction(() => {
      const area = document.querySelector('[data-chat-scroll]');
      return area.scrollHeight - area.clientHeight - area.scrollTop <= 2;
    });
  };
  const top = (id) =>
    row(id).evaluate(
      (node) =>
        node.getBoundingClientRect().top - node.closest('[data-chat-scroll]').getBoundingClientRect().top,
    );
  const number = async (value) => {
    await nav.click();
    await search.fill(String(value));
    assert.equal(await results.count(), 1);
    await search.press('Enter');
    await search.waitFor({ state: 'hidden' });
    await paint();
  };
  const checkGeometry = async (where) => {
    await input.waitFor();
    await paint();
    const metrics = await page.locator('.anx-composer').evaluate((box) => {
      const controls = [
        '.anx-chat-add > summary',
        '.anx-tools-picker > summary',
        '.anx-web-picker > summary',
        '.anx-model-picker',
        '.anx-parameters-picker > summary',
        '.anx-composer-send',
      ].map((selector) => box.querySelector(selector));
      const rect = box.getBoundingClientRect();
      const visual = controls.map((node) => {
        const r = node.getBoundingClientRect();
        return [
          r.left,
          r.right,
          r.y + r.height / 2,
          node.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)),
        ];
      });
      const heading = document.querySelector('.anx-conversation-heading');
      const center = (node) => {
        const r = node.getBoundingClientRect();
        return r.left + r.width / 2;
      };
      return {
        overflow: box.scrollWidth - box.clientWidth,
        left: rect.left,
        right: rect.right,
        visual,
        title: heading ? Math.abs(center(heading) - center(heading.querySelector('.anx-chat-title'))) : 0,
        label: box.querySelector('[data-resolved-choice]').textContent,
        wrench: box.querySelector('.anx-tools-icon').getBoundingClientRect().width,
        count: box.querySelector('.anx-tools-count').textContent,
      };
    });
    const label = where + ' ' + page.viewportSize().width + ' ' + JSON.stringify(metrics);
    assert(metrics.wrench > 0 && metrics.count === '0' && metrics.label === 'picture', label);
    assert(metrics.overflow <= 1 && metrics.title <= 1, label);
    for (const [index, [left, right, y, hit]] of metrics.visual.entries()) {
      assert(left >= metrics.left && right <= metrics.right && left < right && hit, label);
      assert(
        Math.abs(y - metrics.visual[0][2]) <= 1 && (!index || left >= metrics.visual[index - 1][1]),
        label,
      );
    }
  };
  const font = async () =>
    page.evaluate(() => {
      const size = (selector) => parseFloat(getComputedStyle(document.querySelector(selector)).fontSize);
      return {
        input: size('.anx-composer textarea'),
        answer: size('[data-chat-row="a5"] p'),
        heading: size('[data-chat-row="a5"] h2'),
        icon: document.querySelector('.anx-tools-icon').getBoundingClientRect().width,
      };
    });
  const verifyTurns = async (where) => {
    const area = page.locator('[data-chat-scroll]');
    await row('q14').waitFor();
    if (await button('回到最新消息').count()) await latest();
    await paint();
    assert.match(await nav.innerText(), /^14\s*\/\s*14$/);
    await row('a9').evaluate((node) => {
      const scroller = node.closest('[data-chat-scroll]');
      scroller.scrollTop += node.getBoundingClientRect().top - scroller.getBoundingClientRect().top + 33;
    });
    await button('回到最新消息').waitFor();
    await paint();
    const anchor = await top('a9');
    assert(Math.abs(anchor + 33) < 2);
    await nav.click();
    await search.waitFor();
    if (where === 'pdf') {
      await page.evaluate(() => {
        Object.defineProperty(visualViewport, 'height', { value: 300, configurable: true });
        visualViewport.dispatchEvent(new Event('resize'));
      });
      const popup = await page.locator('.anx-turn-nav > .anx-chat-menu-panel').boundingBox();
      assert(popup.y >= 0 && popup.y + popup.height <= 300, JSON.stringify(popup));
      await page.evaluate(() => {
        delete visualViewport.height;
        visualViewport.dispatchEvent(new Event('resize'));
      });
      console.log('PASS PDF turn search stays above a simulated 300px visual viewport keyboard');
    }
    assert.equal(await results.count(), 14);
    for (const query of ['琥珀', '隐藏工具', '只给模型', '20', '代码或字符图']) {
      await search.fill(query);
      await page.getByText('当前分支没有匹配的轮次', { exact: true }).waitFor();
    }
    await search.fill('铜镜');
    assert.equal(await results.count(), 1);
    await results.first().click();
    await paint();
    assert(Math.abs(await top('q3')) <= 2);
    assert.match(await nav.innerText(), /^3\s*\/\s*14$/);
    await button('返回第 9 轮').click();
    await paint();
    assert(Math.abs((await top('a9')) - anchor) < 2);
    await nav.click();
    await search.fill('蓝宝石');
    assert.equal(await results.count(), 1);
    assert.match(await results.first().innerText(), /答 · .*蓝宝石/s);
    await snap('turns-' + where + '-search');
    await search.press('Enter');
    await paint();
    const hit = page.getByText('蓝宝石折射。', { exact: true });
    const bounds = await area.boundingBox(),
      point = await hit.boundingBox();
    assert(point.y >= bounds.y && point.y < bounds.y + bounds.height, JSON.stringify({ bounds, point }));
    assert.match(await nav.innerText(), /^5\s*\/\s*14$/);
    const code = row('a6').locator('.anx-chat-code > pre');
    const setWrap = async (wrapped) => {
      await page.locator('summary[aria-label="会话菜单"]').click();
      await page.getByRole('link', { name: 'AI 会话设置', exact: true }).click();
      const settings = page.getByRole('dialog', { name: '对话所需设置' });
      const toggle = settings.getByRole('switch', { name: '长行自动换行', exact: true });
      assert.equal(await toggle.isChecked(), !wrapped);
      await toggle.setChecked(wrapped);
      await flush();
      await button('返回对话').click();
      await settings.waitFor({ state: 'hidden' });
      await paint();
    };
    const findWide = async (wrapped) => {
      assert.equal(await code.getAttribute('data-wrap'), String(wrapped));
      const before = await hit.boundingBox();
      await nav.click();
      await search.fill('横向命中');
      assert.equal(await results.locator('mark').innerText(), '横向命中');
      await search.press('Enter');
      await search.waitFor({ state: 'hidden' });
      await paint();
      const visibility = await code.evaluate(scroller => {
        // This fixture uses a plain text code fence, so its original text is
        // a single node even with syntax highlighting enabled.
        const text = scroller.querySelector('code').firstChild;
        const at = text.data.indexOf('横向命中');
        const range = document.createRange();
        range.setStart(text, at);
        range.setEnd(text, at + 4);
        const selected = range.getBoundingClientRect();
        const rect = scroller.getBoundingClientRect();
        const area = scroller.closest('[data-chat-scroll]').getBoundingClientRect();
        return {
          overflow: scroller.scrollWidth > scroller.clientWidth + 1,
          moved: scroller.scrollLeft > 0,
          visible: selected.left >= rect.left - 1 && selected.right <= rect.right + 1 &&
            selected.top >= area.top - 1 && selected.bottom <= area.bottom + 1,
        };
      });
      assert.deepEqual(visibility, { overflow: !wrapped, moved: !wrapped, visible: true });
      await snap('turns-' + where + (wrapped ? '-wrapped' : '-horizontal'));
      await button('返回第 5 轮').click();
      await paint();
      assert.equal(await code.evaluate(node => node.scrollLeft), 0);
      assert(Math.abs((await hit.boundingBox()).y - before.y) < 2);
    };
    await findWide(true);
    await setWrap(false);
    await findWide(false);
    await setWrap(true);
    console.log('PASS', where, 'wrapped hit visible, unwrapped hit scrolled horizontally, both returned to turn 5');
    await number(2);
    assert(Math.abs(await top('q2')) <= 2);
    await snap('turns-' + where + '-return');
    await latest();
    assert.equal(await page.locator('.anx-turn-return').count(), 0);
    console.log(
      'PASS',
      where,
      '14 user questions, hidden tools and other branch excluded, compressed questions, long answer hit, exact return and latest',
    );
  };
  const growth = async (where) => {
    const height = async (lines) => {
      await input.fill(Array.from({ length: lines }, (_, i) => '第 ' + i + ' 行').join('\n'));
      await paint();
      return input.evaluate((el) => ({
        height: el.offsetHeight,
        line: parseFloat(getComputedStyle(el).lineHeight),
        overflow: el.scrollHeight - el.clientHeight,
      }));
    };
    const one = await height(1),
      three = await height(3),
      six = await height(6),
      ten = await height(10);
    const measurements = JSON.stringify({ one, three, six, ten });
    assert(
      one.height < three.height && three.height < six.height && six.height === ten.height && ten.overflow > 0,
      measurements,
    );
    assert(Math.abs(six.height - (six.line * 6 + 10)) < 2, measurements);
    await input.fill('**保留格式**');
    await button('显示 Markdown 源码').click();
    assert.equal(await input.inputValue(), '**保留格式**');
    await button('显示 Markdown 样式').click();
    assert.equal(await input.inputValue(), '保留格式');
    await input.fill('');
    await page.locator('.anx-message-hint').waitFor({ state: 'hidden' });
    console.log('PASS', where, 'Markdown round trip and six-line growth', measurements);
  };
  await page.goto(target);
  await verifyTurns('global');
  for (const width of [320, 390, 720, 1280]) {
    await page.setViewportSize({ width, height: 844 });
    await checkGeometry('global');
  }
  const base = await font();
  await button('增大会话字号').click();
  const larger = await font();
  assert(
    larger.input === base.input + 1 &&
      larger.answer === larger.input &&
      larger.heading > base.heading &&
      larger.icon === base.icon,
  );
  await growth('global');
  await number(3);
  await row('a3')
    .locator('p')
    .first()
    .evaluate((el) => {
      const range = document.createRange();
      range.selectNodeContents(el);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
    });
  await button('引用选中文字').click();
  const chip = button('移除引用');
  assert((await chip.boundingBox()).y < (await input.boundingBox()).y);
  await input.fill('引用不会替换我输入的内容。');
  await snap('conversation-wide');
  await chip.click();
  assert.equal(await input.inputValue(), '引用不会替换我输入的内容。');
  await input.fill('');
  await flush();
  await page.goto(target + '&message=q7');
  await page.waitForURL(target);
  await row('q7').waitFor();
  await paint();
  assert(Math.abs(await top('q7')) <= 2);
  await page.goto(target + '&message=alternate-q');
  // The one-time scroll is consumed, but a temporary sibling is
  // identified by its exact answer until we return to the saved branch.
  const alternate = target + '&answer=alternate-a';
  await page.waitForURL(alternate);
  await row('alternate-q').waitFor();
  assert.equal(await row('q7').count(), 0);
  await nav.click();
  await search.fill('琥珀');
  assert.equal(await results.count(), 1);
  await search.press('Enter');
  await search.waitFor({ state: 'hidden' });
  assert.match(await nav.innerText(), /^2\s*\/\s*2$/);
  await page.goBack();
  await page.waitForURL(target);
  await row('q7').waitFor();
  assert.equal(await row('alternate-q').count(), 0);
  await page.goForward();
  await page.waitForURL(alternate);
  await row('alternate-a').waitFor();
  assert.equal(await row('q7').count(), 0);
  assert.equal(sessions[0].activeTip, mainTip);
  assert.equal(sent.length, 0);
  await page.goto(target + '&message=absent');
  await page.getByText('此会话中找不到原消息。', { exact: true }).waitFor();
  assert.equal(await row('alternate-q').count(), 0);
  console.log(
    'PASS global title centered, inline controls 320/390/720/1280, reference removal, memory source in main and alternate paths without a branch write, missing source',
  );
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(url + '/read/a');
  await revealReaderToolbar(page);
  await page.getByTestId('epub-ai-btn').click();
  await page.getByLabel('本书对话').selectOption('a1');
  await row('q14').waitFor();
  await button('展开书内对话').click();
  await button('收起书内对话').waitFor();
  await paint();
  assert.deepEqual(await font(), larger);
  await button('减小会话字号').click();
  assert.deepEqual(await font(), base);
  await verifyTurns('book');
  await growth('book');
  for (const width of [390, 320]) {
    await page.setViewportSize({ width, height: 844 });
    await checkGeometry('book');
    await snap('conversation-book-' + width);
  }
  await nav.click();
  await search.waitFor();
  await page.keyboard.press('Escape');
  await search.waitFor({ state: 'hidden' });
  await button('收起书内对话').waitFor();
  console.log(
    'PASS shared cloud font, scalable input, answer and Markdown heading, fixed icon size, 320/390 book controls, Escape keeps full screen',
  );
  await flush();
  const pdf = join(root, 'sample.pdf');
  execFileSync('dart', ['server/test/pdf_fixture.dart', pdf]);
  const data = await readFile(pdf);
  await page.route(url + '/api/**/*.pdf*', (route) =>
    route.fulfill({ contentType: 'application/pdf', body: data }),
  );
  Object.assign(books[1], { format: 'pdf', filePath: 'book.pdf' });
  sessions[2].messages = branch;
  await page.goto(url + '/read/b');
  await page.locator('[data-pdf-page] canvas').first().waitFor();
  await revealReaderToolbar(page);
  await page.getByTitle('书内 AI 对话', { exact: true }).click();
  await page.getByLabel('本书对话').selectOption('b1');
  await row('q14').waitFor();
  await checkGeometry('pdf');
  await verifyTurns('pdf');
  // The compact reader panel reserves room for the transcript. Verify its
  // actual scrollable editor, then check all six lines after expanding.
  await input.fill('较长的草稿\n'.repeat(9) + '最后一行');
  await paint();
  assert(await input.evaluate(el => el.scrollHeight > el.clientHeight && el.clientHeight > 40));
  await button('展开书内对话').click();
  await button('收起书内对话').waitFor();
  await paint();
  assert.equal(await input.inputValue(), '较长的草稿\n'.repeat(9) + '最后一行');
  await growth('pdf');
  assert.deepEqual(await font(), base);
  await page.goto(url + '/ai?session=a2');
  await row('a14').waitFor();
  await page.evaluate(() => {
    const fetch = window.fetch;
    window.fetch = async (resource, options) => {
      const path = new URL(resource instanceof Request ? resource.url : resource, location.href).pathname;
      if (path === '/api/ai/chat/stream') {
        const started = await (await fetch(resource, options)).json();
        const body = new ReadableStream({
          start(controller) {
            window.emit = (name, data) =>
              controller.enqueue(
                new TextEncoder().encode('event: ' + name + '\ndata: ' + JSON.stringify(data) + '\n\n'),
              );
            window.finish = () => controller.close();
            window.emit('started', { ...started, requestId: 'synthetic' });
            window.emit('delta', { text: '模拟回答' });
          },
        });
        return new Response(body, { status: 200, headers: { 'Content-Type': 'text/event-stream' } });
      }
      if (path === '/api/ai/chat/stop') {
        window.stopped = JSON.parse(options.body).requestId;
        return Response.json({ ok: true });
      }
      return fetch(resource, options);
    };
  });
  await input.fill('我要看早先的回答');
  const send = button('发送');
  // Compare both controls in their resting position, after the route has slid in.
  await page.evaluate(() => Promise.all(document.getAnimations()
    .filter((a) => a.animationName === 'anx-ai-appear')
    .map((a) => a.finished.catch(() => {}))));
  await paint();
  const sendBox = await send.boundingBox();
  const writing = page.waitForRequest(
    (req) => req.method() === 'POST' && req.url().endsWith('/api/ai/chat/stream') && req.postDataJSON().sessionId === 'a2',
  );
  await send.click();
  await writing;
  await page.waitForFunction(() => !!document.querySelector('.anx-composer-send[aria-label="停止"]'));
  save();
  const stop = button('停止');
  await page.waitForFunction(() => !!window.emit);
  await page.getByText('模拟回答', { exact: true }).waitFor();
  assert.equal(sent.length, 1);
  assert.deepEqual(await stop.boundingBox(), sendBox);
  await paint();
  const oldTail = await top('q14');
  await number(2);
  const before = await top('q2');
  await page.evaluate(() => window.emit('delta', { text: '新生成的一行。\n'.repeat(100) }));
  await paint();
  assert(Math.abs((await top('q2')) - before) < 2);
  await snap('conversation-stream-jump');
  await button('返回第 15 轮').click();
  await paint();
  assert(
    Math.abs((await top('q14')) - oldTail) < 2,
    'return must keep the original position even when the tail grows',
  );
  await number(2);
  await stop.click();
  await page.waitForFunction(() => window.stopped === 'synthetic');
  const session = sessions.find((item) => item.id === 'a2');
  const last = { id: 'saved-answer', role: 'assistant', content: '模拟回答', interruption: 'stopped' };
  session.messages.push(last);
  // A branched conversation can acquire its new active tip only after the
  // final GET, after the browser has already handled the stop event.
  session.activeTip = session.messages.length - 1;
  session.revision++;
  await page.evaluate(
    ({ revision, last }) => {
      window.emit('stopped', {
        messageId: last.id,
        revision,
        interruption: last.interruption,
        text: last.content,
      });
      window.finish();
    },
    { revision: session.revision, last },
  );
  await send.waitFor();
  await row('saved-answer').waitFor();
  await paint();
  assert(Math.abs((await top('q2')) - before) < 2);
  await latest();
  console.log(
    'PASS send and stop share a target, a streamed continuation and final replacement do not pull a jump back to the end',
  );
}
