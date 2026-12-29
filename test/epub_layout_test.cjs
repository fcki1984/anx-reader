// Run with PLAYWRIGHT and CHROMIUM as for epub_lifecycle_test.cjs.
// Use the same offline EPUB generator and style values as the WebView fixture.
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright-core')
const fs = require('node:fs')
const path = require('node:path')
const assert = require('node:assert/strict')
const focus = fs.readFileSync(path.join(__dirname, 'epub_focus_test.html'), 'utf8')
const fixture = focus.slice(focus.indexOf('function epub()'), focus.indexOf('const readerUrl'))
    .replace('<body><p>Chapter', '<body><script>document.body.dataset.script="ran"</script><p>Chapter')
    .replace('font-size:19px', 'font-size:19px;border-top:2px solid black')
const style = focus.slice(focus.indexOf('  const style ='), focus.indexOf('  // The standalone'))
const root = path.resolve(__dirname, '../assets/foliate-js')
const ms = n => Number(n.toFixed(2))
async function check(browser, bundle) {
  const page = await browser.newPage({ viewport: { width: 900, height: 520 },
    userAgent: bundle ? 'Chrome/90.0' : 'Chrome/132.0' })
  const errors = []
  page.on('pageerror', e => errors.push(e.message))
  await page.route('http://reader.test/**', route => {
    const name = new URL(route.request().url()).pathname
    if (name === '/') return route.fulfill({ contentType: 'text/html', body:
      '<body style="margin:0"><style>iframe {display:block;border:0;width:100vw;height:100vh}</style></body>' })
    const file = path.resolve(root, '.' + name)
    if (!file.startsWith(root + path.sep) || !fs.existsSync(file)) return route.abort()
    return route.fulfill({ path: file })
  })
  await page.goto('http://reader.test/')
  await page.evaluate('(()=>{'+fixture + '\nwindow.url = epub(); {const dark=false, reopen=false, ink="#252525ff"; ' + style + '\nwindow.style=style}})()')
  await page.addInitScript(() => {
    window.moves = []
    window.progressReports = 0
    window.flutter_inappwebview = { callHandler: async (name, data) => {
      if (name === 'onRelocated') window.moves.push(data.cfi)
      if (name === 'onReadingPosition') window.progressReports++
      if (name === 'onOpeningError') window.openingError = data.code
      if (name === 'onLoadEnd') { window.target = data.initialTarget; window.ready = true }
    }}
  })
  const cdp = await page.context().newCDPSession(page)
  const chunks = []
  cdp.on('Tracing.dataCollected', e => chunks.push(...e.value))
  const run = async (label, action) => {
    chunks.length = 0
    await cdp.send('Tracing.start', {categories:'devtools.timeline,blink.user_timing',transferMode:'ReportEvents'})
    const report = await page.evaluate(async action => {
      const start = performance.now(), gaps = [], events = {}
      const observer = new PerformanceObserver(list => {
        for (const e of list.getEntries()) events[e.entryType] = (events[e.entryType] || 0) + 1
      })
      const types = PerformanceObserver.supportedEntryTypes.filter(t => ['longtask','layout-shift','long-animation-frame'].includes(t))
      if (types.length) observer.observe({entryTypes:types})
      let before = start, raf
      const record = time => {
        if (time > before) gaps.push(time - before)
        before = time
        raf = requestAnimationFrame(record)
      }
      raf = requestAnimationFrame(record)
      const frame = () => new Promise(resolve => requestAnimationFrame(resolve))
      const wait = async fn => {
        for (let n = 0; n < 300; n++) { if (fn()) return; await frame() }
        throw Error('Timed out waiting for a visible book in ' + action)
      }
      if (action !== 'layout') {
        document.querySelector('iframe')?.remove()
        const el = document.createElement('iframe')
        const params = {url:window.url, style:{...window.style, allowScript:action==='allow'},
          initialCfi:action==='reopen'?window.saved:'', importing:false,
          readingRules:{convertChineseMode:'none',bionicReadingMode:false,replaceText:false}}
        el.src='/index.html?'+new URLSearchParams(Object.entries(params).map(([k,v])=>[k,JSON.stringify(v)]))
        document.body.append(el)
      }
      const win = document.querySelector('iframe').contentWindow
      await wait(()=>win.reader?.view?.lastLocation?.cfi && win.moves?.length)
      const view = win.reader.view, r = view.renderer
      const doc = () => r.getContents()[0]?.doc
      await wait(()=>doc()?.body?.textContent.length)
      await frame(); await frame()
      const visible = performance.now() - start
      const result = { action, packaged:!!win.document.querySelector('script[src*="bundle.js"]'),
        script:doc().body.dataset.script || 'off', visible, cfi:view.lastLocation.cfi,
        border:doc().defaultView.getComputedStyle(doc().querySelector('p')).borderTopWidth }
      if (action === 'layout') {
        // The first visible frame can precede the end of the opening page
        // turn. Flutter only receives the book's contents after onLoadEnd.
        await wait(()=>win.ready)
        await win.goToHref('b.xhtml')
        await wait(()=>r.getContents()[0]?.index===1)
        await frame(); await frame()
        let renders=0
        const render = r.render.bind(r)
        r.render = (...args) => {renders++; return render(...args)}
        const loc = view.lastLocation.cfi, doc1=doc(), moved=win.moves.length
        for (let i=0;i<8;i++) {
          win.changeStyle({bgimgBlur:i, bgimgOpacity:1-i/10})
          win.changeStyle({bgimgBlur:i, bgimgOpacity:1-i/10})
          await frame()
        }
        result.sliderRenders=renders
        result.sliderMoves=win.moves.length-moved
        result.sliderAnchor=loc===view.lastLocation.cfi
        for (const pageTurnStyle of ['scroll','slide']) {
          win.changeStyle({pageTurnStyle})
          await frame(); await frame()
          if (doc()!==doc1) throw Error('layout replaced current chapter')
        }
        win.changeStyle({backgroundColor:'#18241fff',fontColor:'#dde7dfff',maxColumnCount:2})
        await frame()
        const top = r.shadowRoot?.querySelector('#top')
        if (top) result.gutter=win.getComputedStyle(top,'::after').width
        win.changeStyle({sideMargin:0})
        if (top) result.zeroGutter=win.getComputedStyle(top,'::after').width
        win.changeStyle({sideMargin:6})
        await frame()
        result.flowAnchor=loc===view.lastLocation.cfi
        result.layoutRenders=renders
        result.layoutMoves=win.moves.length-moved
        window.saved=view.lastLocation.cfi
        const range = doc().createRange()
        const text = doc().querySelectorAll('p')[1].firstChild
        range.setStart(text, 0)
        range.setEnd(text, text.length)
        window.citation = {initialCfi:view.getCFI(1,range), initialTargetText:text.data}
      }
      await frame()
      cancelAnimationFrame(raf)
      observer.disconnect()
      return {...result, types, events, frames:gaps.length, maxFrameGap:Math.max(...gaps)}
    },action)
    const end = new Promise(res=>cdp.once('Tracing.tracingComplete',res))
    await cdp.send('Tracing.end'); await end
    for (const name of ['Layout','Paint']) {
      const list=chunks.filter(e=>e.name===name && e.ph==='X')
      report[name]=[list.length,ms(list.reduce((sum,e)=>sum+e.dur,0)/1000)]
    }
    report.visible=ms(report.visible)
    report.maxFrameGap=ms(report.maxFrameGap)
    console.log(JSON.stringify({label,...report}))
    assert.equal(report.packaged,bundle)
    assert.equal(report.script, 'off', 'even a legacy allowScript URL must leave the visible chapter inert')
    assert.equal(report.border,'2px')
    if(action==='layout') {
      assert.equal(report.sliderRenders,0)
      assert.equal(report.sliderMoves,0)
      assert.ok(report.sliderAnchor && report.flowAnchor)
      if(report.gutter) {
        assert.ok(parseFloat(report.gutter)>0)
        assert.equal(report.zeroGutter,'0px')
      }
    }
    if(action==='reopen') assert.equal(report.cfi,await page.evaluate(()=>window.saved))
  }
  for(const action of ['first','layout','reopen','allow','close-and-open'])
    await run(bundle?'bundle':'source',action)
  // During a cross-book handoff the new WebView can start with a zero-size
  // viewport. A correctly matched passage still has to be saved after layout.
  for (const match of [true, false]) {
    const target = await page.evaluate(async match => {
      document.querySelector('iframe').remove()
      const el = document.createElement('iframe')
      const params = {url:window.url,style:window.style,importing:false,...window.citation,
        readingRules:{convertChineseMode:'none',bionicReadingMode:false,replaceText:false}}
      if (!match) params.initialTargetText = 'This is another edition.'
      el.src='/index.html?'+new URLSearchParams(Object.entries(params).map(([k,v])=>[k,JSON.stringify(v)]))
      el.style.cssText='width:0;height:0'
      document.body.append(el)
      const frame = () => new Promise(resolve => requestAnimationFrame(resolve))
      const win = el.contentWindow
      for (let n=0; n<300 && !win.reader?.view?.renderer; n++) await frame()
      for (let n=0; n<20; n++) await frame()
      el.style.cssText=''
      for (let n=0; n<300 && !win.ready && !win.openingError; n++) await frame()
      if (!win.ready && !win.openingError) throw Error('Missing citation result')
      await frame(); await frame()
      return {ready: !!win.ready, error: win.openingError, citation: win.target,
        moves: win.moves.length, saved: win.progressReports}
    }, match)
    if (match) {
      assert.equal(target.error, undefined)
      assert.ok(target.ready && target.citation?.resolved, 'matched text needs a valid layout')
      assert.match(target.citation.cfi, /^epubcfi\(\/6\/4/)
      assert.ok(Number.isFinite(target.citation.fraction))
    } else {
      // Resolving a stale citation to an unrelated page must never cause a
      // successful open or a progress write, even when the frame starts hidden.
      assert.equal(target.error, 'ANX_POSITION_UNAVAILABLE')
      assert.equal(target.ready, false)
      assert.equal(target.moves, 0)
      assert.equal(target.saved, 0)
    }
  }
  assert.deepEqual(errors,[])
  await page.close()
}
;(async()=>{
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,
    args:['--no-sandbox','--disable-dev-shm-usage']})
  try { for(const bundle of [false,true]) await check(browser,bundle) }
  finally {await browser.close()}
})().catch(err=>{console.error(err);process.exitCode=1})
