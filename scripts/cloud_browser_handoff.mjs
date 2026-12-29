// Called only by cloud_browser_isolation.mjs against the loopback test library
// made by cloud_sync_test.dart. Exercise Foliate in Chromium between native peers.
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

export async function handoff(a, waitFor, screenshot, network) {
  const key = JSON.stringify(process.env.ANX_SYNTHETIC_BOOK);
  const api = (expr) =>
    a.run(`import('/src/api/client.ts').then(async ({api,outbox,libraryUrl}) => ${expr})`);
  const button = (text, selector = 'button') =>
    a.run(
      `Array.from(document.querySelectorAll('${selector}')).find(el=>el.textContent.includes('${text}'))?.click()`,
    );
  const visible = (text) =>
    a.run(`Array.from(document.querySelector('iframe')?.contentWindow.reader?.view?.renderer?.getContents() || [])
    .some(c => c.doc.body.innerText.includes('${text}'))`);
  const enter = (text) =>
    a.run(`(() => {
    const input=document.querySelector('form textarea');
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(input,${JSON.stringify(text)});
    input.dispatchEvent(new Event('input',{bubbles:true}));
  })()`);
  const select = async (action = '写想法') => {
    // Use a real DOM range and CFI. Inject the WebView callback rather than
    // trying to emulate an Android long press in a desktop browser.
    await a.run(`(() => {
      const w=document.querySelector('iframe').contentWindow;
      const view=w.reader.view;
      const {doc,index}=view.renderer.getContents().find(c=>c.doc.body.innerText.includes('网页新想法'));
      const r=doc.createRange();
      r.selectNodeContents(doc.querySelector('p'));
      w.flutter_inappwebview.callHandler('onSelectionEnd',{text:r.toString(),cfi:view.getCFI(index,r),left:0.15,bottom:0.42});
    })()`);
    await waitFor(async () => (await a.text()).includes('写想法'));
    if (action === 'highlight') {
      await button('更多');
      await button('标记样式');
      await a.run(`document.querySelector('[title^="高亮 ·"]').click()`);
      return;
    }
    await button(action);
    await waitFor(() => a.run('!!document.querySelector("form textarea")'));
  };
  await waitFor(async () => (await a.text()).includes('合成行记'));
  const assets = await api(`(async()=>{
    const bytes=async p=>await (await fetch(libraryUrl(p))).arrayBuffer();
    const font=await new FontFace('sample',await bytes('/api/assets/font/书体.otf')).load();
    const image=await createImageBitmap(new Blob([await bytes('/api/assets/bgimg/纸.jpg')]));
    return font.status==='loaded'&&image.width>0&&image.height>0;
  })()`);
  assert(assets);
  assert.equal((await api(`api.getBook(${key})`)).readingPercentage, 0.42);
  await api(
    "api.upsertReadingData('replacements','demo',{find:'甲',replacement:'修改甲',book:null,translation:true,regex:false})",
  );
  await api(
    "api.upsertReadingData('replacements','source',{find:'网页',replacement:'Web网页',book:null,translation:false,regex:false})",
  );
  await button('合成行记');
  await waitFor(() => visible('手机已读到这里'));
  await waitFor(() =>
    a.run(`document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()
    .some(c => c.doc.querySelector('p')?.getBoundingClientRect().width > innerWidth * .65)`),
  );
  await screenshot(a, 'cloud-resume');
  await a.run(`document.querySelector('[title="排版与主题"]').click()`);
  await waitFor(() => a.run(`!!document.querySelector('aside select option[value="书体.otf"]')`));
  await a.run(`(() => {
    const sel=document.querySelector('aside select option[value="书体.otf"]').parentElement;
    sel.value='书体.otf'; sel.dispatchEvent(new Event('change',{bubbles:true}));
  })()`);
  await waitFor(() =>
    a.run(`document.querySelector('iframe').contentWindow.reader.view.renderer.getContents()
    .some(c => Array.from(c.doc.fonts).some(f => f.family.includes('书体') && f.status==='loaded'))`),
  );
  await a.run(`document.querySelector('[title="排版与主题"]').click()`);
  console.log('PASS narrow single column, synced font loaded by the actual reader style control');
  console.log('PASS decoded synced font and paper, resumed at the phone chapter in Foliate');
  await a.run(`document.querySelector('[title="目录与书签"]').click()`);
  await waitFor(() => a.run(`document.querySelector('aside')?.innerText.includes('归来')`));
  await button('归来', 'aside button');
  await waitFor(() => visible('网页新想法'));
  await select();
  network.hold = true;
  const offline = (flag) =>
    a.send('Network.emulateNetworkConditions', {
      offline: flag,
      latency: 0,
      downloadThroughput: -1,
      uploadThroughput: -1,
    });
  await a.run(`(() => {
    window.syncNotices = [];
    window.addEventListener('anx:notice', (event) => {
      if (event.detail.label === '查看详情') window.syncNotices.push(event.detail.message);
    });
  })()`);
  await offline(true);
  await waitFor(() => a.run('!navigator.onLine'));
  await enter('网页离线想法');
  await a.run(`document.querySelector('[aria-label="发送想法"]').click()`);
  await waitFor(() => api(`outbox.pending().some(r=>r.kind==='notes')`));
  await enter('保留我的草稿');
  // A new CDP target may still be behind Chrome's startup tab. The reader
  // counts only a visible, focused visit, measured on the browser's clock.
  await a.send('Page.bringToFront');
  await a.send('Emulation.setFocusEmulationEnabled', { enabled: true });
  let started;
  await waitFor(async () => {
    const now = await a.run('!document.hidden && document.hasFocus() ? performance.now() : null');
    if (now === null) started = undefined;
    else started ??= now;
    return now !== null && now - started >= 5400;
  });
  await a.run('window.dispatchEvent(new Event("pagehide"))');
  const pending = await api('outbox.pending()');
  assert.deepEqual(new Set(pending.map((r) => r.kind)), new Set(['notes', 'progress', 'reading-time']));
  const seconds = pending
    .filter((r) => r.kind === 'reading-time')
    .reduce((n, r) => n + r.body.deltaSeconds, 0);
  assert(seconds >= 5);
  console.log('PASS offline foreground reading saved', seconds, 'seconds before reload');
  assert.doesNotMatch(await a.text(), /待同步|正在重新连接云端|查看详情|云端位置已更新/);
  assert.deepEqual(await a.run('window.syncNotices'), []);
  assert.equal(
    await a.run(
      `document.querySelectorAll('[aria-label="待同步修改"],dialog[aria-label="同步详情"]').length`,
    ),
    0,
  );
  assert.equal(await a.run('document.querySelector("form textarea").value'), '保留我的草稿');
  await screenshot(a, 'cloud-pending');
  await a.run(`document.querySelector('[aria-label="关闭想法面板"]').click()`);
  await a.run(`document.querySelector('[aria-label="返回书架"]').click()`);
  await waitFor(() => a.run(`!!document.querySelector('.anx-home [data-reading-alert="warning"]')`));
  await waitFor(() => a.run(`document.querySelector('[role="status"]')?.innerText.includes('查看详情')`));
  assert.doesNotMatch(await a.text(), /条待同步/);
  await screenshot(a, 'cloud-offline-shelf');
  const point = await a.run(`(() => {
    const alert = document.querySelector('.anx-home [data-reading-alert="warning"]');
    const notice = document.querySelector('[aria-label="关闭通知"]')?.closest('[role="status"]');
    if (!notice?.innerText.includes('查看详情')) return null;
    const banner = notice.getBoundingClientRect();
    for (const button of document.querySelectorAll('.anx-shelf-header button')) {
      const bounds = button.getBoundingClientRect();
      if (bounds.bottom > banner.top && bounds.top < banner.bottom &&
          bounds.right > banner.left && bounds.left < banner.right) return null;
    }
    const rect = alert.getBoundingClientRect();
    const x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
    return alert.contains(document.elementFromPoint(x, y)) ? {x, y} : null;
  })()`);
  assert(point, 'the shelf alert must be visible and clickable');
  for (const type of ['mousePressed', 'mouseReleased']) {
    await a.send('Input.dispatchMouseEvent', { type, ...point, button: 'left', clickCount: 1 });
  }
  const detail = `document.querySelector('dialog[open][aria-label="同步详情"]')?.innerText`;
  await waitFor(() => a.run(`${detail}?.includes("${pending.length} 条待同步")`));
  const queued = await a.run(detail);
  for (const label of ['网页离线想法', '进度', '时长']) assert(queued.includes(label));
  await screenshot(a, 'cloud-queue');
  assert.deepEqual(await a.run('window.syncNotices'), ['正在重新连接云端']);
  await a.run(`document.querySelector('[aria-label="关闭同步详情"]').click()`);
  console.log('PASS offline reader stays clear, closing the book exposes the queue via the shelf alert');
  await offline(false);
  await button('合成行记');
  await waitFor(() => visible('网页新想法'));
  // Page.reload can acknowledge before the old reader iframe is detached.
  const previous = await a.run('performance.timeOrigin');
  await a.send('Page.reload', { ignoreCache: true });
  await waitFor(async () => (await a.run('performance.timeOrigin')) > previous);
  await waitFor(() => visible('网页新想法'));
  await select();
  assert.equal(await a.run('document.querySelector("form textarea").value'), '保留我的草稿');
  console.log(
    'PASS browser reload while writes unavailable, pending location, time, thought and composer draft retained',
  );
  network.hold = false;
  network.lose = true;
  await a.run('window.dispatchEvent(new Event("online"))');
  await waitFor(() => network.lost);
  await waitFor(() => api(`api.listBookNotes(${key}).then(x=>x.notes.length===1)`));
  await api('outbox.flush()');
  await waitFor(() => api('outbox.pending().length===0'));
  assert.doesNotMatch(await a.text(), /待同步|正在重新连接云端|查看详情|云端位置已更新/);
  assert.equal((await api(`api.listBookNotes(${key})`)).notes.length, 1);
  assert.equal((await api(`api.getBook(${key})`)).totalReadingSeconds, seconds);
  await enter('网页第二条想法');
  await a.run(`document.querySelector('[aria-label="发送想法"]').click()`);
  await waitFor(async () => (await a.text()).includes('网页第二条想法'));
  await waitFor(() => api('outbox.pending().length===0'));
  await delay(550);
  await screenshot(a, 'cloud-sent');
  await a.run('document.querySelector(\'[aria-label="关闭想法面板"]\').click()');
  const badge = `document.querySelector('iframe').contentWindow.reader.view.shadowRoot.querySelector('#anx-thoughts button[aria-label="想法 2"]')`;
  await delay(800);
  await screenshot(a, 'cloud-badge');
  await waitFor(() => a.run('!!' + badge));
  await a.run(badge + '.click()');
  await waitFor(() => a.run(`!!document.querySelector('aside [title="删除"]')`));
  await a.run(`document.querySelector('aside [title="删除"]').click()`);
  await waitFor(async () => (await a.text()).includes('撤销 ('));
  await button('撤销 (');
  await waitFor(() => api(`outbox.pending().every(x=>x.kind!=='delete')`));
  await waitFor(() => a.run(`document.querySelectorAll('aside [title="删除"]').length===2`));
  console.log(
    'PASS real Foliate thought badge reopened two thoughts, undo restored both before transmission',
  );
  await a.run(`document.querySelector('[aria-label="邀请 AI 讨论"]').click()`);
  await waitFor(() => a.run("document.querySelector('form textarea').value==='@AI '"));
  await enter('@AI 解释这一段');
  await a.run(`document.querySelector('[aria-label="发送想法"]').click()`);
  await waitFor(() => a.run(`document.querySelector('aside strong')?.textContent==='楼内回复'`));
  assert(!(await a.text()).includes('PRIVATE_STEP'));
  const all = (await api(`api.listBookNotes(${key})`)).notes;
  const answer = all.find((n) => n.isAiThought);
  assert.equal(answer.readerNote, '**楼内回复**');
  assert.equal(answer.replyTo, all.find((n) => n.readerNote === '@AI 解释这一段').thoughtId);
  await screenshot(a, 'cloud-ai-reply');
  console.log(
    'PASS explicit @AI renders Markdown under the right post, includes neighboring floors and hides reasoning',
  );
  await a.run(`document.querySelector('[aria-label="关闭想法面板"]').click()`);
  await select('highlight');
  await waitFor(async () =>
    (await api(`api.listBookNotes(${key})`)).notes.some((n) => n.type === 'highlight'),
  );
  const painted = `(()=>{const v=document.querySelector('iframe').contentWindow.reader.view;
      const {doc,overlayer}=v.renderer.getContents().find(c=>c.doc.body.innerText.includes('网页新想法'));
      const r=doc.createRange(); r.selectNodeContents(doc.querySelector('p'));
      const rect=r.getClientRects()[0];
      if(!rect)return false;
      const x=rect.left+3,y=rect.top+rect.height/2;
      if(!overlayer.hitTest({x,y})[0])return false;
      doc.querySelector('p').dispatchEvent(new doc.defaultView.MouseEvent('click',{bubbles:true,clientX:x,clientY:y}));
      return true;})()`;
  await waitFor(() => a.run(painted));
  await waitFor(() => a.run(`!!document.querySelector('aside strong')`));
  assert.equal(await a.run("document.querySelector('aside strong').textContent"), '楼内回复');
  await a.run(`document.querySelector('[aria-label="关闭想法面板"]').click()`);
  console.log(
    'PASS Foliate highlight hit-test and nested annotation click reopen discussion without duplication',
  );
  await select('问 AI');
  await waitFor(() => a.run('document.querySelector(\'[aria-label="本书对话"]\')?.disabled===false'));
  await a.run(
    `(()=>{const s=document.querySelector('[aria-label="本书对话"]');s.value='';s.dispatchEvent(new Event('change',{bubbles:true}));})()`,
  );
  // Changing sessions intentionally clears the previous selection. Select
  // the passage again in the new chat before asking for a citation.
  await a.run(`document.querySelector('[aria-label="关闭书内 AI 对话"]').click()`);
  await waitFor(() => a.run(`!document.querySelector('[aria-label="本书对话"]')`));
  await select('问 AI');
  await waitFor(() =>
    a.run(`document.querySelector('[aria-label="本书对话"]')?.value === '' &&
      document.querySelector('[data-testid="inbook-ai-input"]')?.placeholder.includes('这段话')`),
  );
  const size = await api(
    "api.listAiSessions({archived:true}).then(async ({sessions})=>{const chat=sessions.find(s=>s.id==='sample-chat');const img=chat.messages.flatMap(m=>m.images??[])[0];if(!img)return null;const res=await fetch(libraryUrl('/api/ai/attachment?'+new URLSearchParams(img)));if(!res.ok)return res.status;const bm=await createImageBitmap(await res.blob());return [bm.width,bm.height]})",
  );
  assert.ok(Array.isArray(size) && size.every((v) => v > 0), 'shared cloud attachment must decode');
  console.log('PASS authenticated shared image decoded in Chromium');
  await enter('为什么归来？');
  await a.run(`document.querySelector('[data-testid="inbook-ai-send-btn"]').click()`);
  await waitFor(() => a.run(`!!document.querySelector('[data-testid="inbook-ai-citation-1"]')`));
  const position = () => api(`api.getBook(${key}).then(b=>b.lastReadPosition)`);
  const original = await position();
  await a.run(`document.querySelector('[data-testid="inbook-ai-citation-1"]').click()`);
  await waitFor(() =>
    a.run(`document.querySelector('dialog[open]')?.innerText.includes('网页新想法的原文。')`),
  );
  await screenshot(a, 'cloud-citation');
  await button('关闭', 'dialog button');
  await waitFor(() => a.run(`!document.querySelector('dialog')`));
  await delay(1100);
  assert.equal(await position(), original);
  assert(await visible('网页新想法'));
  const invoke = async (name, ...args) => {
    // CDP cannot resolve a promise from a detached reader frame. Bound the
    // wait on the driver, outside the page's own 35-second bridge timeout.
    let timer;
    try {
      return await Promise.race([
        a.run(
          `document.querySelector('iframe').contentWindow.flutter_inappwebview.callHandler(${JSON.stringify(name)},...${JSON.stringify(args)})`,
        ),
        new Promise((_, reject) => {
          timer = setTimeout(() => reject(Error('Reader bridge timed out: ' + name)), 40_000);
        }),
      ]);
    } finally {
      clearTimeout(timer);
    }
  };
  // An idle frame may not authorize a model. Select the narrow tap-to-translate
  // mode first, so only our two explicit sentences reach the local fixture.
  assert.equal(await invoke('translateText', 'Alpha. Beta.', ['Alpha.', 'Beta.']), null);
  await a.run(`document.querySelector('[data-testid="epub-translate-btn"]').click()`);
  await waitFor(() => a.run(`document.querySelector('[data-testid="epub-translate-mode-parallel"]')?.disabled === false`));
  await a.run(`document.querySelector('[data-testid="epub-translate-mode-parallel"]').click()`);
  await waitFor(() => a.run(`document.querySelector('iframe').contentWindow.reader.view.getTranslationMode() === 'parallel'`));
  assert.deepEqual(await invoke('translateText', 'Alpha. Beta.', ['Alpha.', 'Beta.']), ['甲。', '乙。']);
  assert.deepEqual(await invoke('translateParallel', ['Alpha.', 'Beta.']), ['甲。', '乙。']);
  assert.deepEqual(await invoke('replaceChapterText', ['😀网页']), []);
  await a.run(
    "import('/src/reader/ruleSelection.ts').then(m=>{m.enableRule('demo',true);m.enableRule('source',true)})",
  );
  // Changing an original-text rule replaces the frame. Check the actual
  // passage and restored translation mode before calling the new bridge.
  await waitFor(() => visible('Web网页新想法的原文。'));
  await waitFor(() => a.run(`document.querySelector('iframe').contentWindow.reader.view.getTranslationMode() === 'parallel'`));
  assert.deepEqual(await invoke('translateParallel', ['Alpha.', 'Beta.']), ['修改甲。', '乙。']);
  assert.deepEqual(await invoke('replaceChapterText', ['😀网页']), [[0, '😀Web网页', [[2, 4, 2, 7]]]]);
  console.log(
    'PASS opted-in source and translation rules use original UTF-16 offsets and cached translation',
  );
  console.log('PASS real frame forwards two sentences, parallel request reuses both cached segments');
  console.log(
    'PASS browser selected passage saved with question, citation opens and closes without moving progress',
  );
  console.log('PASS lost note acknowledgement replayed once, discussion visible and reading time delivered');
}
