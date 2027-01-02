// CHECK_READING_TOOLS=1 node scripts/cloud_browser_assistance.mjs
// Synthetic library, isolated browser and loopback model supplied by the harness.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';

export async function checkReadingTools({
  page,
  tab,
  button,
  read,
  api,
  headers,
  address,
  wait,
  snap,
  width,
  url,
  freshReader,
}) {
  const calls = [];
  let scenario = 'trial',
    skillId,
    other;
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    calls.push(body);
    if (body.model === 'locator') {
      res.setHeader('content-type', 'text/event-stream');
      res.end('data: ' + JSON.stringify({
        choices: [{ delta: { content: '{"select":[1]}' } }],
      }) + '\n\ndata: [DONE]\n\n');
      return;
    }
    const steps = body.messages.filter((m) => m.role === 'tool').length;
    const message = { role: 'assistant', content: '完成模拟操作·' + scenario };
    const invoke = (name, args) => {
      message.content = null;
      message.tool_calls = [
        { type: 'function', id: 'step-' + calls.length, function: { name, arguments: JSON.stringify(args) } },
      ];
    };
    if (!steps && scenario === 'custom') invoke('load_reading_skill', { skill: skillId });
    if (!steps && scenario === 'built-in') invoke('load_reading_skill', { skill: 'argument' });
    if (!steps && scenario === 'calculation') invoke('calculator', { expression: '83*7' });
    if (!steps && ['other', 'other-unindexed', 'other-in-book'].includes(scenario))
      invoke('search_book', { query: '山中鸟鸣', bookKey: other });
    if (!steps && scenario === 'pdf-in-book') invoke('search_book', { query: 'needle', bookKey: other });
    if (!steps && scenario === 'proposal')
      invoke('companion_catalog', {
        kind: 'skill',
        action: 'edit',
        name: '核对原文',
        instructions: '复核提议的指令。',
      });
    res.setHeader('content-type', 'application/json; charset=utf-8');
    res.end(JSON.stringify({ choices: [{ message }] }));
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const baseUrl = 'http://127.0.0.1:' + server.address().port + '/v1';
    await api(
      'PUT',
      'services/config',
      {
        ...(process.env.CHECK_TOOL_REVOKE && { search: { baseUrl: baseUrl + '/search', apiKey: 'fixture-only' } }),
        ai: {
          activeProviderId: 'test',
          providers: [
            {
              id: 'test',
              name: '本地模拟',
              model: 'reader',
              models: ['reader', 'locator'],
              protocol: 'openai',
              baseUrl,
            },
          ],
        },
      },
      headers,
    );
    const imported = await fetch(address + '/api/books/import', {
      method: 'POST',
      headers: { ...headers, 'x-filename': 'reader.txt' },
      body: '第一章 启程\n春天的原野上。\n山中鸟鸣。',
    });
    assert.equal(imported.status, 201);
    other = (await imported.json()).bookKey;
    await api('POST', 'search/reindex', {}, headers);
    assert.equal((await read('search/status')).indexedBooks, 1);
    await tab('设置');
    await button('AI 设置').click();
    await button('技能管理').click();
    await page.getByText('内置技能 · 8', { exact: true }).waitFor();
    await page.getByText('试用技能', { exact: true }).waitFor();
    assert.equal(calls.length, 0);
    await button('返回AI 设置').click();
    await button('工具默认权限').click();
    console.log('PASS AI settings opens the skills editor and restores its menu without calling a model');
    await page.getByText('时间与计算器', { exact: true }).click();
    await page.getByLabel('计算器默认权限').selectOption('on');
    await page.getByLabel('当前时间默认权限').selectOption('off');
    await snap('tool-settings');
    await tab('AI 会话');
    const ai = page.getByTestId('ai-chat-input');
    const tools = page.locator('summary[aria-label^="工具"]').first();
    const enabled = page.getByLabel('在当前云库启用技能 核对原文');
    const editor = page.getByPlaceholder('详细指令…');
    await tab('设置');
    await button('AI 设置').click();
    await button('技能管理').click();
    await page.getByPlaceholder('名称 / 标题').fill('核对原文');
    await editor.fill('只按样例检查论点。');
    await page.getByText('试用技能', { exact: true }).click();
    await page.getByLabel('试用样例').fill('合成的试用材料');
    await button('发送样例试用').click();
    await page.getByText('完成模拟操作·trial', { exact: true }).waitFor();
    assert.equal(calls.length, 1);
    assert.equal(calls[0].tools, undefined);
    assert.equal(calls[0].messages.length, 2);
    assert.deepEqual(JSON.parse(calls[0].messages[1].content), {
      body: '只按样例检查论点。',
      request: '合成的试用材料',
    });
    assert.equal((await read('ai/sessions')).sessions.length, 0);
    assert.equal((await read('reading-data/skills')).items.length, 0);
    await snap('isolated-trial');
    await button('保存条目').click();
    await enabled.waitFor();
    assert(!(await enabled.isChecked()));
    await enabled.check();
    const edit = page
      .locator('section[aria-label=技能管理]')
      .filter({ has: enabled })
      .getByRole('button', { name: '编辑', exact: true });
    await edit.click();
    await editor.fill('一次只给出一条证据。');
    await button('保存修改').click();
    await page.getByText('内容已更新，核对后可重新启用。').waitFor();
    assert(!(await enabled.isChecked()));
    await edit.click();
    await button('恢复上一版到草稿').click();
    assert.equal(await editor.inputValue(), '只按样例检查论点。');
    const row = (await read('reading-data/skills')).items[0];
    assert.equal(row.data.body, '一次只给出一条证据。');
    skillId = row.id;
    await button('取消编辑').click();
    await enabled.check();
    await tab('AI 会话');
    assert.equal(calls.length, 1);
    console.log(
      'PASS 390px isolated sample trial, save, revision invalidates trust, restore into draft without write, re-enable',
    );
    await width(1180);
    const send = async (label, text) => {
      scenario = label;
      const before = calls.length;
      await ai.fill(text);
      await page.getByTestId('ai-chat-send-btn').click();
      await page
        .getByText('完成模拟操作·' + scenario, { exact: true })
        .last()
        .waitFor();
      await wait(async () => (await ai.isEnabled()) && !(await ai.inputValue()));
      return calls.slice(before);
    };
    const names = (request) => (request.tools ?? []).map((t) => t.function.name);
    await tools.click();
    await page.getByText('时间与计算器', { exact: true }).click();
    assert(await page.getByLabel('当前时间', { exact: true }).isDisabled());
    const calculator = page.getByLabel('计算器', { exact: true });
    assert(await calculator.isChecked());
    await calculator.uncheck();
    await page.locator('summary[aria-label="对话参数"]').click();
    await page.getByLabel('允许按需调用阅读技能').check();
    await page.locator('summary').filter({ hasText: '可用技能' }).click();
    await page.getByText('一次只给出一条证据。', { exact: true }).waitFor();
    for (const name of [
      '检视阅读',
      '结构分析',
      '术语辨析',
      '论证还原',
      '理解核对',
      '批判阅读',
      '文学细读',
      '主题阅读',
    ])
      await page.getByRole('checkbox', { name: new RegExp(name) }).uncheck();
    await snap('selected-skill');
    await page.locator('summary[aria-label="对话参数"]').click();
    const custom = await send('custom', '用核对原文的方法。');
    assert.deepEqual(names(custom[0]), ['load_reading_skill']);
    assert.deepEqual(custom[0].tools[0].function.parameters.properties.skill.enum, [skillId]);
    assert(!JSON.stringify(custom[0]).includes('一次只给出一条证据。'));
    assert(JSON.stringify(custom[1]).includes('一次只给出一条证据。'));
    const history = (await read('ai/sessions')).sessions[0].messages;
    assert(!JSON.stringify(history).includes('一次只给出一条证据。'));
    assert.equal(history.at(-1).toolSteps[0].skillName, '核对原文');
    await page.locator('[data-chat-role=assistant]:has([data-chat-answer]) .anx-step > summary').last().click();
    await page.getByText('核对原文', { exact: true }).last().waitFor();
    await snap('skill-receipt');
    console.log(
      'PASS narrowed custom-only schema, no instructions before actual load, real receipt survives save, method body absent',
    );
    if (process.env.CHECK_TOOL_REVOKE) {
      await tools.click();
      assert(await page.getByLabel('允许按需调用阅读技能').isChecked(), 'first turn keeps the conversation grant');
    }
    await page.reload();
    await ai.waitFor();
    await tools.click();
    await page.getByText('时间与计算器', { exact: true }).click();
    assert(!(await calculator.isChecked()));
    assert(await page.getByLabel('允许按需调用阅读技能').isChecked());
    page.once('dialog', (d) => d.accept());
    await button('恢复跟随云库设置').click();
    assert(await calculator.isChecked());
    await tools.click();
    const status = await send('status', '你有哪些可用工具？');
    assert.equal(status.length, 1, 'a status answer needs no tool continuation');
    assert.deepEqual(names(status[0]), ['calculator']);
    assert(!JSON.stringify(status[0]).includes('current_time'));
    const calculation = await send('calculation', '请帮忙计算 83 乘 7');
    assert.equal(calculation.length, 2);
    for (const request of calculation) assert.deepEqual(request.tools, status[0].tools);
    assert(calculation[1].messages.some(m => m.role === 'tool' && m.content.includes('581')));
    console.log(
      'PASS session grants persist, library defaults restore, the authorized tool list stays stable through calculation',
    );
    await tools.click();
    await page.getByLabel('本对话使用工具与技能').uncheck();
    await tools.click();
    assert.deepEqual(names((await send('disabled', '帮我计算 2+2'))[0]), []);
    await tools.click();
    await page.getByLabel('本对话使用工具与技能').check();
    await page.getByLabel('书内搜索', { exact: true }).check();
    await tools.click();
    await page.locator('.anx-chat-add > summary').click();
    await button('选书').click();
    const picker = page.getByRole('dialog', { name: '选书', exact: true });
    await picker.getByRole('checkbox', { name: /reader/ }).check();
    await picker.getByRole('button', { name: '确认 · 1' }).click();
    await button('移除《reader》').waitFor();
    const extra = await send('other', '查另一本书里写到了什么鸟');
    assert(names(extra[0]).includes('search_book'));
    assert(!names(extra[0]).includes('search_notes'));
    const evidence = extra[1].messages.find((m) => m.role === 'tool');
    assert(evidence?.content.includes('山中鸟鸣'), evidence?.content);
    assert.equal(await button('移除《reader》').count(), 0);
    assert(await page.getByLabel('书内搜索', { exact: true }).isChecked());
    const after = await send('expired', '继续聊');
    assert(!names(after[0]).includes('search_book'));
    console.log(
      'PASS stop all, explicit additional book passage only, exact text returned, grant gone on next send',
    );
    await tools.click();
    await page.getByText('角色、技能与记忆', { exact: true }).click();
    await page.getByLabel('编辑自定义角色或技能', { exact: true }).check();
    await tools.click();
    const change = await send('proposal', '请编辑技能核对原文。');
    assert(names(change[0]).includes('companion_catalog'));
    assert(!JSON.stringify(change[1]).includes('一次只给出一条证据。'));
    await page.locator('summary').filter({ hasText: '待确认的修改' }).last().click();
    const confirm = button('确认应用');
    assert(await confirm.isDisabled());
    await button('核对原内容').click();
    await page.getByText('一次只给出一条证据。', { exact: true }).waitFor();
    assert.equal((await read('reading-data/skills')).items[0].data.body, '一次只给出一条证据。');
    await snap('review-change');
    await confirm.click();
    await wait(async () => (await read('reading-data/skills')).items[0].data.body === '复核提议的指令。');
    await tab('设置');
    await button('AI 设置').click();
    await button('技能管理').click();
    await enabled.waitFor();
    assert(!(await enabled.isChecked()));
    console.log(
      'PASS custom edit preview requires original, single confirmation writes, changed revision disabled again',
    );
    await page.goto(url + 'read/' + encodeURIComponent(other));
    await wait(() =>
      page.evaluate(() =>
        document
          .querySelector('iframe')
          ?.contentWindow.reader?.view?.renderer?.getContents()?.[0]
          ?.doc?.body?.innerText.includes('春天'),
      ),
    );
    await page.getByTitle('书内 AI 对话', { exact: true }).click();
    const inside = page.getByTestId('inbook-ai-input');
    await wait(async () => await inside.isEnabled());
    await page.locator('summary[aria-label="对话参数"]').click();
    await page.getByLabel('允许按需调用阅读技能').check();
    await page.getByTestId('inbook-ai-scope-whole_book').click();
    await page.locator('summary[aria-label="对话参数"]').click();
    scenario = 'built-in';
    const before = calls.length;
    await inside.fill('帮我还原作者的论证。');
    await page.getByTestId('inbook-ai-send-btn').click();
    await page.getByText('完成模拟操作·built-in', { exact: true }).last().waitFor();
    const builtin = calls[before].tools.find((t) => t.function.name === 'load_reading_skill');
    assert.equal(builtin.function.parameters.properties.skill.enum.length, 8);
    assert(!JSON.stringify(calls[before]).includes('复核提议的指令。'));
    assert(JSON.stringify(calls[before + 1]).includes('Self-check:'));
    await page.locator('[data-chat-role=assistant]:has([data-chat-answer]) .anx-step > summary').last().click();
    await page.getByText('论证还原', { exact: true }).last().waitFor();
    await snap('inbook-argument');
    const bound = (await read('ai/sessions')).sessions.find((s) => s.bookKey === other);
    await page.goto(url + 'ai?session=' + encodeURIComponent(bound.id));
    await ai.waitFor();
    await tools.click();
    assert(await page.getByLabel('允许按需调用阅读技能').isChecked());
    console.log(
      'PASS in-book actual argument skill dispatch, saved conversation setting restored on global route',
    );
    if (process.env.CHECK_TOOL_REVOKE) {
      const { checkRevocation } = await import('./cloud_browser_tool_revocation.mjs');
      await checkRevocation({ page, bound, ai, send, read, calls, wait, snap, freshReader });
      return;
    }
    const { checkBookCitations } = await import('./cloud_browser_book_citations.mjs');
    await checkBookCitations({
      page, width, address, headers, url, read, api, wait, snap, calls,
      ask: (label, key) => { scenario = label; other = key; },
    });
  } finally {
    server.closeAllConnections();
    server.close();
  }
}
