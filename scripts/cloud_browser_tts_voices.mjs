// Run from the repository root. Speech, preferences and API responses stay in this temporary profile.
import assert from 'node:assert/strict';
import { mkdtemp, rm, mkdir, readFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createServer } from '../web_client/node_modules/vite/dist/node/index.js';

const { chromium, webkit } = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = await mkdtemp(join(tmpdir(), 'anx-voices-'));
const out = process.env.EVIDENCE || root;
await mkdir(out, { recursive: true });
const wk = process.env.ENGINE === 'webkit';
const testFailure = process.env.SPEECH_TEST_FAILURE === '1';
const dev = await createServer({
  root: resolve('web_client'),
  cacheDir: join(root, 'vite'),
  logLevel: 'error',
  optimizeDeps: {
    entries: ['src/components/SpeechSettings.tsx', 'src/reader/EpubSelectionMenu.tsx', 'src/reader/PdfSelectionMenu.tsx'],
    include: ['react-dom/client'],
  },
  server: { host: '127.0.0.1', port: 0, watch: null, hmr: false, ws: false },
  plugins: [
    {
      name: 'synthetic-voices',
      configureServer(server) {
        server.middlewares.use(async (req, res, next) => {
          if (req.url === '/test-font' && process.env.FONT) {
            res.setHeader('content-type', 'font/ttf');
            res.end(await readFile(process.env.FONT));
            return;
          }
          if (req.url !== '/voices') return next();
          res.setHeader('content-type', 'text/html');
          res.end(
            await server.transformIndexHtml(
              '/voices',
              `<!doctype html>
<html><head><meta name="viewport" content="width=device-width, initial-scale=1">
${process.env.FONT ? '<style>@font-face{font-family:Fixture;src:url(/test-font);unicode-range:U+3000-9FFF,U+FF00-FFEF}body *{font-family:Fixture,sans-serif!important}</style>' : ''}
</head><body><main id="root" class="anx-settings p-2"></main>
<script type="module">
import {createRoot} from 'react-dom/client';
import {createElement as h} from 'react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { SpeechSettings } from '/src/components/SpeechSettings.tsx';
import { TtsControlBar } from '/src/reader/TtsControlBar.tsx';
import { PdfTtsControl } from '/src/reader/PdfTtsControl.tsx';
import { EpubSelectionMenu } from '/src/reader/EpubSelectionMenu.tsx';
import { PdfSelectionMenu } from '/src/reader/PdfSelectionMenu.tsx';
import { encodePdfSelectionAnchor } from '/src/reader/locators.ts';
import '/src/index.css';
const root=createRoot(document.getElementById('root'));
const query=new QueryClient({defaultOptions:{queries:{retry:false,staleTime:Infinity}}});
const service={engine:'browser',model:'',voice:'',baseUrl:'',speed:1};
window.saves=[];
window.spoken=[];
window.voices=[
  {name:'朗月',voiceURI:'synthetic-cn',lang:'zh-CN',localService:true},
  {name:'River',voiceURI:'synthetic-us',lang:'en-US',localService:true},
  {name:'川音',voiceURI:'synthetic-jp',lang:'ja-JP',localService:false},
];
const synth=Object.assign(new EventTarget(),{getVoices:()=>window.voices,
  speak(u){window.current=u;spoken.push([u.text,u.voice?.voiceURI,u.rate,u.lang]);},
  resume(){}, pause(){}, cancel(){window.current=null;}});
Object.defineProperty(window,'speechSynthesis',{value:synth});
Object.defineProperty(window,'SpeechSynthesisUtterance',{value:class {constructor(t){this.text=t}}});
const bridge={ttsHere:async()=>'午后，海面很平静。',ttsPrev:async()=>'',ttsNext:async()=>'远处传来一阵汽笛声。',ttsStop:async()=>{}};
window.show=(mode)=>{
  query.setQueryData(['servicesConfig'],{tts:service});
  const content = mode==='book'?h(TtsControlBar,{bridge,onClose:()=>window.show('away')}):
    mode==='away'?null:h(SpeechSettings,{key:mode,initial:mode==='browser'?service:{...service,engine:mode,voice:'manual',baseUrl:location.origin+'/synthetic'},
      busy:false,save:async config=>{saves.push(config)}});
  root.render(h(QueryClientProvider,{client:query},content));
};
const AudioBase=window.Audio;
window.showSelection=pdf=>{
  window.locations=[];
  window.media=[];
  window.Audio=function(...args){
    const player=new AudioBase(...args);
    media.push(player);
    return player;
  };
  window.voices=[];
  query.setQueryData(['servicesConfig'], {revision:7,tts:{
    engine:'openai',model:'test',speed:1,voice:'saved',baseUrl:'https://speech.invalid/v1'
  }});
  const noop=()=>{};
  const entry={text:'选文。',cfi:encodePdfSelectionAnchor({startPage:1,startOffset:1,endOffset:4}),
    pageNumber:1,x:180,y:340,bottom:.45,contextText:'不要发送上下文'};
  const common={bookKey:'id', close:noop,backRef:null,mark:noop,share:noop,stage:noop,thought:noop,
    ask:noop,marks:{values:{},markType:'underline',color:'143556',error:'',rememberColor:noop,setMarkType:noop}};
  const menu=pdf?h(PdfSelectionMenu,{...common,selection:{...entry,bottom:360},allowCopy:true,narrate:noop}):
    h(EpubSelectionMenu,{...common,original:entry,bridge:null,rules:async()=>[]});
  const bar=pdf?h(PdfTtsControl,{bookKey:'id',page:1,total:1,goToPage:()=>locations.push('page'),onClose:noop,
    onHighlight:r=>locations.push(r),readPage:async()=>({text:'首句。次句。',native:true})}):
    h(TtsControlBar,{bookKey:'id',onClose:noop,bridge:{ttsHere:async()=>{locations.push('here');return '首句。'},
      ttsNext:async()=>{locations.push('next');return '次句。'},ttsPrev:async()=>'',ttsStop:async()=>locations.push('stop')}});
  window.selectText=selected=>root.render(h(QueryClientProvider,{client:query},
    h('div',{className:'relative h-dvh'+(pdf?' anx-pdf-book':'')},
      h('div',{className:'relative h-full overflow-hidden',style:pdf?{}:{containerType:'inline-size'},
        onClick:e=>{if(e.target===e.currentTarget) window.selectText(false);}},selected?menu:null),bar)));
  window.selectText(false);
};
window.show('browser');
</script></body></html>`,
            ),
          );
        });
      },
    },
  ],
});
let browser;
try {
  await dev.listen();
  const url = dev.resolvedUrls.local[0] + 'voices';
  browser = await (wk ? webkit : chromium).launch({
    executablePath: process.env.CHROME,
    args: wk ? [] : ['--disable-gpu', '--no-sandbox'],
  });
  console.log(wk ? 'WPE WebKit' : 'Chromium', browser.version());
  const context = await browser.newContext({ viewport: { width: 360, height: 800 }, locale: 'zh-CN' });
  const page = await context.newPage();
  page.setDefaultTimeout(7500);
  const errors = [],
    synth = [],
    prefs = [];
  // 100 ms of silence, mono 16-bit PCM sampled at 8 kHz.
  const wav = Buffer.alloc(1644);
  wav.write('RIFF');
  wav.writeUInt32LE(wav.length - 8, 4);
  wav.write('WAVEfmt ', 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(8000, 24);
  wav.writeUInt32LE(16000, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write('data', 36);
  wav.writeUInt32LE(wav.length - 44, 40);
  const longWav = Buffer.concat([wav, Buffer.alloc(16000 * 5)]);
  longWav.writeUInt32LE(longWav.length - 8, 4);
  longWav.writeUInt32LE(longWav.length - 44, 40);
  page.on('pageerror', (e) => {
    errors.push(e.message);
    console.log(String(e));
  });
  await page.route('**/*', (route) => {
    const req = route.request(),
      u = new URL(req.url());
    if (u.origin !== new URL(url).origin) {
      errors.push('external request');
      return route.abort();
    }
    if (!u.pathname.startsWith('/api/')) return route.continue();
    if (u.pathname === '/api/tts/synthesize') {
      const body = req.postDataJSON();
      synth.push(body);
      if (body.target.engine === 'openai' && req.headers()['x-anx-services-version'] !== '7')
        errors.push('missing service revision');
      if (testFailure) return route.fulfill({ status: 502, json: { message: '模拟服务不可用' } });
      return route.fulfill({ contentType: 'audio/wav', body: body.text.endsWith('。') && body.target.engine === 'openai' ? longWav : wav });
    }
    if (u.pathname === '/api/preferences/values/translation') return route.fulfill({ json: { values: {}, conflicts: [] } });
    if (u.pathname === '/api/translate/profile') return route.fulfill({ json: {
      provider: 'custom', scope: 'bound', host: 'translator.invalid', model: '',
      sourceLang: 'zh-CN', targetLang: 'en', independent: true,
    } });
    if (u.pathname === '/api/translate') return route.fulfill({ json: { translation: 'Sample translation.' } });
    if (u.pathname === '/api/reading-data/replacements') return route.fulfill({ json: { items: [] } });
    if (!u.pathname.endsWith('/narration')) {
      errors.push(u.pathname);
      return route.abort();
    }
    if (req.method() === 'PATCH') prefs.push(req.postDataJSON());
    return route.fulfill({ json: { values: prefs.at(-1) ?? { ttsRate: 1.25 }, conflicts: [] } });
  });
  const label = (name) => page.getByLabel(name, { exact: true });
  const preview = page.getByTestId('settings-preview-tts');
  const save = page.getByTestId('settings-save-tts-btn');
  const show = (mode) => page.evaluate((mode) => window.show(mode), mode);
  const screenshot = async (name) => {
    await page.evaluate(() => document.fonts.ready.then(() => true));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await page.screenshot({ path: join(out, name + '.png'), fullPage: true });
  };
  await page.goto(url);
  await page.getByText('默认语速 · 1.25 倍').waitFor();
  await label('音色语言').selectOption('zh-CN');
  assert.equal(await label('系统音色').inputValue(), '');
  assert.equal(await label('系统音色').locator('option').count(), 2);
  await label('系统音色').selectOption('synthetic-cn');
  await label('试听文本').fill('海面很平静。');
  await page.getByRole('slider').press('ArrowRight');
  await page.getByText('默认语速 · 1.3 倍').waitFor();
  await screenshot('system');
  assert.deepEqual(await page.evaluate(() => spoken), []);
  await preview.click();
  assert.deepEqual(await page.evaluate(() => spoken.at(-1)), ['海面很平静。', 'synthetic-cn', 1.3, 'zh-CN']);
  await preview.click();
  const savedRate = page.waitForResponse(
    (r) => r.request().method() === 'PATCH' && r.url().endsWith('/narration'),
  );
  await save.click();
  await savedRate;
  await page.waitForFunction(() => saves.length === 1);
  assert(!JSON.stringify(await page.evaluate(() => saves)).includes('synthetic-cn'));
  assert.deepEqual(prefs, [{ ttsRate: 1.3 }]);
  console.log('PASS filter browser voices, explicit preview, system selection independent of the service config and shared speed');
  await show('book');
  await label('系统音色').waitFor();
  assert.equal(await label('系统音色').inputValue(), 'synthetic-cn');
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.current?.text.includes('午后'));
  await page.getByTitle('试听音色').click();
  await label('音色语言').selectOption('en-US');
  await label('试听音色').selectOption('synthetic-us');
  await label('试听文本').fill('Synthetic sample');
  await preview.click();
  assert.deepEqual(await page.evaluate(() => spoken.at(-1)), [
    'Synthetic sample',
    'synthetic-us',
    1.3,
    'en-US',
  ]);
  await page.getByTitle('返回朗读').click();
  await page.getByText('继续', { exact: true }).waitFor();
  assert.equal(await label('系统音色').inputValue(), 'synthetic-cn');
  assert.equal(await page.evaluate(() => window.current), null);
  await page.getByTestId('tts-play-btn').click();
  await page.waitForFunction(() => window.current?.text.includes('午后'));
  await screenshot('reader');
  const other = await page.context().newPage();
  await other.bringToFront();
  const hidden = await page.evaluate(() => document.hidden);
  console.log('Background page reported hidden:', hidden);
  await page.evaluate(() => {
    if (!document.hidden)
      Object.defineProperties(document, {
        hidden: { value: true, configurable: true },
        visibilityState: { value: 'hidden', configurable: true },
      });
    document.dispatchEvent(new Event('visibilitychange'));
    window.current.onend();
  });
  await page.waitForFunction(() => window.current?.text.includes('汽笛'), null, { polling: 100 });
  await page.bringToFront();
  await other.close();
  await page.evaluate(() => {
    delete document.hidden;
    delete document.visibilityState;
    document.dispatchEvent(new Event('visibilitychange'));
  });
  assert.deepEqual(await page.evaluate(() => spoken.slice(-2)), [
    ['午后，海面很平静。', 'synthetic-cn', 1.3, 'zh-CN'],
    ['远处传来一阵汽笛声。', 'synthetic-cn', 1.3, 'zh-CN'],
  ]);
  await show('away');
  await page.waitForFunction(() => window.current === null);
  console.log(
    'PASS audition remains separate, manual return, simulated visibility change, next sentence and unmount',
  );
  await show('aliyun');
  await label('音色语言').selectOption('yue');
  assert.equal(await label('音色示例').locator('option').count(), 5);
  assert.equal(await label('在线音色').inputValue(), 'manual');
  await label('试听文本').fill('这句只用来试听。');
  await label('音色示例').selectOption('shanshan');
  assert.equal(await label('在线音色').inputValue(), 'shanshan');
  assert.equal(await label('试听文本').inputValue(), '这句只用来试听。');
  await screenshot('aliyun');
  assert.equal(synth.length, 0);
  await preview.click();
  await page.getByText(testFailure ? '模拟服务不可用' : '已读完').waitFor();
  console.log(
    testFailure
      ? 'PASS explicit 502 and visible preview failure'
      : 'PASS local silent WAV HTMLAudioElement playback',
  );
  assert.equal(synth.length, 1);
  assert.equal(synth[0].voice, 'shanshan');
  assert.equal(synth[0].speed, 1.3);
  assert.equal(synth[0].text, '这句只用来试听。');
  await label('在线音色').fill('user-voice');
  await save.click();
  await page.waitForFunction(() => saves.length === 2);
  assert.equal(await page.evaluate(() => saves.at(-1).voice), 'user-voice');
  await show('custom');
  await page.waitForFunction(() => !document.querySelector('[aria-label=音色示例]'));
  await label('在线音色').fill('custom-voice');
  await save.click();
  await page.waitForFunction(() => saves.length === 3);
  assert.equal(await page.evaluate(() => saves.at(-1).voice), 'custom-voice');
  assert.equal(synth.length, 1);
  console.log('PASS offline examples and manual IDs, preview body and rate, no automatic requests');
  // A mid-page range on a small screen used to put the audition buttons
  // under the floating voice controls. Exercise real hit testing here.
  for (const pdf of [false, true]) {
    const start = synth.length;
    await page.evaluate(pdf => window.showSelection(pdf), pdf);
    const voice = page.getByTestId('tts-control-bar').getByLabel('在线音色', { exact: true });
    await voice.fill('only-this-book');
    assert.equal(await voice.inputValue(), 'only-this-book');
    const play = page.getByTestId('tts-play-btn');
    const active = count => page.waitForFunction(count =>
      media.length === count && media.at(-1).currentTime > 0 && media.filter(a => !a.paused).length === 1, count);
    if (!testFailure) {
      await play.click();
      await active(1);
      if (pdf) await page.waitForFunction(() => media[0].currentTime > .1);
    }
    const beforeOpening = synth.length;
    await page.evaluate(() => window.selectText(true));
    await page.getByTitle('翻译', { exact: true }).click();
    await page.getByTitle('试听译文').waitFor();
    assert.equal(synth.length, beforeOpening);
    if (!testFailure) {
      await page.getByTitle('试听原文').click();
      await active(2);
      assert.equal(await play.textContent(), '继续');
    }
    const before = synth.length;
    await page.getByTitle('试听译文').click();
    if (testFailure) {
      await page.getByText('模拟服务不可用', { exact: false }).waitFor();
      assert.equal(await page.getByRole('link', { name: '朗读设置' }).getAttribute('href'), '/settings?section=narration');
      assert.equal(await page.evaluate(() => media.length), 0);
    } else {
      await page.waitForFunction(() => media.length === 3 && media.at(-1).ended);
      assert.equal(await play.textContent(), '继续');
      const positions = await page.evaluate(() => locations);
      assert.equal(positions.length, 1);
      await page.getByTitle('关闭结果').click();
      await page.mouse.click(100, 100);
      await page.getByTitle('翻译', { exact: true }).waitFor({ state: 'detached' });
      await play.click();
      await active(4);
      assert.deepEqual(await page.evaluate(() => locations), positions);
      assert.equal(await page.getByTestId('tts-current-sentence').textContent(), '首句。');
      assert.equal(synth.slice(start).filter(p => p.text === '首句。').length, 1);
      assert.equal(synth.slice(start).filter(p => p.text === '选文。').length, 1);
    }
    assert.equal(synth.length, before + 1);
    assert.equal(synth.at(-1).text, 'Sample translation.');
    assert(synth.slice(start).every(p => p.voice === 'only-this-book' && p.speed === 1.3 &&
      p.target.engine === 'openai' && !p.text.includes('上下文')), JSON.stringify(synth.slice(start)));
    await show('away');
    await page.getByTestId('tts-control-bar').waitFor({ state: 'detached' });
    console.log(pdf ? 'PDF' : 'EPUB', testFailure
      ? 'PASS selected text failure stays visible with settings link and no fallback'
      : 'PASS explicit selection playback, interrupted audio, original cursor, manual cache replay');
  }
  assert.deepEqual(errors, []);
} finally {
  await browser?.close();
  await dev.close();
  await rm(root, { recursive: true, force: true });
}
