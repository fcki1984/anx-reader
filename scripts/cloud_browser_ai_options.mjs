// CHECK_AI_OPTIONS=1 node scripts/cloud_browser_assistance.mjs
import assert from 'node:assert/strict';
import { once } from 'node:events';
import http from 'node:http';

export async function checkAiOptions({ page, tab, button, read, wait, snap, width }) {
  const calls = [];
  let answer = [];
  const key = crypto.randomUUID();
  const mock = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    calls.push({ body, route: req.url, expectedKey: req.headers.authorization === 'Bearer ' + key });
    if (answer.length) {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      for (const content of answer) {
        res.write('data: ' + JSON.stringify({ choices: [{ delta: { content } }] }) + '\n\n');
      }
      res.end('data: [DONE]\n\n');
    } else {
      res.setHeader('content-type', 'application/json; charset=utf-8');
      res.end(
        JSON.stringify(
          req.url.endsWith('/responses')
            ? {
                output: [
                  {
                    type: 'message',
                    content: [{ type: 'output_text', text: 'Sensitive upstream echo ' + key }],
                  },
                ],
              }
            : { choices: [{ message: { content: 'OK' } }] },
        ),
      );
    }
  });
  mock.listen(0, '127.0.0.1');
  await once(mock, 'listening');
  try {
    const baseUrl = 'http://127.0.0.1:' + mock.address().port + '/v1';
    const label = (name) => page.getByLabel(name, { exact: true });
    const config = () => read('services/config');
    await tab('设置');
    await button('AI 设置').click();
    await button('供应商配置中心').click();
    await button('新增供应商').click();
    await label('供应商名称').fill('模拟服务');
    await label('模型接口地址').fill(baseUrl);
    await label('首个模型 ID').fill('reader');
    await label('模型显示前缀').fill('task');
    assert.equal(await label('设为默认供应商').count(), 0);
    const temperature = label('温度');
    const output = label('输出上限（tokens）');
    const save = page.getByTestId('settings-save-ai-btn');
    assert.equal(await output.inputValue(), '');
    await temperature.fill('2.5');
    assert(await save.isDisabled());
    await temperature.fill('0.7');
    await output.fill('-1');
    assert(await save.isDisabled());
    await output.fill('2.5');
    assert(await save.isDisabled());
    await output.fill('1456');
    assert(await save.isEnabled());
    await page.getByLabel(/其他模型（每行一个）/).fill('quick');
    await page.getByText('按模型调整协议与上下文', { exact: true }).click();
    await label('quick 的协议').selectOption('responses');
    const test = button('测试模型 quick');
    const main = page.getByTestId('settings-test-ai-btn');
    assert(await test.isDisabled());
    await label('模型密钥').fill(key);
    const before = await config();
    page.once('dialog', (d) => d.dismiss());
    await test.click();
    assert.equal(calls.length, 0);
    let consent;
    page.once('dialog', (d) => {
      consent = d.message();
      return d.accept();
    });
    await test.click();
    await page.getByText(/AI 连通测试成功：task-quick/).waitFor();
    assert(consent.includes('quick') && consent.includes(baseUrl) && !consent.includes(key));
    assert(
      !(await page
        .locator('body')
        .innerText()
        .then((s) => s.includes(key))),
    );
    assert.equal(calls.length, 1);
    assert.equal(calls[0].route, '/v1/responses');
    assert.equal(calls[0].body.model, 'quick');
    assert.equal(calls[0].body.max_output_tokens, 24);
    assert(calls[0].expectedKey);
    assert.equal(await label('首个模型 ID').inputValue(), 'reader');
    assert.equal((await config()).revision, before.revision);
    assert.equal((await config()).ai.providers.length, 0);
    await test.scrollIntoViewIfNeeded();
    await snap('draft-model-test');
    page.once('dialog', (d) => d.accept());
    await main.click();
    await page.getByText(/AI 连通测试成功：task-reader/).waitFor();
    assert.equal(calls.length, 2);
    assert.equal(calls[1].route, '/v1/chat/completions');
    assert.equal(calls[1].body.model, 'reader');
    assert.equal(calls[1].body.max_tokens, 24);
    assert.equal((await config()).revision, before.revision);
    console.log(
      'PASS cancel, unsaved default and extra model use exact selected routes without save or key echo',
    );
    await page.getByTestId('settings-save-ai-btn').click();
    await wait(async () => !(await label('模型密钥').inputValue()));
    assert(!JSON.stringify(await config()).includes(key));
    assert.equal((await config()).ai.providers[0].maxTokens, 1456);
    assert.equal((await config()).ai.providers[0].temperature, 0.7);
    assert.equal((await config()).ai.providers[0].prefix, 'task');
    assert(await test.isEnabled());
    await label('quick 的协议').selectOption('gemini');
    assert(await test.isDisabled());
    assert(await main.isEnabled());
    await label('模型密钥').fill('disabled-draft');
    page.once('dialog', (d) => d.dismiss());
    await label('quick 的协议').selectOption('anthropic');
    assert.equal(await label('quick 的协议').inputValue(), 'gemini');
    assert.equal(await label('模型密钥').inputValue(), 'disabled-draft');
    page.once('dialog', (d) => d.accept());
    await label('quick 的协议').selectOption('anthropic');
    assert.equal(await label('模型密钥').inputValue(), '');
    assert(await test.isDisabled());
    await label('模型接口地址').fill(baseUrl + '/changed');
    assert(await main.isDisabled());
    assert(await test.isDisabled());
    assert.equal(calls.length, 2);
    await page.reload();
    assert.equal(await output.inputValue(), '1456');
    assert.equal(await temperature.inputValue(), '0.7');
    await output.scrollIntoViewIfNeeded();
    await snap('generation-settings');
    await button('返回AI 设置').click();
    await button('智能追问建议').click();
    const options = page.locator('label').filter({ hasText: '智能追问建议' }).locator('select');
    await options.selectOption('inline');
    assert(!(await page.getByLabel('追问推理强度').count()));
    await width(1180);
    await tab('AI 会话');
    const input = page.getByTestId('ai-chat-input');
    const send = async (q, chunks) => {
      answer = chunks;
      await input.fill(q);
      await page.getByTestId('ai-chat-send-btn').click();
      await page.getByText(chunks[0], { exact: true }).last().waitFor();
      await wait(async () => (await input.isEnabled()) && !(await input.inputValue()));
    };
    await send('试试同次建议', ['一次回答。', '<foll', 'owups>1. 还有什么？\n2. 下一步呢？</followups>']);
    await button('下一步呢？').waitFor();
    assert.equal(calls.length, 3);
    assert.equal(calls[2].body.max_tokens, 1456);
    assert.equal(calls[2].body.model, 'reader');
    assert.equal(await page.getByTestId('chat-model-select').locator('option:checked').innerText(), 'task-reader');
    assert.equal(calls[2].body.temperature, 0.7);
    console.log('PASS invalid settings block save, probes retain 24 tokens, saved temperature and output reach chat after reload');
    assert(JSON.stringify(calls[2].body).includes('<followups>'));
    assert(!JSON.stringify(await read('ai/sessions')).includes('下一步呢？'));
    assert(
      !(await page
        .locator('body')
        .innerText()
        .then((s) => s.includes('<follow'))),
    );
    await input.fill('自己的问题');
    await button('下一步呢？').click();
    assert((await input.inputValue()).includes('自己的问题'));
    assert((await input.inputValue()).includes('下一步呢？'));
    await snap('inline-suggestions');
    assert.equal(calls.length, 3);
    await send('如果不返回建议呢？', ['只有回答。']);
    await page.getByText('追问生成未完成，回答已保存。').waitFor();
    assert.equal(calls.length, 4);
    assert(!JSON.stringify(calls[3].body).includes('下一步呢？'));
    await tab('设置');
    await button('AI 设置').click();
    await button('智能追问建议').click();
    assert.equal(await options.inputValue(), 'inline');
    await options.selectOption('');
    await tab('AI 会话');
    await send('关闭追问', ['仅本次回答。']);
    assert.equal(calls.length, 5);
    assert(!JSON.stringify(calls[4].body).includes('<followups>'));
    assert.equal(await page.getByLabel('本轮追问').count(), 0);
    assert(calls.every((c) => c.expectedKey));
    await tab('设置');
    await button('AI 设置').click();
    await button('供应商配置中心').click();
    await output.fill('2048');
    await temperature.fill('0');
    await save.click();
    await wait(async () => (await config()).ai.providers[0].maxTokensExplicit === true);
    await output.fill('');
    await save.click();
    await wait(async () => (await config()).ai.providers[0].maxTokens == null);
    assert.equal((await config()).ai.providers[0].temperature, 0);
    assert.equal(calls.length, 5);
    console.log('PASS explicit 2048 distinguished from automatic, clearing it and saving zero temperature has no model traffic');
    console.log(
      'PASS changed destination or protocol disables saved key, inline SSE split tags, draft append, missing and off modes each use one call',
    );
  } finally {
    mock.closeAllConnections();
    mock.close();
  }
}
