import { sourceSelection, sourceQuote } from './sentence.js'
import { ThoughtMarkers } from './thoughts.js'
import { ReadingFocus } from './reading-focus.js'
import * as CFI from './epubcfi.js'
import { TOCProgress, SectionProgress } from './progress.js'
import { Overlayer } from './overlayer.js'
import { textWalker } from './text-walker.js'
import { ParallelReader } from './parallel.js'
import { Translator, TranslationMode } from './translator.js'
const { TTS } = await import('./tts.js')

const SEARCH_PREFIX = 'foliate-search:'

class History extends EventTarget {
  #arr = []
  #index = -1
  pushState(x, pageAnchor = false) {
    const last = this.#arr[this.#index]?.state
    if (last === x || last?.fraction && last.fraction === x.fraction) return
    this.#arr[++this.#index] = { state: x, pageAnchor }
    this.#arr.length = this.#index + 1
    this.dispatchEvent(new Event('index-change'))
    this.dispatchEvent(new CustomEvent('pushstate', { detail: x }))
  }
  replaceState(x, pageAnchor = false) {
    this.#arr[this.#index] = { state: x, pageAnchor }
  }
  back() {
    const index = this.#index
    if (index <= 0) return
    const detail = this.#arr[index - 1]
    this.#index = index - 1
    this.dispatchEvent(new CustomEvent('popstate', { detail }))
    this.dispatchEvent(new Event('index-change'))
  }
  forward() {
    const index = this.#index
    if (index >= this.#arr.length - 1) return
    const detail = this.#arr[index + 1]
    this.#index = index + 1
    this.dispatchEvent(new CustomEvent('popstate', { detail }))
    this.dispatchEvent(new Event('index-change'))
  }
  get canGoBack() {
    return this.#index > 0
  }
  get canGoForward() {
    return this.#index < this.#arr.length - 1
  }
  clear() {
    this.#arr = []
    this.#index = -1
  }
}

const languageInfo = lang => {
  if (!lang) return {}
  try {
    const canonical = Intl.getCanonicalLocales(lang)[0] ?? 'en'
    const locale = new Intl.Locale(canonical)
    const isCJK = ['zh', 'ja', 'kr'].includes(locale.language)
    const direction = (locale.getTextInfo?.() ?? locale.textInfo)?.direction
    return { canonical, locale, isCJK, direction }
  } catch (e) {
    console.warn(e)
    return {}
  }
}

export class View extends HTMLElement {
  #root = this.attachShadow({ mode: 'open' })
  #sectionProgress
  #tocProgress
  #pageProgress
  #searchResults = new Map()
  #searchGeneration = 0
  #clearPassage
  #passageRequest = 0
  #index
  isFixedLayout = false
  lastLocation
  history = new History()
  #translator = new Translator()
  #parallel
  #parallelOptions
  #thoughts
  #readingFocus
  constructor() {
    super()
    this.history.addEventListener('popstate', ({ detail }) => {
      const resolved = this.resolveNavigation(detail.state)
      if (resolved) this.renderer.goTo({ ...resolved, pageAnchor: detail.pageAnchor })
    })
  }
  async open(book) {
    this.book = book
    this.language = languageInfo(book.metadata?.language)

    if (book.splitTOCHref && book.getTOCFragment) {
      const ids = book.sections.map(s => s.id)
      this.#sectionProgress = new SectionProgress(book.sections, 1500, 1600)
      const splitHref = book.splitTOCHref.bind(book)
      const getFragment = book.getTOCFragment.bind(book)
      this.#tocProgress = new TOCProgress()
      await this.#tocProgress.init({
        toc: book.toc ?? [], ids, splitHref, getFragment
      })
      this.#pageProgress = new TOCProgress()
      await this.#pageProgress.init({
        toc: book.pageList ?? [], ids, splitHref, getFragment
      })
    }

    this.isFixedLayout = this.book.rendition?.layout === 'pre-paginated'
    if (this.isFixedLayout) {
      await import('./fixed-layout.js')
      this.renderer = document.createElement('foliate-fxl')
    } else {
      await import('./paginator.js')
      this.renderer = document.createElement('foliate-paginator')
    }
    this.renderer.addEventListener('click', e => {
      if (typeof e.button === 'number' && e.button !== 0) return
      let { clientX, clientY } = e
      while (window.innerWidth > 0 && clientX > window.innerWidth) {
        clientX -= window.innerWidth
      }
      this.#emit('click-view', { x: clientX, y: clientY })
    })
    this.renderer.setAttribute('exportparts', 'head,foot,filter')
    this.renderer.addEventListener('load', e => this.#onLoad(e.detail))
    this.renderer.addEventListener('relocate', e => this.#onRelocate(e.detail))
    this.renderer.addEventListener('create-overlayer', e =>
      e.detail.attach(this.#createOverlayer(e.detail)))
    this.renderer.open(book, this.language)
    this.#root.append(this.renderer)

    if (book.sections.some(section => section.mediaOverlay)) {
      book.media.activeClass ||= '-epub-media-overlay-active'
      const activeClass = book.media.activeClass
      this.mediaOverlay = book.getMediaOverlay()
      let lastActive
      this.mediaOverlay.addEventListener('highlight', e => {
        const resolved = this.resolveNavigation(e.detail.text)
        if (!resolved || !Number.isInteger(resolved.index) || !resolved.anchor) return
        this.renderer.goTo(resolved)
          .then(() => {
            const content = this.renderer.getContents()
              .find(x => x.index === resolved.index)
            if (!content?.doc) return
            const el = resolved.anchor(content.doc)
            if (!el) return
            el.classList.add(activeClass)
            lastActive = new WeakRef(el)
          }).catch(err => console.warn('Could not highlight media overlay text', err))
      })
      this.mediaOverlay.addEventListener('unhighlight', () => {
        lastActive?.deref()?.classList?.remove(activeClass)
      })
    }
  }
  close() {
    this.#passageRequest++
    this.setReadingFocus(false)
    this.#thoughts?.destroy()
    this.#thoughts = null
    this.#parallel?.destroy()
    this.#parallel = null
    this.#clearPassage?.()
    this.renderer?.destroy()
    this.renderer?.remove()
    this.#sectionProgress = null
    this.#tocProgress = null
    this.#pageProgress = null
    this.#searchResults = new Map()
    this.lastLocation = null
    this.history.clear()
    this.tts = null
    this.mediaOverlay = null
    this.#translator?.destroy()
  }
  goToTextStart() {
    return this.goTo(this.book.landmarks
      ?.find(m => m.type.includes('bodymatter') || m.type.includes('text'))
      ?.href ?? this.book.sections.findIndex(s => s.linear !== 'no'))
  }
  async init({ lastLocation, showTextStart, expectedText, pageAnchor }) {
    // The incoming platform view may still be 0 × 0 while the old reader
    // is closing. Wait for a layout before verifying the first relocation.
    const request = this.#passageRequest
    const renderer = this.renderer
    for (let frame = 0; frame < 90 && (!renderer.clientWidth || !renderer.clientHeight); frame++) {
      await new Promise(resolve => requestAnimationFrame(resolve))
      if (renderer !== this.renderer || request !== this.#passageRequest) return { resolved: false }
    }
    if (lastLocation) {
      if (expectedText != null) {
        // Citations separately check the quoted text and may show a fallback
        // page without persisting it when the text no longer matches.
        const matched = await this.showBookPassage(lastLocation, expectedText)
        if (matched) return this.verifiedLocation(this.resolveNavigation(lastLocation)?.index)
        if (!this.lastLocation) await this.goTo(0)
        return { resolved: false }
      }
      const unavailable = () => Object.assign(new Error('Cannot restore reading position'), {
        code: 'ANX_POSITION_UNAVAILABLE',
      })
      const target = await this.resolveNavigation(lastLocation)
      if (target && await renderer.goTo({ ...target, pageAnchor }) !== false) {
        const location = await this.verifiedLocation(target.index)
        const page = renderer.getContents().find(page => page.index === target.index)
        if (location.resolved && page?.doc?.body) {
          // The fixed-layout renderer selects a whole page and ignores the
          // CFI anchor. Validate any supplied node in that page separately.
          if (this.isFixedLayout && CFI.isCFI.test(lastLocation) && target.anchor) {
            try { target.anchor(page.doc) }
            catch { throw unavailable() }
          }
          this.history.pushState(lastLocation, pageAnchor)
          return location
        }
      }
      throw unavailable()
    }
    if (showTextStart) await this.goToTextStart()
    else {
      this.history.pushState(0)
      // The fixed-layout scroller starts preloading its first row on open.
      // Moving "next" here can skip that row before its frames are ready.
      if (this.isFixedLayout && renderer.flow === 'scrolled')
        await renderer.goTo({ index: this.book.sections.findIndex(section => section.linear !== 'no') })
      else await this.next()
    }
    return { resolved: false }
  }
  async verifiedLocation(expectedIndex) {
    // The iframe can already be displaying the target while relocate still
    // describes the previous chapter. Never save that stale location.
    const request = this.#passageRequest
    for (let frame = 0; frame <= 30; frame++) {
      if (request !== this.#passageRequest) break
      const { cfi, fraction } = this.lastLocation ?? {}
      if ((expectedIndex == null || this.#index === expectedIndex) && cfi && Number.isFinite(fraction))
        return { resolved: true, cfi, fraction }
      if (expectedIndex == null || frame === 30) break
      await new Promise(resolve => requestAnimationFrame(resolve))
    }
    return { resolved: false }
  }
  #emit(name, detail, cancelable) {
    return this.dispatchEvent(new CustomEvent(name, { detail, cancelable }))
  }
  #onRelocate({ reason, range, index, fraction, size }) {
    const previous = this.lastLocation
    const progress = this.#sectionProgress?.getProgress(index, fraction, size) ?? {}
    // Non-linear notes have no weight in the spine. Keep their location
    // without treating the end of the preceding text as a completed book.
    if (this.book.sections[index]?.linear === 'no')
      progress.fraction = previous?.fraction ?? this.initialProgress ?? 0
    else if (this.renderer.atEnd) progress.fraction = 1
    if (this.#sectionProgress?.sizeTotal && !Number.isFinite(progress.fraction)) return
    this.#index = index
    const tocItem = this.#tocProgress?.getProgress(index, range)
    const pageItem = this.#pageProgress?.getProgress(index, range)
    const focus = this.#readingFocus?.position(index)
    const cfi = this.getCFI(index, focus ?? range)
    const totalPages = this.renderer.pages ? this.renderer.pages - 2 : progress.section.total
    const currentPage = this.renderer.page ?? progress.section.current
    const chapterLocation = {
      current: currentPage,
      total: totalPages
    }

    this.lastLocation = { ...progress, tocItem, pageItem, cfi, range, chapterLocation }
    this.#parallel?.relocate()
    this.#thoughts?.relocate()
    this.#readingFocus?.relocate()
    if (focus || reason === 'snap' || reason === 'page' || reason === 'scroll')
      this.history.replaceState(cfi, !focus)

    // Reflow can change the progress or page count at the same text.
    if (cfi && (cfi !== previous?.cfi || previous.fraction !== progress.fraction
      || previous.chapterLocation.current !== currentPage
      || previous.chapterLocation.total !== totalPages)) {
      this.#emit('relocate', this.lastLocation)
    }
  }

  #onLoad({ doc, index }) {
    // set language and dir if not already set
    doc.documentElement.lang ||= this.language.canonical ?? ''
    if (!this.language.isCJK)
      doc.documentElement.dir ||= this.language.direction ?? ''

    this.#handleLinks(doc, index)
    this.#handleClick(doc)
    this.#handleImage(doc)
    doc.addEventListener('selectionchange', () => this.#thoughts?.syncSelection())
    
    // Start translation observation for this document
    this.#translator.observeDocument(doc)
    
    this.#emit('load', { doc, index })
  }
  #handleLinks(doc, index) {
    const { book } = this
    const section = book.sections[index]
    for (const a of doc.querySelectorAll('a[href]'))
      a.addEventListener('click', e => {
        e.preventDefault()
        e.stopPropagation()
        const href_ = a.getAttribute('href')
        const href = section?.resolveHref?.(href_) ?? href_
        if (book?.isExternal?.(href))
          Promise.resolve(this.#emit('external-link', { a, href }, true))
            .then(x => x ? globalThis.open(href, '_blank') : null)
            .catch(e => console.error(e))
        else Promise.resolve(this.#emit('link', { a, href }, true))
          .then(x => x ? this.goTo(href) : null)
          .catch(e => console.error(e))
      })
  }

  #handleImage(doc) {
    for (const img of doc.querySelectorAll('img')) {
      // disable for a link
      if (img.closest('a[href]')) continue;

      // prevent iOS long-press image preview / callout and disable dragging/selecting
      img.style.webkitTouchCallout = 'none'       // iOS long-press callout
      img.style.webkitUserSelect = 'none'
      img.style.userSelect = 'none'
      img.style.webkitUserDrag = 'none'
      img.draggable = false
      // also block contextmenu to be safe
      img.addEventListener('contextmenu', e => { e.preventDefault(); e.stopPropagation(); }, true);
      // Check if device supports touch (mobile/tablet)
      const isTouchDevice = 'ontouchstart' in window;
 
      if (isTouchDevice) {
        // For touch devices, implement longpress
        let longPressTimer;
        let longPressTriggered = false;
        const longPressDelay = 500; // 500ms for longpress
      
        img.addEventListener('touchstart', e => {
          longPressTriggered = false;
          longPressTimer = setTimeout(() => {
            longPressTriggered = true;
            this.#emit('click-image', { img });
          }, longPressDelay);
        });
      
        img.addEventListener('touchend', e => {
          clearTimeout(longPressTimer);
          // do not prevent here so a short tap will produce a normal click that can bubble
        });
      
        img.addEventListener('touchmove', e => {
          clearTimeout(longPressTimer);
        });
      
        // intercept the synthetic click after a longpress and suppress it;
        // allow normal clicks (short taps) to bubble
        img.addEventListener('click', e => {
          if (longPressTriggered) {
            e.preventDefault();
            e.stopPropagation();
            longPressTriggered = false;
          }
        }, true);
      } else {
        // For desktop devices, keep original click behavior
        img.addEventListener('click', e => {
          e.preventDefault()
          e.stopPropagation()
          this.#emit('click-image', { img })
        })
      }
    }
  }

  #handleClick(doc) {
    // CEF/Chromium collapses an existing selection during pointerdown, before
    // `click`. The Range check below then misses and click-view would page-turn
    // / toggle chrome on the dismiss click. Latch at pointerdown (capture) —
    // same intent as mobile's "if still Range, don't emit click-view".
    let hadSelectionOnPointerDown = false
    doc.addEventListener('pointerdown', e => {
      if (typeof e.button === 'number' && e.button !== 0) return
      const sel = doc.getSelection()
      hadSelectionOnPointerDown = !!(sel && sel.type === 'Range')
    }, true)

    doc.addEventListener('click', e => {
      // Desktop: ignore right/middle click so they do not trigger page-turn zones.
      if (typeof e.button === 'number' && e.button !== 0) return

      if (window.isFootNoteOpen() && !e.currentTarget.__isFootNote) {
        window.closeFootNote()
        return
      }

      // Dismiss-selection click: clear any leftover Range and do not emit click-view.
      if (hadSelectionOnPointerDown) {
        hadSelectionOnPointerDown = false
        try {
          const sel = doc.getSelection()
          if (sel && sel.type === 'Range') sel.removeAllRanges()
        } catch (_) {}
        return
      }

      if (doc.getSelection().type === "Range")
        return

      if (this.#parallel?.handleClick(e)) return
      const position = doc.position
      const scale = doc.scale
      let { clientX, clientY } = e
      
      // if the position is not null, it is fixed layout
      if (position) {
        clientX *= scale
        clientY *= scale

        const docWidth = doc.documentElement.getBoundingClientRect().width * scale
        if (position === 'right' && docWidth * 2.2 < window.innerWidth) {
          clientX += window.innerWidth * 0.5
        }
        this.#emit('click-view', { x: clientX, y: clientY })
        return
      }
      
      const iframe = doc.defaultView?.frameElement
      if (iframe) {
        const rect = iframe.getBoundingClientRect()
        clientX += rect.left
        clientY += rect.top
      }

      if (this.#parallel?.wide) clientX *= 2
      if (this.#parallel?.stacked) clientY *= this.clientHeight / this.renderer.clientHeight
      this.#emit('click-view', { x: clientX, y: clientY })
    })

  }
  async addAnnotation(annotation, remove) {
    const { value } = annotation
    if (value.startsWith(SEARCH_PREFIX)) {
      const cfi = value.replace(SEARCH_PREFIX, '')
      const { index, anchor } = await this.resolveNavigation(cfi)
      const obj = this.#getOverlayer(index)
      if (obj) {
        const { overlayer, doc } = obj
        if (remove) {
          overlayer.remove(value)
          return
        }
        const range = doc ? anchor(doc) : anchor
        overlayer.add(value, range, Overlayer.outline, { color: '#39c5bbaa' });
      }
      return
    }
    const key = annotation.id == null
      ? value : `${value}\u0000${annotation.type ?? ''}\u0000${annotation.id}`
    const { index, anchor } = await this.resolveNavigation(value)
    const obj = this.#getOverlayer(index)
    if (obj) {
      const { overlayer, doc } = obj
      overlayer.remove(key)
      if (!remove) {
        const range = doc ? anchor(doc) : anchor
        const draw = (func, opts) => overlayer.add(key, range, func, opts)
        this.#emit('draw-annotation', { draw, annotation, doc, range })
      }
    }
    const label = this.#tocProgress.getProgress(index)?.label ?? ''
    return { index, label }
  }
  deleteAnnotation(annotation) {
    return this.addAnnotation(annotation, true)
  }
  #getOverlayer(index) {
    return this.renderer.getContents()
      .find(x => x.index === index && x.overlayer)
  }
  #createOverlayer({ doc, index }) {
    const overlayer = new Overlayer(doc)
    doc.addEventListener('click', e => {
      const [value, range] = overlayer.hitTest(e)
      if (value && !value.startsWith(SEARCH_PREFIX)) {
        e.preventDefault()
        e.stopPropagation()
        this.#emit('show-annotation', { value, index, range })
      }
    }, true)

    const list = this.#searchResults.get(index)
    if (list) for (const item of list) this.addAnnotation(item)

    this.#emit('create-overlay', { index })
    return overlayer
  }
  async showAnnotation(annotation) {
    const { value } = annotation
    const resolved = await this.goTo(value)
    if (resolved) {
      const { index, anchor } = resolved
      const { doc } = this.#getOverlayer(index)
      const range = anchor(doc)
      this.#emit('show-annotation', { value, index, range })
    }
  }
  getCFI(index, range) {
    const baseCFI = this.book.sections[index].cfi ?? CFI.fake.fromIndex(index)
    if (!range) return baseCFI
    return CFI.joinIndir(baseCFI, CFI.fromRange(range))
  }
  resolveCFI(cfi) {
    if (this.book.resolveCFI)
      return this.book.resolveCFI(cfi)
    else {
      const parts = CFI.parse(cfi)
      const index = CFI.fake.toIndex((parts.parent ?? parts).shift())
      // A section-only CFI, as saved by fixed layout, has no local path.
      const anchor = parts.length === 0 ? undefined : doc => CFI.toRange(doc, parts)
      return { index, anchor }
    }
  }
  resolveNavigation(target) {
    try {
      if (typeof target === 'number') return { index: target }
      if (typeof target.fraction === 'number') {
        const [index, anchor] = this.#sectionProgress.getSection(target.fraction)
        return { index, anchor }
      }
      if (CFI.isCFI.test(target)) return this.resolveCFI(target)
      return this.book.resolveHref(target)
    } catch (e) {
      console.error(e)
      console.error(`Could not resolve target ${target}`)
    }
  }
  async goTo(target, pageAnchor = false) {
    const resolved = this.resolveNavigation(target)
    if (resolved && pageAnchor) resolved.pageAnchor = true
    try {
      if (await this.renderer.goTo(resolved) === false) return
      this.history.pushState(target, pageAnchor)
      return resolved
    } catch (e) {
      console.error(e)
      console.error(`Could not go to ${target}`)
    }
  }
  async showBookPassage(cfi, text) {
    const request = ++this.#passageRequest
    this.#clearPassage?.()
    const target = await this.goTo(cfi)
    if (!target?.anchor || request !== this.#passageRequest) return false
    const content = this.renderer.getContents().find(x => x.index === target.index)
    if (!content?.doc) return false
    let range
    try {
      range = target.anchor(content.doc)
    } catch {
      // Malformed or obsolete CFI offsets must not abort the reader startup.
      return false
    }
    if (!range || range.collapsed) return false
    // The local index skips hidden elements between the two CFI endpoints.
    const fragment = range.cloneContents()
    for (const el of fragment.querySelectorAll('[data-anx-bilingual]')) el.remove()
    for (const el of fragment.querySelectorAll('script, style, template, noscript, nav, [hidden], [style]'))
      if (el.matches('script, style, template, noscript, nav, [hidden]')
        || el.style?.display === 'none' || el.style?.visibility === 'hidden') el.remove()
    const normalize = value => value.replace(/\s+/gu, '')
    if (normalize(fragment.textContent) !== normalize(text)) return false
    this.focusRange(range)

    // A WebView can report a loaded section before the iframe has a layout.
    // Wait for both text endpoints, never paint on a replaced document.
    const endpoints = [true, false].map(start => {
      const point = range.cloneRange()
      point.collapse(start)
      return point
    })
    const visible = () => Array.from(range.getClientRects()).some(r => r.width && r.height)
    for (let frame = 0; frame < 30; frame++) {
      if (visible() && endpoints.every(point => point.getClientRects().length)) break
      await new Promise(resolve => requestAnimationFrame(resolve))
      if (request !== this.#passageRequest ||
        !this.renderer.getContents().some(page => page.doc === content.doc)) return false
    }
    if (!visible()) return false

    // Fixed-layout pages have no annotation layer. Keep the temporary layer
    // separate from notes, search results and the active narration sentence.
    const overlayer = content.overlayer ?? new Overlayer(content.doc)
    const key = SEARCH_PREFIX + 'passage'
    overlayer.add(key, range, Overlayer.highlight, { color: '#39c5bb' })
    if (!content.overlayer) content.doc.documentElement.append(overlayer.element)
    const timer = setTimeout(() => this.#clearPassage?.(), 6000)
    this.#clearPassage = () => {
      clearTimeout(timer)
      overlayer.remove(key)
      if (!content.overlayer) overlayer.element.remove()
      this.#clearPassage = null
    }
    return true
  }
  async goToFraction(frac) {
    const [index, anchor] = this.#sectionProgress.getSection(frac)
    if (await this.renderer.goTo({ index, anchor }) === false) return false
    if (!(await this.verifiedLocation(index)).resolved) return false
    this.history.pushState({ fraction: frac })
    return true
  }
  async select(target) {
    try {
      const obj = await this.resolveNavigation(target)
      if (await this.renderer.goTo({ ...obj, select: true }) === false) return
      this.history.pushState(target)
    } catch (e) {
      console.error(e)
      console.error(`Could not go to ${target}`)
    }
  }
  deselect() {
    for (const { doc } of this.renderer.getContents())
      doc.defaultView.getSelection().removeAllRanges()
  }
  getSectionFractions() {
    const hrefList = this.#tocProgress?.ids ?? []
    return (this.#sectionProgress?.sectionFractions ?? [])
    // .map(x => x + Number.EPSILON)
      .map((fraction, index) => ({
        fraction,
        href: hrefList[index] ?? '',
        index
      }))
  }
  getProgressOf(index, range) {
    const tocItem = this.#tocProgress?.getProgress(index, range)
    const pageItem = this.#pageProgress?.getProgress(index, range)
    return { tocItem, pageItem }
  }
  async getTOCItemOf(target) {
    try {
      const { index, anchor } = await this.resolveNavigation(target)
      const doc = await this.book.sections[index].createDocument()
      const frag = anchor(doc)
      const isRange = frag instanceof Range
      const range = isRange ? frag : doc.createRange()
      if (!isRange) range.selectNodeContents(frag)
      return this.#tocProgress.getProgress(index, range)
    } catch (e) {
      console.error(e)
      console.error(`Could not get ${target}`)
    }
  }
  async prev(distance) {
    if (this.#readingFocus) return this.#readingFocus.move(-1)
    await this.renderer.prev(distance)
  }
  async next(distance) {
    if (this.#readingFocus) return this.#readingFocus.move(1)
    await this.renderer.next(distance)
  }
  goLeft() {
    return this.book.dir === 'rtl' ? this.next() : this.prev()
  }
  goRight() {
    return this.book.dir === 'rtl' ? this.prev() : this.next()
  }
  async * #searchSection(matcher, query, index) {
    const doc = await this.book.sections[index].createDocument()
    for (const { range, excerpt } of matcher(doc, query))
      yield { cfi: this.getCFI(index, range), excerpt }
  }
  async * #searchBook(matcher, query) {
    const { sections } = this.book
    for (const [index, { createDocument }] of sections.entries()) {
      const progress = (index + 1) / sections.length
      try {
        const doc = await createDocument()
        const subitems = Array.from(matcher(doc, query), ({ range, excerpt }) =>
          ({ cfi: this.getCFI(index, range), excerpt }))
        if (subitems.length) yield { index, subitems }
        yield { progress }
      } catch {
        // Keep later hits reachable, and let the caller mark partial results.
        yield { progress, failed: true }
      }
    }
  }
  async * search(opts) {
    this.clearSearch()
    const generation = this.#searchGeneration
    const { searchMatcher } = await import('./search.js')
    if (generation !== this.#searchGeneration) return
    const { query, index } = opts
    const matcher = searchMatcher(textWalker,
      { defaultLocale: this.language, ...opts })
    const iter = index != null
      ? this.#searchSection(matcher, query, index)
      : this.#searchBook(matcher, query)

    const list = []
    this.#searchResults.set(index, list)

    for await (const result of iter) {
      if (generation !== this.#searchGeneration) return
      if (result.subitems) {
        const list = result.subitems
          .map(({ cfi }) => ({ value: SEARCH_PREFIX + cfi }))
        this.#searchResults.set(result.index, list)
        for (const item of list) this.addAnnotation(item)
        yield {
          label: this.#tocProgress?.getProgress(result.index)?.label ?? '',
          subitems: result.subitems,
        }
      }
      else {
        if (result.cfi) {
          const item = { value: SEARCH_PREFIX + result.cfi }
          list.push(item)
          this.addAnnotation(item)
        }
        yield result
      }
    }
    yield 'done'
  }
  clearSearch() {
    this.#searchGeneration++
    for (const list of this.#searchResults.values())
      for (const item of list) this.deleteAnnotation(item)
    this.#searchResults.clear()
  }
  oldValue = null
  get currentContent() {
    const pages = this.renderer.getContents()
    // Fixed layouts may keep both sides of a spread and nearby scroll
    // rows mounted. The first iframe is not necessarily the active page.
    return this.isFixedLayout ? pages.find(page => page.index === this.renderer.index) : pages[0]
  }
  prepareNarration() {
    return this.#translator.prepareNarration(this.currentContent?.doc)
  }
  initTTS(stop) {
    // A renderer can finish switching documents before "relocate" arrives.
    // Bind every CFI and overlay to the document that owns the range.
    const { doc, index } = this.currentContent ?? {}
    if (!doc) { this.tts = null; return }
    if (stop)
      return this.#getOverlayer(index)?.overlayer.remove(this.oldValue)

    if (this.tts && this.tts.doc === doc) return;
    this.tts = new TTS(
      doc,
      textWalker,
      (range) => {
        const obj = this.#getOverlayer(index);
        let value = null;
        if (obj) {
          const { overlayer } = obj;
          if (this.oldValue) {
            overlayer.remove(this.oldValue);
          }
          value = this.getCFI(index, range);
          overlayer.add(value, range, Overlayer.highlight, { color: '#39c5bc83' });
          this.oldValue = value;
        }
        this.renderer.scrollToAnchor?.(range);
        this.focusRange(range)
        return value;
      },
      (range) => this.getCFI(index, range),
      rect => this.renderer.pageForRect?.(rect),
    );
  }
  startMediaOverlay() {
    const { index } = this.renderer.getContents()[0]
    return this.mediaOverlay.start(index)
  }
  
  setReadingFocus(enabled, labels) {
    if (enabled && !this.isFixedLayout) {
      if (this.#readingFocus) return true
      const focus = new ReadingFocus(this, labels)
      if (focus.open()) this.#readingFocus = focus
    } else {
      this.#readingFocus?.destroy()
      this.#readingFocus = null
    }
    return !!this.#readingFocus
  }

  focusRange(range) {
    this.#readingFocus?.follow(range)
  }

  setThoughtCounts(counts, label, visible = true) {
    if (!Object.keys(counts).length) {
      this.#thoughts?.destroy()
      this.#thoughts = null
      return
    }
    this.#thoughts ??= new ThoughtMarkers(this)
    this.#thoughts.set(counts, label, visible)
  }

  thoughtAnchors(cfi) {
    return this.#thoughts?.anchors(cfi) ?? []
  }

  adjustSelection(cfi, scope, measure) {
    const { index, anchor } = this.resolveCFI(cfi)
    const page = this.renderer.getContents().find(x => x.index === index)
    if (!page || typeof anchor !== 'function') return null
    const { doc } = page
    const range = sourceSelection(anchor(doc), scope)
    if (!range || range.collapsed) return null
    const text = sourceQuote(range)
    if (!text) return null
    const next = this.getCFI(index, range)
    const context = sourceSelection(range, 'paragraph')
    const result = { cfi: next, text, pos: measure?.(range), anchors: this.thoughtAnchors(next),
      contextText: context ? sourceQuote(context).slice(0, 2000) : text }
    const selection = doc.getSelection()
    doc.__anxAdjustedRange = range.cloneRange()
    selection.removeAllRanges()
    selection.addRange(range)
    this.focusRange(range)
    return result
  }

  // Translation control methods
  setTranslationMode(mode, resetCache, options) {
    if (options) this.#parallelOptions = options
    if (mode !== TranslationMode.PARALLEL || resetCache ||
        options && options.cachedOnly !== this.#parallel?.options.cachedOnly) {
      this.#parallel?.destroy()
      this.#parallel = null
    }
    const previous = this.getTranslationMode()
    if ((mode !== previous || resetCache) &&
        (mode === TranslationMode.TRANSLATION_ONLY || previous === TranslationMode.TRANSLATION_ONLY)) {
      // Translation-only replaces the actual text nodes. The old iterator's
      // ranges can collapse to nothing and incorrectly advance a chapter.
      this.initTTS(true)
      this.tts = null
    }
    const result = this.#translator.setTranslationMode(mode, resetCache, options)
    if (mode === TranslationMode.PARALLEL) {
      this.#parallel ??= new ParallelReader(this, this.#translator, this.#parallelOptions)
      if (options) this.#parallel.setStacked(options.stacked === true)
    }
    return result.then(() => {
      this.#thoughts?.relocate()
      this.#readingFocus?.relocate()
    })
  }
  
  getTranslationMode() {
    return this.#translator.getTranslationMode()
  }
  
  clearTranslations() {
    this.#translator.clearTranslations()
  }
}

customElements.define('foliate-view', View)
