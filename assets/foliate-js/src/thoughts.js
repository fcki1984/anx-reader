// The book document must remain untouched. Text offsets are shared by CFIs,
// narration, selections and translations, including when a paragraph wraps.
const paragraph = range => {
  const node = range.startContainer
  const el = node.nodeType === 1 ? node : node.parentElement
  return el?.closest('p,li,blockquote,h1,h2,h3,h4,h5,h6,dt,dd,div') ?? el
}

function lastLine(el) {
  const doc = el.ownerDocument
  const walker = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT)
  let last
  for (let node = walker.nextNode(); node; node = walker.nextNode())
    if (node.data.trim() && !node.parentElement.closest('[data-translation-mark], [hidden], script, style'))
      last = node
  if (!last) return
  const range = doc.createRange()
  // A chapter can be a single paragraph spanning hundreds of pages.
  // Measure only its final character, without splitting a surrogate pair.
  const end = last.data.trimEnd().length
  const trail = last.data.charCodeAt(end - 1)
  const pair = end > 1 && trail >= 0xdc00 && trail <= 0xdfff &&
    last.data.codePointAt(end - 2) > 0xffff
  range.setStart(last, end - (pair ? 2 : 1))
  range.setEnd(last, end)
  const rects = range.getClientRects()
  return rects[rects.length - 1]
}

export class ThoughtMarkers {
  #view
  #bySection = new Map()
  #root = document.createElement('div')
  #style = document.createElement('style')
  #resize = new ResizeObserver(() => this.relocate())
  #frame
  #label
  #visible
  constructor(view) {
    this.#view = view
    this.#style.textContent = `
      :host { display: block; position: relative; height: 100%; }
      #anx-thoughts { position:absolute; inset:0; pointer-events:none; overflow:hidden; }
      #anx-thoughts button { position:absolute; transform:translateY(-50%); pointer-events:auto;
        border:1px solid currentColor; border-radius:7px 7px 7px 2px; padding:0 3px;
        min-width:20px; font:500 12px/17px system-ui; opacity:.78;
        background:transparent; cursor:pointer; touch-action:manipulation; }
      #anx-thoughts button::before { content:""; position:absolute; inset:-5px -4px; }
    `
    this.#root.id = 'anx-thoughts'
    view.shadowRoot.append(this.#style, this.#root)
    this.#resize.observe(view.renderer)
  }
  destroy() {
    this.#resize.disconnect()
    cancelAnimationFrame(this.#frame)
    this.#root.remove()
    this.#style.remove()
  }
  set(counts, label, visible) {
    this.#bySection.clear()
    this.#label = label
    this.#visible = visible
    for (const [cfi, count] of Object.entries(counts)) {
      try {
        const { index, anchor } = this.#view.resolveCFI(cfi)
        if (!this.#bySection.has(index)) this.#bySection.set(index, [])
        this.#bySection.get(index).push({ anchor, cfi, count })
      } catch { /* An old location can belong to a different edition. */ }
    }
    // Reloading after an edit should not change the default quote or draft.
    for (const entries of this.#bySection.values())
      entries.sort((a, b) => a.cfi.localeCompare(b.cfi))
    this.relocate()
  }
  #groups({ doc, index }) {
    const groups = new Map()
    for (const entry of this.#bySection.get(index) ?? []) {
      try {
        const el = paragraph(entry.anchor(doc))
        if (!el) continue
        if (!groups.has(el)) groups.set(el, [])
        groups.get(el).push(entry)
      } catch { /* Skip just this unresolved anchor. */ }
    }
    return groups
  }
  anchors(cfi) {
    const { index, anchor } = this.#view.resolveCFI(cfi)
    const page = this.#view.renderer.getContents().find(x => x.index === index)
    if (!page) return []
    const el = paragraph(anchor(page.doc))
    return this.#groups(page).get(el)?.map(entry => entry.cfi) ?? []
  }
  relocate() {
    cancelAnimationFrame(this.#frame)
    this.#root.replaceChildren()
    if (this.#visible) this.#frame = requestAnimationFrame(() => this.#draw())
  }
  #draw() {
    const { renderer } = this.#view
    const bounds = renderer.readingBounds ?? renderer.getBoundingClientRect()
    const base = this.#root.getBoundingClientRect()
    for (const page of renderer.getContents()) {
      const frame = page.doc?.defaultView?.frameElement?.getBoundingClientRect()
      if (!frame) continue
      for (const [el, entries] of this.#groups(page)) {
        const rect = lastLine(el)
        if (!rect?.height || !rect.width) continue
        const style = getComputedStyle(el)
        const rtl = style.direction === 'rtl'
        const end = frame.left + (rtl ? rect.left : rect.right)
        const y = frame.top + rect.top + rect.height / 2
        if (end < bounds.left || end > bounds.right || y < bounds.top || y > bounds.bottom) continue
        const button = document.createElement('button')
        const count = entries.reduce((sum, e) => sum + e.count, 0)
        button.textContent = count > 99 ? '99+' : String(count)
        button.setAttribute('aria-label', this.#label + ' ' + count)
        button.style.color = style.color
        button.style.top = y - base.top + 'px'
        this.#root.append(button)
        // Prefer whitespace at the end of the line. Never cover the last word.
        const width = button.offsetWidth
        const left = rtl ? end - width - 6 : end + 6
        const x = Math.max(base.left, Math.min(left, base.right - width))
        if (rtl ? x + width > end : x < end) {
          // On justified text the margin may only fit a narrow tab.
          // Keep the full count in the accessibility label and in the sheet.
          button.style.cssText += ';min-width:0;width:5px;height:15px;padding:0;background:currentColor;font-size:0'
          button.style.left = (rtl ? 0 : base.width - 5) + 'px'
        } else button.style.left = x - base.left + 'px'
        button.addEventListener('click', event => {
          event.stopPropagation()
          window.flutter_inappwebview?.callHandler('onThoughtClick', entries[0].cfi)
        })
      }
    }
  }
}
