// The book document must remain untouched. Text offsets are shared by CFIs,
// narration, selections and translations, including when a paragraph wraps.
// Work backwards from the end boundary, including selections that end
// between elements. Never measure the entire range of a long selection.
function lastCharacter(range) {
  const { endContainer, endOffset } = range
  const doc = endContainer.ownerDocument
  const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_TEXT)
  let node = endContainer
  if (node.nodeType === Node.ELEMENT_NODE && endOffset > 0) {
    node = node.childNodes[endOffset - 1]
    while (node.lastChild) node = node.lastChild
  }
  walker.currentNode = node
  if (node.nodeType !== Node.TEXT_NODE) node = walker.previousNode()
  for (; node && range.intersectsNode(node); node = walker.previousNode()) {
    if (node.parentElement.closest('[data-translation-mark], [hidden], script, style')) continue
    const limit = node === endContainer ? endOffset : node.length
    const end = node.data.slice(0, limit).trimEnd().length
    if (!end || node === range.startContainer && end <= range.startOffset && !range.collapsed) continue
    const pair = end > 1 && node.data.codePointAt(end - 2) > 0xffff
    const tail = doc.createRange()
    tail.setStart(node, end - (pair ? 2 : 1))
    tail.setEnd(node, end)
    const rects = tail.getClientRects()
    const rect = rects[rects.length - 1]
    if (!rect?.height || !rect.width) continue
    const el = node.parentElement
    const block = el.closest('p,li,blockquote,h1,h2,h3,h4,h5,h6,dt,dd,div,pre')
    let next = node
    while (next !== block && !next.nextSibling && next.parentElement) next = next.parentElement
    const inline = end < node.length || next !== block && next.nextSibling != null
    return { rect, el, inline }
  }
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
      #anx-thoughts { position:absolute; inset:0; pointer-events:none; overflow:hidden;
        user-select:none; -webkit-user-select:none; }
      #anx-thoughts button { position:absolute; transform:translateY(-50%); pointer-events:auto;
        border:1px solid currentColor; border-radius:7px 7px 7px 2px; padding:0 3px;
        min-width:20px; font:500 12px/17px system-ui; opacity:.78;
        background:transparent; cursor:pointer; touch-action:manipulation; }
      #anx-thoughts button.inline { min-width:14px; padding:0 2px; font:600 10px/12px system-ui; }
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
      // TOC discussions have their own badges. Do not combine a volume
      // and its first chapter into one selection marker at the same spot.
      if (cfi.includes(';vnd.anx.toc=')) continue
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
        const range = entry.anchor(doc)
        // Canonicalize aliases, but keep both boundaries in the key. Even
        // selections ending at the same character can be different threads.
        const key = this.#view.getCFI(index, range)
        if (!groups.has(key)) groups.set(key, { range, entries: [] })
        groups.get(key).entries.push(entry)
      } catch { /* Skip just this unresolved anchor. */ }
    }
    return groups
  }
  anchors(cfi) {
    const { index, anchor } = this.#view.resolveCFI(cfi)
    const page = this.#view.renderer.getContents().find(x => x.index === index)
    if (!page) return []
    const key = this.#view.getCFI(index, anchor(page.doc))
    return this.#groups(page).get(key)?.entries.map(entry => entry.cfi) ?? []
  }
  syncSelection() {
    // Keep drag handles in the book iframe. A button (including its enlarged
    // hit area) in the parent document must not take over a text selection.
    const selecting = this.#view.renderer.getContents().some(({ doc }) =>
      doc?.getSelection()?.type === 'Range')
    this.#root.style.visibility = selecting ? 'hidden' : ''
  }
  relocate() {
    cancelAnimationFrame(this.#frame)
    this.#root.replaceChildren()
    if (this.#visible) this.#frame = requestAnimationFrame(() => this.#draw())
  }
  #draw() {
    this.syncSelection()
    const { renderer } = this.#view
    const bounds = renderer.readingBounds ?? renderer.getBoundingClientRect()
    const base = this.#root.getBoundingClientRect()
    const placed = []
    for (const page of renderer.getContents()) {
      const frame = page.doc?.defaultView?.frameElement?.getBoundingClientRect()
      if (!frame) continue
      for (const { range, entries } of this.#groups(page).values()) {
        const tail = lastCharacter(range)
        if (!tail) continue
        const { rect, el, inline } = tail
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
        this.#root.append(button)
        // Use the line gap for mid-sentence posts. Shifting the book text to
        // make room would change pagination and invalidate saved positions.
        const room = rtl ? end - base.left : base.right - end
        const raised = inline || room < button.offsetWidth + 6
        if (raised) button.classList.add('inline')
        const width = button.offsetWidth
        const height = button.offsetHeight
        const top = Math.max(base.top, Math.min(base.bottom - height,
          raised ? frame.top + rect.top - height + 2 : y - height / 2))
        const preferred = raised ? end - width / 2 : rtl ? end - width - 6 : end + 6
        const left = Math.max(base.left, Math.min(preferred, base.right - width))
        // Same end, different starts. Keep both buttons independently tappable.
        let x = left
        const overlaps = x => placed.some(p => p.top < top + height && p.bottom > top &&
          p.left < x + width + 2 && p.right > x - 2)
        for (let d = width + 3; overlaps(x) && d < base.width; d += width + 3) {
          if (left + d + width <= base.right && !overlaps(left + d)) x = left + d
          else if (left - d >= base.left && !overlaps(left - d)) x = left - d
        }
        placed.push({ left: x, right: x + width, top, bottom: top + height })
        button.style.top = top + height / 2 - base.top + 'px'
        button.style.left = x - base.left + 'px'
        button.addEventListener('click', event => {
          event.stopPropagation()
          window.flutter_inappwebview?.callHandler('onThoughtClick', entries[0].cfi)
        })
      }
    }
  }
}
