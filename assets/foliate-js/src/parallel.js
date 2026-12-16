import { sentenceRanges } from './sentence.js'
import { Overlayer } from './overlayer.js'

// The translation lives in the reader's shadow root, never in the EPUB.
const css = `
:host { display: block; position: relative; height: 100%; }
foliate-paginator[parallel] { width: 50%; }
foliate-paginator[stacked] { height: 54%; }
#anx-parallel.stacked {
  inset:54% 0 0; border-width:1px 0 0; padding:0 clamp(10px, 3vw, 22px) var(--bottom);
}
.stacked header { font-size: 13px; }
.stacked main { padding-bottom: 4px; }
#anx-parallel.stacked main button[aria-current="true"] { background: rgba(57,175,141,.15);
  box-shadow: inset 3px 0 #39a48a; }
#anx-parallel {
  position: absolute; z-index: 3; box-sizing: border-box;
  overflow: hidden; display: flex; flex-direction: column;
  background: #faf9f5; color: #23332d; line-height: 1.65;
  border: 1px solid rgba(126,135,130,.26);
}
#anx-parallel[hidden], button[hidden] { display: none }
#anx-parallel.wide {
  inset: 0 0 0 50%; padding: var(--top) clamp(10px, 2vw, 36px) var(--bottom);
  border-width: 0 0 0 1px;
}
#anx-parallel:not(.wide):not(.stacked) {
  left: 12px; right: 12px; bottom: var(--bottom); max-height: 42%;
  padding: 2px 12px 10px; border-radius: 18px; box-shadow: 0 5px 26px #0002;
}
#anx-parallel.above:not(.wide):not(.stacked) { top: var(--top); bottom: auto }
header { display: flex; align-items: center; flex-shrink: 0; padding-left: 9px;
  font: 600 14px/1.3 system-ui, sans-serif; letter-spacing: .04em; }
header span { flex: 1; opacity: .78 }
button { border: 0; font: inherit; color: inherit; background: transparent;
  cursor: pointer; min-height: 42px; min-width: 42px; border-radius: 9px }
header button { font: 22px system-ui, sans-serif }
main { overflow-y: auto; overscroll-behavior: contain; scrollbar-width: thin; }
main button { display: block; width: 100%; padding: .38em .55em;
  text-align: start; overflow-wrap: anywhere; white-space: pre-wrap; }
.wide main button[aria-current="true"] { background: rgba(57,175,141,.15);
  box-shadow: inset 3px 0 #39a48a; }
main button[data-state] { font-size: .88em; opacity: .72 }
main button[data-state="retry"] { text-decoration: underline; text-underline-offset: .2em }
@media (hover: hover) { button:hover { background: rgba(111,144,131,.11) } }
`

const same = (a, b) => a && b && a.range.startContainer === b.range.startContainer &&
  a.range.startOffset === b.range.startOffset && a.text === b.text
const key = 'foliate-search:parallel'

export class ParallelReader {
  #view
  #translator
  #style = document.createElement('style')
  #panel = document.createElement('aside')
  #list = document.createElement('main')
  #close = document.createElement('button')
  #resize = new ResizeObserver(() => this.#layout())
  #timer
  #entries = []
  #selected
  #overlayer
  #cache = new Map()
  #pending = new Set()
  wide = false
  stacked = false
  get split() { return this.stacked || this.wide }

  setStacked(enabled) {
    if (enabled === this.options.stacked) return
    this.options = { ...this.options, stacked: enabled }
    this.#layout()
  }

  constructor(view, translator, options = {}) {
    this.#view = view
    this.#translator = translator
    this.options = options
    this.#style.textContent = css
    this.#panel.id = 'anx-parallel'
    this.#panel.hidden = true
    const header = document.createElement('header')
    const title = document.createElement('span')
    title.textContent = options.title ?? ''
    const menu = document.createElement('button')
    menu.textContent = '☰'
    menu.setAttribute('aria-label', options.menu ?? 'Menu')
    menu.onclick = () => window.flutter_inappwebview.callHandler('parallelMenu')
    this.#close.textContent = '×'
    this.#close.setAttribute('aria-label', options.close ?? 'Close')
    this.#close.onclick = () => {
      if (this.stacked) window.flutter_inappwebview.callHandler('parallelReturnTap')
      else this.#clear()
    }
    header.append(title, menu, this.#close)
    this.#panel.append(header, this.#list)
    view.shadowRoot.append(this.#style, this.#panel)
    this.#resize.observe(view)
    this.#layout()
  }

  #layout() {
    const { clientWidth: width, clientHeight: height, renderer } = this.#view
    const wide = !this.#view.isFixedLayout && width >= 600 && (width > height || width >= 800)
    const stacked = !wide && !this.#view.isFixedLayout && this.options.stacked === true
    if (this.wide !== wide || this.stacked !== stacked) {
      this.stacked = stacked
      renderer.toggleAttribute('stacked', stacked)
      this.#panel.classList.toggle('stacked', stacked)
      this.#panel.classList.remove('above')
      this.#close.setAttribute('aria-label', stacked ? this.options.returnTap ?? 'Tap to translate' : this.options.close ?? 'Close')
      this.wide = wide
      renderer.toggleAttribute('parallel', wide)
      this.#panel.classList.toggle('wide', wide)
      this.#close.hidden = wide
      if (!this.split && !this.#selected) this.#clear()
      // Keep the passage that was being inspected on screen during reflow.
      if (this.#selected?.range.startContainer.isConnected && !renderer.scrolled)
        renderer.scrollToAnchor(this.#selected.range)
    }
    this.relocate()
  }

  #theme(doc) {
    const { renderer } = this.#view
    const style = this.#panel.style
    const body = doc.defaultView.getComputedStyle(doc.body)
    style.color = body.color
    style.fontSize = body.fontSize
    style.fontFamily = body.fontFamily
    const background = renderer.getAttribute('background-color') ?? ''
    style.backgroundColor = background.startsWith('#') ? background.slice(0, 7) : background
    for (const edge of ['top', 'bottom']) {
      const px = parseFloat(renderer.getAttribute(edge + '-margin')) || 0
      style.setProperty('--' + edge, Math.max(this.split ? 6 : 12, px) + 'px')
    }
  }

  #visible(doc) {
    const { renderer } = this.#view
    const bounds = renderer.readingBounds ?? renderer.getBoundingClientRect()
    const frame = doc.defaultView.frameElement.getBoundingClientRect()
    return r => r.width > 0 && r.height > 0 &&
      r.right + frame.left > bounds.left && r.left + frame.left < bounds.right &&
      r.bottom + frame.top > bounds.top && r.top + frame.top < bounds.bottom
  }

  relocate() {
    clearTimeout(this.#timer)
    this.#timer = setTimeout(() => {
      this.#timer = null
      const { renderer, lastLocation } = this.#view
      if (!this.split) {
        const doc = this.#selected?.range.startContainer.ownerDocument
        if (!doc) return
        if (!doc.defaultView?.frameElement ||
            !Array.from(this.#selected.range.getClientRects()).some(this.#visible(doc)))
          this.#clear()
        else this.#show([this.#selected], doc)
        return
      }
      const doc = renderer.getContents()[0]?.doc
      if (!doc?.defaultView?.frameElement) return
      const visible = this.#visible(doc)
      const entries = []
      const range = lastLocation?.range
      for (const p of this.#translator.paragraphs) {
        if (p.ownerDocument !== doc ||
            range && range.startContainer.ownerDocument === doc && !range.intersectsNode(p) ||
            !Array.from(p.getClientRects()).some(visible) ||
            doc.defaultView.getComputedStyle(p).visibility !== 'visible') continue
        for (const entry of sentenceRanges(p))
          if (Array.from(entry.range.getClientRects()).some(visible)) entries.push(entry)
      }
      this.#show(entries, doc)
    }, 120)
  }

  handleClick(event) {
    const { target, clientX, clientY, currentTarget: doc } = event
    if (event.defaultPrevented || doc.__anxSuppressClick ||
        Date.now() - doc.__anxSelectionClearedAt < 50 ||
        target.closest?.('a, button, input, textarea, select, img, svg, [contenteditable]')) return false
    const paragraph = this.#translator.paragraphAt(target)
    if (!paragraph) return false
    for (const entry of sentenceRanges(paragraph)) {
      if (!Array.from(entry.range.getClientRects()).some(r =>
        clientX >= r.left && clientX < r.right && clientY >= r.top && clientY < r.bottom)) continue
      if (this.split) {
        const match = this.#entries.find(item => same(item, entry))
        if (match) this.#select(match)
        else {
          this.#selected = entry
          this.relocate()
        }
      } else {
        this.#selected = entry
        this.#show([entry], doc)
      }
      return true
    }
    return false
  }

  #show(entries, doc) {
    this.#theme(doc)
    this.#panel.hidden = false
    const selected = entries.find(item => same(this.#selected, item))
    const unchanged = entries.length === this.#entries.length &&
      entries.every((item, i) => same(item, this.#entries[i]))
    if (!unchanged || !entries.length) {
      this.#entries = entries
      this.#list.replaceChildren()
      this.#list.scrollTop = 0
      if (!entries.length) this.#list.textContent = this.options.empty ?? ''
      for (const entry of entries) {
        const button = entry.button = document.createElement('button')
        button.dir = 'auto'
        button.onclick = () => {
          this.#select(entry)
          if (button.dataset.state === 'retry') this.#request([entry])
        }
        this.#list.append(button)
        this.#render(entry)
      }
    }
    this.#pump()
    const current = this.#entries.find(item => same(item, selected))
    if (current || !unchanged) this.#select(current)
  }

  #select(entry) {
    this.#overlayer?.remove(key)
    this.#selected?.button?.removeAttribute('aria-current')
    this.#selected = entry
    if (!entry) return
    this.#view.focusRange(entry.range)
    const doc = entry.range.startContainer.ownerDocument
    this.#overlayer = this.#view.renderer.getContents().find(x => x.doc === doc)?.overlayer
    this.#overlayer?.add(key, entry.range, Overlayer.highlight, { color: '#46c4a0', interactive: false })
    entry.button.setAttribute('aria-current', 'true')
    if (this.split) {
      const rect = entry.button.getBoundingClientRect(), list = this.#list.getBoundingClientRect()
      if (rect.top < list.top || rect.bottom > list.bottom)
        this.#list.scrollTop += rect.top - list.top - 8
    } else {
      const frame = doc.defaultView.frameElement.getBoundingClientRect()
      const rect = Array.from(entry.range.getClientRects()).find(this.#visible(doc))
      const view = this.#view.getBoundingClientRect()
      this.#panel.classList.toggle('above', rect?.top + frame.top > view.top + view.height / 2)
    }
  }

  #render({ button, text }) {
    const line = this.#cache.get(text)
    button.hidden = line?.removed === true
    if (button.hidden) {
      button.textContent = ''
      delete button.dataset.state
    } else if (line) {
      delete button.dataset.state
      button.textContent = line
    } else {
      const state = !this.#cache.has(text) ? 'loading' : this.options.cachedOnly ? 'uncached' : 'retry'
      button.dataset.state = state
      button.textContent = this.options[state] ?? '…'
    }
  }

  #pump() {
    // At most one page batch in flight. If the reader turns the page while
    // waiting, the next batch comes from the new page, not the old queue.
    if (this.#pending.size || (this.#timer && (this.split || this.#entries.length > 1))) return
    const missing = this.#entries.filter(e => !this.#cache.has(e.text))
    if (missing.length) this.#request(missing.slice(0, 8))
  }

  async #request(entries) {
    const texts = [...new Set(entries.map(e => e.text))]
    for (const text of texts) {
      this.#cache.delete(text)
      this.#pending.add(text)
    }
    for (const e of entries) this.#render(e)
    let result
    try {
      result = await window.flutter_inappwebview.callHandler('translateParallel', texts)
    } catch (_) { /* Show a local retry, never fan out automatically. */ }
    if (!this.#panel.isConnected) return
    texts.forEach((text, i) => {
      this.#pending.delete(text)
      const value = Array.isArray(result) && result.length === texts.length ? result[i] : null
      this.#cache.set(text, value?.removed === true || typeof value === 'string' && value.trim() ? value : null)
    })
    for (const entry of this.#entries) if (texts.includes(entry.text)) this.#render(entry)
    // Keep only recent pages in memory. Persisted AI entries are managed by Flutter.
    if (this.#cache.size > 256) {
      const visible = new Set(this.#entries.map(e => e.text))
      for (const text of this.#cache.keys()) {
        if (this.#cache.size <= 192) break
        if (!visible.has(text)) this.#cache.delete(text)
      }
    }
    this.#pump()
  }

  #clear() {
    this.#select(null)
    this.#entries = []
    this.#overlayer = null
    this.#list.replaceChildren()
    this.#panel.hidden = true
  }

  destroy() {
    clearTimeout(this.#timer)
    this.#resize.disconnect()
    this.#clear()
    this.#panel.remove()
    this.#style.remove()
    this.#view.renderer.removeAttribute('parallel')
    this.#view.renderer.removeAttribute('stacked')
  }
}
