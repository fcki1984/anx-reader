// Paint in the paginator's shadow tree. Changing the chapter DOM would disturb
// pagination, saved CFIs, selections, and the original/translation pairing.
const block = node => (node?.nodeType === 1 ? node : node?.parentElement)
  ?.closest('p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,dt,dd,figcaption,td,div')

const contains = (rect, x, y) => rect && x >= rect.left && x <= rect.right &&
  y >= rect.top && y <= rect.bottom

const caretAt = (doc, x, y) => {
  const caret = doc.caretPositionFromPoint?.(x, y)
  if (!caret) return doc.caretRangeFromPoint?.(x, y)
  const range = doc.createRange()
  range.setStart(caret.offsetNode, caret.offset)
  range.collapse(true)
  return range
}

export class ReadingFocus {
  #view
  #spot = document.createElement('div')
  #resize = new ResizeObserver(() => this.relocate())
  #range
  #frame
  #active
  constructor(view) {
    this.#view = view
    const { renderer } = view
    this.#spot.id = 'anx-reading-focus'
    this.#spot.hidden = true
    this.#spot.setAttribute('aria-hidden', 'true')
    this.#spot.style.cssText = `
      position:absolute; pointer-events:none; border-radius:9px;
      box-shadow:0 0 0 120vmax rgba(7,14,18,.30), inset 0 0 0 1px rgba(125,135,130,.32);
    `
    renderer.shadowRoot.append(this.#spot)
    renderer.shadowRoot.addEventListener('scroll', this.#onScroll, true)
    this.#resize.observe(renderer)
    this.relocate()
  }
  destroy() {
    this.#view.renderer.shadowRoot.removeEventListener('scroll', this.#onScroll, true)
    this.#resize.disconnect()
    cancelAnimationFrame(this.#frame)
    this.#spot.remove()
  }
  #onScroll = () => {
    // The paginator waits until momentum stops before updating its CFIs.
    // Track the middle paragraph during the gesture without computing a CFI.
    if (this.#view.renderer.scrolled) this.#range = null
    this.relocate()
  }
  relocate() {
    cancelAnimationFrame(this.#frame)
    this.#frame = requestAnimationFrame(() => this.#draw())
  }
  follow(range) {
    this.#range = range.cloneRange()
    this.#range.collapse(true)
    this.relocate()
  }
  handleClick(event) {
    const { target, clientX, clientY, currentTarget: doc } = event
    if (event.defaultPrevented || doc.__anxSuppressClick ||
        Date.now() - doc.__anxSelectionClearedAt < 50 ||
        target.closest?.('a,button,input,textarea,select,img,svg,[contenteditable]')) return false
    const frame = doc.defaultView.frameElement.getBoundingClientRect()
    const bounds = this.#view.renderer.readingBounds
    const x = frame.left + clientX, y = frame.top + clientY
    // The page edges, blank paper, and focused text retain the configured
    // page-turn/menu actions. Only a tap on dimmed text moves the light.
    if (x < bounds.left + 24 || x > bounds.right - 24 ||
        contains(this.#spot.getBoundingClientRect(), x, y)) return false
    const range = caretAt(doc, clientX, clientY)
    const caret = range?.getClientRects()[0]
    if (!caret || !block(range.startContainer)) return false
    const tolerance = Math.max(12, caret.height, caret.width)
    if (Math.abs(caret.left - clientX) > tolerance || Math.abs(caret.top - clientY) > tolerance)
      return false
    this.follow(range)
    return true
  }
  #draw() {
    const { renderer, lastLocation } = this.#view
    const doc = renderer.getContents()[0]?.doc
    const frame = doc?.defaultView?.frameElement?.getBoundingClientRect()
    if (!frame) {
      this.#spot.hidden = true
      return
    }
    const bounds = renderer.readingBounds
    const base = renderer.getBoundingClientRect()
    const visible = rect => rect.width && rect.height &&
      rect.right + frame.left > bounds.left && rect.left + frame.left < bounds.right &&
      rect.bottom + frame.top > bounds.top && rect.top + frame.top < bounds.bottom
    // A block can span pages or both columns. Pick one visible fragment,
    // never the bounding rectangle of all pages of that paragraph.
    let active, rect, caret
    const place = range => {
      if (range?.startContainer?.ownerDocument !== doc) return false
      active = block(range.startContainer)
      if (!active) return false
      caret = range.collapsed ? range.getClientRects()[0] : null
      const fragments = Array.from(active.getClientRects()).filter(visible)
      rect = caret && fragments.find(r => contains(r, caret.left, caret.top)) || fragments[0]
      return !!rect
    }
    if (!place(this.#range)) {
      this.#range = null
      // The first visible range can start on a chapter wrapper or a blank
      // line. Probe just the current viewport, independent of chapter size.
      if (renderer.scrolled || !place(lastLocation?.range)) {
        const x = bounds.left + bounds.width * .5 - frame.left
        for (const fraction of [.5, .4, .6, .2, .8]) {
          const y = bounds.top + bounds.height * fraction - frame.top
          if (place(caretAt(doc, x, y))) break
        }
      }
    }
    if (this.#active !== active) {
      if (this.#active) this.#resize.unobserve(this.#active)
      if (active) this.#resize.observe(active)
      this.#active = active
    }
    this.#spot.hidden = !rect
    if (!rect) return
    const style = doc.defaultView.getComputedStyle(active)
    const vertical = style.writingMode.startsWith('vertical')
    const line = parseFloat(style.lineHeight) || parseFloat(style.fontSize) * 1.4
    const extent = (start, end, lower, upper, center, inline) => {
      start = Math.max(start, lower)
      end = Math.min(end, upper)
      // A wall of text may fill a whole page. Keep several lines in focus
      // and allow the reader to tap farther down in the same paragraph.
      if (!inline && end - start > Math.max(line * 4, (upper - lower) * .60)) {
        const size = line * 3
        start = Math.max(start, Math.min(end - size, (center ?? start) - size / 2))
        end = start + size
      }
      const pad = inline ? 8 : 3
      return [start - pad, end - start + pad * 2]
    }
    const [left, width] = extent(rect.left + frame.left, rect.right + frame.left,
      bounds.left, bounds.right, caret && caret.left + caret.width / 2 + frame.left, !vertical)
    const [top, height] = extent(rect.top + frame.top, rect.bottom + frame.top,
      bounds.top, bounds.bottom, caret && caret.top + caret.height / 2 + frame.top, vertical)
    Object.assign(this.#spot.style, {
      left: left - base.left + 'px', top: top - base.top + 'px',
      width: width + 'px', height: height + 'px',
    })
  }
}
