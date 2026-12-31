// CHECK_SEARCH_RETRY=1 node scripts/cloud_browser_assistance.mjs
// A real browser and local hub, a loopback Responses fixture and a 429 search.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:http';

export async function checkSearchRetry({ page, read, api, headers, wait, snap, url }) {
  const posts = [], model = [], search = [], probes = [];
  const answer = '重查得到的模拟答复';
  const upstream = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    if (body.query === 'EPUB') {
      probes.push({ path: req.url, body, keyed: req.headers.authorization === 'Bearer fixture-only-search-key' });
      res.writeHead(req.url === '/search' ? 200 : 405, { 'content-type': 'application/json' });
      res.end(JSON.stringify(req.url === '/search'
        ? { results: [{ url: 'https://example.org/epub' }] }
        : { error: 'PRIVATE-UNFILTERED-RESPONSE' }));
      return;
    }
    if (req.url === '/search') {
      search.push(body);
      res.writeHead(search.length === 1 ? 429 : 200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(search.length === 1
        ? { error: 'PRIVATE-UNFILTERED-RESPONSE' }
        : { results: [{ url: 'https://example.org/source', title: '模拟公告', content: '合成公开片段' }] }));
      return;
    }
    model.push(body);
    const output = model.length === 1 ? [{
      type: 'function_call', name: 'search_web', arguments: JSON.stringify({ query: '渡口' }),
      call_id: 'lookup-1', id: 'tool-1', status: 'completed',
    }] : [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: answer }] }];
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    res.end('data: ' + JSON.stringify({
      type: 'response.completed', response: { status: 'completed', output },
    }) + '\n\n');
  });
  upstream.listen(0, '127.0.0.1');
  await once(upstream, 'listening');
  try {
    const base = 'http://127.0.0.1:' + upstream.address().port;
    await api('PUT', 'services/config', {
      ai: { activeProviderId: 'local', providers: [{
        id: 'local', name: '回环测试', model: 'reader', protocol: 'responses', baseUrl: base + '/v1',
      }] },
      search: { baseUrl: base, apiKey: 'fixture-only-search-key' },
    }, headers);
    const saved = await read('services/config');
    await page.goto(url + 'settings');
    const button = name => page.getByRole('button', { name, exact: true });
    await button('AI 设置').click();
    await button('联网搜索 · Tavily').click();
    const address = page.getByLabel('搜索接口地址', { exact: true });
    await page.getByText('将使用 ' + base + '/search', { exact: true }).waitFor();
    assert.equal(await address.inputValue(), base);
    const test = button('测试搜索服务');
    await test.click();
    await page.getByText(/已读取 1 条结果（已使用密钥）/).waitFor();
    await snap('tavily-origin');
    await address.fill(base + '/search');
    await test.click();
    await page.getByText(/已读取 1 条结果（已使用密钥）/).waitFor();
    await address.fill(base + '/wrong-path');
    await test.click();
    await page.getByText(/HTTP 405/).waitFor();
    await snap('tavily-path');
    assert.doesNotMatch(await page.locator('body').textContent(), /PRIVATE-UNFILTERED|fixture-only-search-key/);
    const fixed = { query: 'EPUB', max_results: 1 };
    assert.deepEqual(probes, [
      { path: '/search', body: fixed, keyed: true },
      { path: '/search', body: fixed, keyed: true },
      { path: '/wrong-path', body: fixed, keyed: false },
    ]);
    assert.deepEqual(await read('services/config'), saved);
    assert.equal(model.length, 0);
    console.log('PASS saved origin and /search send a single keyed probe each, 405 visible, no draft save or unrelated credentials');
    await address.fill(base);
    page.on('request', req => {
      if (req.url().endsWith('/api/ai/chat/stream')) posts.push(req.postDataJSON());
    });
    const details = async n => (await read('ai/turns?submissionId=' + posts[n].submissionId)).turns[0];
    await page.goto(url + 'ai');
    const net = page.locator('summary[aria-label="联网搜索"]');
    await net.click();
    await page.getByLabel(/允许联网搜索/).check();
    await net.click();
    await page.getByTestId('ai-chat-input').fill('请联网搜索渡口的最新消息');
    await page.getByTestId('ai-chat-send-btn').click();
    await wait(async () => posts.length === 1 && (await details(0))?.status === 'failed', 12000);
    const failure = await details(0);
    assert.equal(failure.error.code, 'search_429');
    assert.equal(failure.error.stage, 'search');
    assert.equal(failure.canRetryReadOnly, true);
    assert.equal(model.length, 1);
    assert.equal(search.length, 1);
    assert.equal(failure.session.messages.length, 1);
    await page.goto(url + 'settings');
    await page.goto(url + 'ai?session=' + posts[0].sessionId);
    const retry = page.getByRole('button', { name: '重新搜索', exact: true });
    await retry.waitFor();
    await page.getByText(/没查到可核实的最新消息/).first().waitFor();
    assert.doesNotMatch(await page.locator('body').textContent(), /PRIVATE-UNFILTERED|fixture-only-search-key/);
    assert.doesNotMatch(JSON.stringify(failure), /PRIVATE-UNFILTERED|fixture-only-search-key/);
    assert.equal(posts.length, 1);
    await snap('search-limited');
    console.log('PASS search 429 preserved after leaving and reopening, without exposing raw errors, keys or sending again');
    page.once('dialog', dialog => dialog.accept());
    await retry.click();
    await wait(async () => posts.length === 2 && (await details(1))?.status === 'done', 12000);
    const done = await details(1);
    assert.equal(posts[1].retryReadOnlyOf, posts[0].submissionId);
    assert.equal(posts[1].retryMessageId, failure.questionId);
    assert.equal(done.session.messages.length, 2);
    assert.equal(done.session.messages[1].content, answer);
    assert.equal(search.length, 2);
    assert.deepEqual(search[1], search[0]);
    assert.equal(model.length, 2);
    assert.equal(model[1].tools, undefined);
    assert.equal(model[1].prompt_cache_key, model[0].prompt_cache_key);
    assert.match(JSON.stringify(model[1].input), /合成公开片段/);
    assert.doesNotMatch(JSON.stringify(model[1]), /search_429|PRIVATE-UNFILTERED/);
    await page.reload();
    await page.getByText(answer, { exact: true }).waitFor();
    assert.equal(await retry.count(), 0);
    await snap('search-recovered');
    assert.equal(posts.length, 2);
    assert.equal(model.length, 2);
    console.log('PASS retry repeats only the same search once, one summary without tools, one answer after reload');
  } finally {
    upstream.closeAllConnections();
    upstream.close();
  }
}
