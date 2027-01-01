import { startPageCurl, startChapterSlide } from './page-curl.js'

const foldDuration = 340

// Only the current motion is allowed to write frames. Interrupting one also
// resolves its promise, even if the WebView stops delivering animation frames.
const animate = (motion, from, to, duration, paint) => new Promise(resolve => {
  let start, frame
  motion.finish = () => {
    cancelAnimationFrame(frame)
    resolve(true)
  }
  motion.cancel = () => {
    cancelAnimationFrame(frame)
    resolve(false)
  }
  const step = now => {
    start ??= now
    const t = Math.min(1, (now - start) / duration)
    paint(from + (to - from) * Math.sin(t * Math.PI / 2))
    if (t < 1) frame = requestAnimationFrame(step)
    else resolve(true)
  }
  frame = requestAnimationFrame(step)
})

// collapsed range doesn't return client rects sometimes (or always?)
// try make get a non-collapsed range or element
const uncollapse = range => {
  if (!range?.collapsed) return range
  const { endOffset, endContainer } = range
  if (endContainer.nodeType === 1) return endContainer
  if (endOffset + 1 < endContainer.length) range.setEnd(endContainer, endOffset + 1)
  else if (endOffset > 1) range.setStart(endContainer, endOffset - 1)
  else return endContainer.parentNode
  return range
}

const makeRange = (doc, node, start, end = start) => {
  const range = doc.createRange()
  range.setStart(node, start)
  range.setEnd(node, end)
  return range
}

// use binary search to find an offset value in a text node
const bisectNode = (doc, node, cb, start = 0, end = node.nodeValue.length) => {
  if (end - start === 1) {
    const result = cb(makeRange(doc, node, start), makeRange(doc, node, end))
    return result < 0 ? start : end
  }
  const mid = Math.floor(start + (end - start) / 2)
  const result = cb(makeRange(doc, node, start, mid), makeRange(doc, node, mid, end))
  return result < 0 ? bisectNode(doc, node, cb, start, mid)
    : result > 0 ? bisectNode(doc, node, cb, mid, end) : mid
}

const { SHOW_ELEMENT, SHOW_TEXT, SHOW_CDATA_SECTION,
  FILTER_ACCEPT, FILTER_REJECT, FILTER_SKIP } = NodeFilter

const filter = SHOW_ELEMENT | SHOW_TEXT | SHOW_CDATA_SECTION

const getVisibleRange = (doc, start, end, mapRect) => {
  // first get all visible nodes
  const acceptNode = node => {
    const name = node.localName?.toLowerCase()
    // ignore all scripts, styles, and their children
    if (name === 'script' || name === 'style') return FILTER_REJECT
    if (node.nodeType === 1) {
      if (doc.defaultView.getComputedStyle(node).display === 'none') return FILTER_REJECT
      if (node.hasAttribute('data-anx-translation-position') ||
        node.hasAttribute('data-anx-layout-break')) return FILTER_REJECT
      const { left, right } = mapRect(node.getBoundingClientRect())
      // no need to check child nodes if it's completely out of view
      if (right < start || left > end) return FILTER_REJECT
      // elements must be completely in view to be considered visible
      // because you can't specify offsets for elements
      if (left >= start && right <= end) return FILTER_ACCEPT
      // TODO: it should probably allow elements that do not contain text
      // because they can exceed the whole viewport in both directions
      // especially in scrolled mode
    } else {
      if (doc.defaultView.getComputedStyle(node.parentElement).display === 'none') return FILTER_REJECT
      // ignore empty text nodes
      if (!node.nodeValue?.trim()) return FILTER_REJECT
      // create range to get rect
      const range = doc.createRange()
      range.selectNodeContents(node)
      const { left, right } = mapRect(range.getBoundingClientRect())
      // it's visible if any part of it is in view
      if (right >= start && left <= end) return FILTER_ACCEPT
    }
    return FILTER_SKIP
  }
  if (!doc) return
  const walker = doc.createTreeWalker(doc.body, filter, { acceptNode })
  const nodes = []
  for (let node = walker.nextNode(); node; node = walker.nextNode())
    nodes.push(node)

  // A page can contain only translated text. Keep its owning source paragraph
  // as the progress anchor so hiding translations later restores the same
  // passage instead of falling back to the start of the chapter.
  if (!nodes.length) {
    const translated = Array.from(doc.querySelectorAll('[data-anx-translation-position]'))
      .find(node => {
        const { left, right } = mapRect(node.getBoundingClientRect())
        return right >= start && left <= end
      })
    const owner = translated?.parentElement
    if (owner) nodes.push(owner)
  }

  // Chromium reports BR boxes relative to the first column of their
  // block, even when the adjacent text is many pages away. Only anchor
  // to a line break on pages with no other visible content.
  const content = nodes.filter(node => node.localName !== 'br')
  const visible = content.length ? content : nodes
  const from = visible[0] ?? doc.body
  const to = visible[visible.length - 1] ?? from

  // find the offset at which visibility changes
  const startOffset = from.nodeType === 1 ? 0
    : bisectNode(doc, from, (a, b) => {
      const p = mapRect(a.getBoundingClientRect())
      const q = mapRect(b.getBoundingClientRect())
      if (p.right < start && q.left > start) return 0
      return q.left > start ? -1 : 1
    })
  const endOffset = to.nodeType === 1 ? 0
    : bisectNode(doc, to, (a, b) => {
      const p = mapRect(a.getBoundingClientRect())
      const q = mapRect(b.getBoundingClientRect())
      if (p.right < end && q.left > end) return 0
      return q.left > end ? -1 : 1
    })

  const range = doc.createRange()
  range.setStart(from, startOffset)
  range.setEnd(to, endOffset)
  return range
}

const getDirection = doc => {
  const { defaultView } = doc
  const { writingMode, direction } = defaultView.getComputedStyle(doc.body)
  const vertical = writingMode === 'vertical-rl'
    || writingMode === 'vertical-lr'
  const rtl = doc.body.dir === 'rtl'
    || direction === 'rtl'
    || doc.documentElement.dir === 'rtl'
  return { vertical, rtl, writingMode }
}

// const getBackground = doc => {
//   const bodyStyle = doc.defaultView.getComputedStyle(doc.body)
//   return bodyStyle.backgroundColor === 'rgba(0, 0, 0, 0)'
//     && bodyStyle.backgroundImage === 'none'
//     ? doc.defaultView.getComputedStyle(doc.documentElement).background
//     : bodyStyle.background
// }
const getBackground = (bgimgUrl) => {
  let bg
  if (bgimgUrl === 'none') {
    bg = `none`
  } else {
    bg = `url(${bgimgUrl})`
  }
  return bg
}

const applyBackground = (el, bgimgUrl, blur, opacity, fit) => {
  el.style.background = getBackground(bgimgUrl)
  el.style.backgroundPosition = 'center center'
  el.style.backgroundRepeat = 'no-repeat'
  el.style.backgroundAttachment = 'scroll'
  el.style.backgroundSize = fit === 'stretch' ? '100% 100%' : 'cover'
  el.style.filter = (blur && blur > 0) ? `blur(${blur}px)` : ''
  el.style.opacity = (opacity != null) ? opacity : 1
  // Expand the background element beyond its grid cell when blur is active so
  // the blurred edges are not clipped by the parent overflow:hidden boundary.
  if (blur && blur > 0) {
    const expand = `${blur * 2}px`
    el.style.margin = `-${expand}`
    el.style.width = `calc(100% + ${expand} * 2)`
    el.style.height = `calc(100% + ${expand} * 2)`
    // Keep the visual fill identical to the unblurred state; only the
    // element bounds expand so blurred edges can bleed outside the viewport.
  } else {
    el.style.margin = ''
    el.style.width = ''
    el.style.height = ''
  }
}

const makeMarginals = (length, part) => Array.from({ length }, () => {
  const div = document.createElement('div')
  const child = document.createElement('div')
  div.append(child)
  child.setAttribute('part', part)
  return div
})

const setStylesImportant = (el, styles) => {
  const { style } = el
  for (const [k, v] of Object.entries(styles)) style.setProperty(k, v, 'important')
}

// A chapter made from thousands of text/BR siblings can take minutes to
// paint in Chromium as a single fragmented inline formatting context.
// End that context at an existing hard break. Keep every original text
// node and BR in place, including the empty lines in a BR pair.
const boundInlineLayout = doc => {
  const breaks = doc.body.querySelectorAll('br')
  if (breaks.length < 512) return
  const byParent = new Map()
  for (const br of breaks) {
    const parent = br.parentElement
    if (!byParent.has(parent)) byParent.set(parent, [])
    byParent.get(parent).push(br)
  }
  for (const siblings of byParent.values()) {
    if (siblings.length < 512) continue
    for (let i = 127; i < siblings.length - 1; i += 128) {
      const spacer = doc.createElement('span')
      spacer.setAttribute('data-anx-layout-break', '')
      spacer.setAttribute('aria-hidden', 'true')
      spacer.style.cssText = 'all: unset !important; display: block !important; ' +
        'height: 0 !important; width: 0 !important; overflow: hidden !important'
      siblings[i].after(spacer)
    }
  }
}

class View {
  #observer = new ResizeObserver(() => this.scheduleExpand())
  #expandFrame
  #endLoad
  #viewport = document.createElement('div')
  #destroyed = false
  #element = document.createElement('div')
  #iframe = document.createElement('iframe')
  #contentRange = document.createRange()
  #overlayer
  #vertical = false
  #rtl = false
  #writingMode = 'horizontal-ltr'
  #column = true
  #size
  #layout = {}
  constructor({ onExpand }) {
    // A prepared chapter has its own clipped viewport. Switching it to
    // display:contents keeps the live iframe (and all Range objects) intact.
    this.#viewport.className = 'prepared'
    this.#viewport.inert = true
    this.#viewport.setAttribute('aria-hidden', 'true')
    this.#viewport.append(this.#element)
    this.onExpand = onExpand
    this.#iframe.setAttribute('part', 'filter')
    this.#element.append(this.#iframe)
    Object.assign(this.#element.style, {
      boxSizing: 'content-box',
      position: 'relative',
      overflow: 'hidden',
      flex: '0 0 auto',
      width: '100%', height: '100%',
      display: 'flex',
      justifyContent: 'center',
      alignItems: 'center',
      contain: 'layout paint size',
      willChange: 'transform',
    })
    Object.assign(this.#iframe.style, {
      overflow: 'hidden',
      border: '0',
      display: 'none',
      width: '100%', height: '100%',
    })
    // This sandbox also covers inline handlers and scripts outside the manifest.
    this.#iframe.setAttribute('sandbox', 'allow-same-origin')
    this.#iframe.setAttribute('scrolling', 'no')
  }
  mount(container) {
    container.append(this.#viewport)
  }
  activate() {
    this.#viewport.className = 'active'
    this.#viewport.inert = false
    this.#viewport.removeAttribute('aria-hidden')
    this.#viewport.removeAttribute('dir')
    this.#viewport.style.visibility = ''
  }
  preview(dir) {
    const viewport = this.#viewport
    viewport.dir = this.#rtl ? 'rtl' : 'ltr'
    const extent = this.#vertical ? this.#element.offsetHeight : this.#element.offsetWidth
    const page = dir > 0 ? 1 : Math.round(extent / this.#size) - 2
    if (this.#vertical) viewport.scrollTop = page * this.#size
    else viewport.scrollLeft = (this.#rtl ? -1 : 1) * page * this.#size
    viewport.style.visibility = 'visible'
    return {
      element: viewport,
      hide: () => { viewport.style.visibility = '' },
    }
  }
  get element() {
    return this.#element
  }
  get document() {
    return this.#iframe.contentDocument
  }
  async load(src) {
    if (typeof src !== 'string') throw new Error(`${src} is not string`)
    await new Promise((resolve, reject) => {
      this.#endLoad = resolve
      this.#iframe.addEventListener('load', resolve, { once: true })
      this.#iframe.addEventListener('error', reject, { once: true })
      this.#iframe.src = src
    })
    this.#endLoad = null
    if (this.#destroyed) return
    const doc = this.document
    if (!doc?.body) throw new Error('No readable chapter document')
    // Finish display edits before pagination and CFI restoration.
    if (window.replaceChapterText) {
      try { await window.replaceChapterText(doc) }
      catch { console.warn('Using unmodified chapter text') }
    }
    if (!this.#destroyed) return doc
  }
  layout(beforeRender, prepareChapter) {
    const doc = this.document
    boundInlineLayout(doc)

    // Firefox needs a visible iframe to read the writing direction.
    this.#iframe.style.display = 'block'
    const direction = this.refreshDirection()
    prepareChapter?.(doc, direction.writingMode)
    this.render(beforeRender(direction))
    this.#observer.observe(doc.body)
    // Font metrics can change without resizing the body in Firefox.
    if (doc.fonts.status === 'loading') doc.fonts.ready.then(() => this.scheduleExpand())
  }
  get direction() {
    return { vertical: this.#vertical, rtl: this.#rtl }
  }
  scheduleExpand() {
    if (this.#destroyed || this.#expandFrame) return
    this.#expandFrame = requestAnimationFrame(() => {
      this.#expandFrame = null
      this.expand()
    })
  }
  refreshDirection() {
    const direction = getDirection(this.document)
    this.#vertical = direction.vertical
    this.#rtl = direction.rtl
    this.#writingMode = direction.writingMode
    return direction
  }
  render(layout) {
    if (!layout) return
    this.#column = layout.flow !== 'scrolled'
    this.#layout = layout
    if (this.#column) this.columnize(layout)
    else this.scrolled(layout)
  }
  scrolled({ gap, columnWidth }) {
    const vertical = this.#vertical
    const doc = this.document
    if (!doc) return
    setStylesImportant(doc.documentElement, {
      'box-sizing': 'border-box',
      'padding': vertical ? `${gap}px 0` : `0 ${gap}px`,
      'column-width': 'auto',
      'height': 'auto',
      'width': 'auto',
    })
    setStylesImportant(doc.body, {
      [vertical ? 'max-height' : 'max-width']: `${columnWidth}px`,
      [vertical ? 'max-width' : 'max-height']: 'none',
      'margin': 'auto',
    })
    this.setImageSize()
    this.expand()
  }
  columnize({ width, height, gap, columnWidth, topMargin, bottomMargin }) {
    const vertical = this.#vertical
    this.#size = vertical ? height : width

    const doc = this.document

    const verticlePadding = `${gap / 2}px ${topMargin}px ${gap / 2}px ${bottomMargin}px`
    const horizontalPadding = `${topMargin}px ${gap / 2}px ${bottomMargin}px ${gap / 2}px`

    setStylesImportant(doc.documentElement, {
      'box-sizing': 'border-box',
      'column-width': `${Math.trunc(columnWidth)}px`,
      'column-gap': `${gap}px`,
      'column-fill': 'auto',
      // Keep the column grid at one viewport before measuring the chapter.
      // Letting it follow the expanded iframe reflows every column twice.
      'width': `${width}px`,
      'height': `${height}px`,
      'padding': vertical ? verticlePadding : horizontalPadding,
      'overflow': 'hidden',
      // force wrap long words
      'overflow-wrap': 'break-word',
      // reset some potentially problematic props
      'position': 'static', 'border': '0', 'margin': '0',
      'max-height': 'none', 'max-width': 'none',
      'min-height': 'none', 'min-width': 'none',
      // fix glyph clipping in WebKit
      '-webkit-line-box-contain': 'block glyphs replaced',
    })
    setStylesImportant(doc.body, {
      'max-height': 'none',
      'max-width': 'none',
      'margin': '0',
    })
    this.setImageSize()
    this.expand()
  }
  setImageSize() {
    const { width, height, margin, columnWidth } = this.#layout
    const vertical = this.#vertical
    const doc = this.document
    for (const el of doc.body.querySelectorAll('img, svg, video')) {
      // Horizontal pages cap both dimensions explicitly. Avoid alternating
      // style writes and layout reads for each illustration in a long book.
      const computed = this.#column && !vertical && columnWidth
        ? null : doc.defaultView.getComputedStyle(el)
      const imageWidth = !this.#column && computed.width
      const imageHeight = !this.#column && computed.height
      const maxHeight = vertical && this.#column && computed.maxHeight
      const maxWidth = !columnWidth && computed?.maxWidth
      const effectiveMaxWidth = vertical
        ? `${width - margin * 2}px`
        : columnWidth
          ? `${columnWidth}px`
          : (maxWidth && maxWidth !== 'none' && maxWidth !== '0px' ? maxWidth : '100%')
      const sizeStyles = this.#column ? {
        'max-height': vertical
          ? (maxHeight !== 'none' && maxHeight !== '0px' ? maxHeight : '100%')
          : `${height - margin * 2}px`,
        'max-width': effectiveMaxWidth,
      } : {
        // Scrolled layout uses a size threshold, not the actual content width.
        [vertical ? 'max-height' : 'max-width']: '100%',
      }
      setStylesImportant(el, {
        ...sizeStyles,
        'object-fit': 'contain',
        'page-break-inside': 'avoid',
        'break-inside': 'avoid',
        'box-sizing': 'border-box',
      })
      if (!this.#column) {
        const inlineSize = vertical ? 'height' : 'width'
        const originalSize = parseFloat(vertical ? imageHeight : imageWidth)
        const constrainedSize = parseFloat(doc.defaultView.getComputedStyle(el)[inlineSize])
        if (constrainedSize < originalSize) {
          // Only reset the other dimension when shrinking, preserving inline images.
          setStylesImportant(el, { [vertical ? 'width' : 'height']: 'auto' })
        }
      }
    }
  }
  expand() {
    if (this.#destroyed || !this.document?.body) return
    const { documentElement } = this.document
    if (this.#column) {
      const side = this.#vertical ? 'height' : 'width'
      const otherSide = this.#vertical ? 'width' : 'height'
      this.#contentRange.selectNodeContents(this.document.body)
      const contentRect = this.#contentRange.getBoundingClientRect()
      const rootRect = documentElement.getBoundingClientRect()
      // offset caused by column break at the start of the page
      // which seem to be supported only by WebKit and only for horizontal writing
      const contentStart = this.#vertical ? 0
        : this.#rtl ? rootRect.right - contentRect.right : contentRect.left - rootRect.left
      const contentSize = contentStart + contentRect[side]
      const pageCount = Math.ceil(contentSize / this.#size)
      const expandedSize = pageCount * this.#size
      this.#element.style.padding = '0'
      this.#iframe.style[side] = `${expandedSize}px`
      this.#element.style[side] = `${expandedSize + this.#size * 2}px`
      this.#iframe.style[otherSide] = '100%'
      this.#element.style[otherSide] = '100%'
    } else {
      const side = this.#vertical ? 'width' : 'height'
      const otherSide = this.#vertical ? 'height' : 'width'
      const contentSize = documentElement.getBoundingClientRect()[side]
      const expandedSize = contentSize
      const { margin } = this.#layout
      const padding = this.#vertical ? `0 ${margin}px` : `${margin}px 0`
      this.#element.style.padding = padding
      this.#iframe.style[side] = `${expandedSize}px`
      this.#element.style[side] = `${expandedSize}px`
      this.#iframe.style[otherSide] = '100%'
      this.#element.style[otherSide] = '100%'
    }
    this.#alignOverlay()
    this.onExpand()
  }
  #alignOverlay() {
    if (!this.#overlayer) return
    const { width, height } = this.#iframe.style
    Object.assign(this.#overlayer.element.style, {
      width, height, margin: this.#element.style.padding,
      left: this.#column && !this.#vertical ? `${this.#size}px` : '0',
      top: this.#column && this.#vertical ? `${this.#size}px` : '0',
    })
    this.#overlayer.redraw()
  }
  set overlayer(overlayer) {
    this.#overlayer = overlayer
    this.#element.append(overlayer.element)
    // A prepared chapter may have received its last resize while hidden.
    this.#alignOverlay()
  }
  get overlayer() {
    return this.#overlayer
  }
  get writingMode() {
    return this.#writingMode
  }
  destroy() {
    this.#destroyed = true
    this.#endLoad?.()
    cancelAnimationFrame(this.#expandFrame)
    this.#observer.disconnect()
    this.#viewport.remove()
  }
}

// NOTE: everything here assumes the so-called "negative scroll type" for RTL
export class Paginator extends HTMLElement {
  static observedAttributes = [
    'animated', 'curl', 'flow', 'gap', 'top-margin', 'bottom-margin', 'background-color',
    'max-inline-size', 'max-block-size', 'max-column-count', 'column-threshold', 'bgimg-url',
    'bgimg-blur', 'bgimg-opacity', 'bgimg-fit',
  ]
  #root = this.attachShadow({ mode: 'open' })
  #viewportWidth
  #viewportHeight
  #observer = new ResizeObserver(() => {
    const { width, height } = this.readingBounds
    if (width !== this.#viewportWidth || height !== this.#viewportHeight) this.render()
  })
  #top
  #background
  #container
  // #header
  // #footer
  #view
  #vertical = false
  #rtl = false
  #margin = 0
  #index = -1
  #pageAnchor = false
  #anchor = 0 // anchor view to a fraction (0-1), Range, or Element
  #anchorScrollOffset = null
  #motion
  #loading
  #navigation = 0
  #prepared
  #prepareTimer
  #idle
  #sources = new Map()
  #language
  #lastPage
  #approach = 0
  #batch = false
  #needsRender = false
  #styles
  #font
  #styleMap = new WeakMap()
  #mediaQuery = matchMedia('(prefers-color-scheme: dark)')
  #mediaQueryListener
  #pageOffset = null
  #pendingScrollFrame = null
  #scrollEndTimer = null
  #touchState
  #destroyed = false
  #curl
  #curlUnavailable = false
  // During a View Transition Chromium redirects real taps to <html>, even
  // with pointer-events disabled on the snapshot. Only forward root hits
  // inside this reader and keep following a drag that crosses the fold.
  #rootInput = e => {
    if ((!this.#curl && !this.#touchState?.root) || e.target !== document.documentElement) return
    if (e.type === 'touchstart' || e.type === 'click') {
      const { clientX, clientY } = e.changedTouches?.[0] ?? e
      const { left, right, top, bottom } = this.readingBounds
      if (clientX < left || clientX > right || clientY < top || clientY > bottom) return
    }
    switch (e.type) {
      case 'touchstart': return this.#onTouchStart(e)
      case 'touchmove': return this.#onTouchMove(e)
      case 'touchend': return this.#onTouchEnd(e)
      case 'touchcancel': return this.#onTouchCancel()
      case 'click': this.dispatchEvent(new MouseEvent('click', e))
    }
  }
  #rootEvents = ['touchstart', 'touchmove', 'touchend', 'touchcancel', 'click']
  constructor() {
    super()
    this.#root.innerHTML = `<style>
        :host {
            display: block;
            container-type: size;
        }
        :host, #top {
            box-sizing: border-box;
            position: relative;
            overflow: hidden;
            width: 100%;
            height: 100%;
        }
        #top {
            height: 100%;
            // --_gap: 7%;
            background-color: var(--_background-color);
            --_max-inline-size: 720px;
            --_max-block-size: 1440px;
            --_max-column-count: 2;
            --_max-column-count-portrait: 1;
            --_max-column-count-spread: var(--_max-column-count);
            --_half-gap: calc(var(--_gap) / 2);
            --_max-width: calc(var(--_max-inline-size) * var(--_max-column-count-spread));
            --_max-height: var(--_max-block-size);
            display: grid;
            grid-template-columns:
                minmax(var(--_half-gap), 1fr)
                var(--_half-gap)
                minmax(0, calc(var(--_max-width) - var(--_gap)))
                var(--_half-gap)
                minmax(var(--_half-gap), 1fr);
            grid-template-rows:
                var(--_top-margin)
                1fr
                var(--_bottom-margin);
            &.vertical {
                --_max-column-count-spread: var(--_max-column-count-portrait);
                --_max-width: var(--_max-block-size);
                --_max-height: calc(var(--_max-inline-size) * var(--_max-column-count-spread));
            }
            @container (orientation: portrait) {
                & {
                    --_max-column-count-spread: var(--_max-column-count-portrait);
                }
                &.vertical {
                    --_max-column-count-spread: var(--_max-column-count);
                }
            }
        }
        /* Paint only inside the actual two-page gutter. No DOM changes in
           the book, no hit target and no effect on line breaks or CFIs. */
        #top.spread::after {
            content: "";
            position: absolute;
            pointer-events: none;
            z-index: 1;
            inset-block: 0;
            left: 50%;
            transform: translateX(-50%);
            width: var(--spine-width);
            background: linear-gradient(90deg, transparent,
                rgb(0 0 0 / 3%) 15%, rgb(0 0 0 / 11%) 39%,
                rgb(0 0 0 / 22%) 48%, rgb(0 0 0 / 32%) 50%,
                rgb(255 255 255 / 13%) 53%, rgb(0 0 0 / 10%) 60%,
                rgb(0 0 0 / 3%) 82%, transparent);
        }
        #background {
            grid-column: 1 / -1;
            grid-row: 1 / -1;
        }
        #container {
            margin-bottom: var(--navigation-inset, 0px);
            grid-column: 1 / -1;
            grid-row: 1 / -1;
            overflow-x: auto;
            overflow-y: hidden;
            -webkit-overflow-scrolling: touch;
            -ms-overflow-style: none;  /* Internet Explorer 10+ */
            scrollbar-width: none;  /* Firefox */
        }
        #container > .active { display: contents }
        #container > .prepared {
            position: absolute;
            inset: 0 0 var(--navigation-inset, 0px);
            contain: strict;
            overflow: hidden;
            visibility: hidden;
            pointer-events: none;
        }
        #container::-webkit-scrollbar {
            display: none;  /* Safari and Chrome */
        }
        :host([flow="scrolled"]) #container {
            grid-column: 1 / -1;
            grid-row: 2;
            overflow: auto;
        }
        #header {
            grid-column: 3 / 4;
            grid-row: 1;
        }
        #footer {
            grid-column: 3 / 4;
            grid-row: 3;
            align-self: end;
        }
        #header, #footer {
            display: grid;
            height: var(--_margin);
        }
        :is(#header, #footer) > * {
            display: flex;
            align-items: center;
            min-width: 0;
        }
        :is(#header, #footer) > * > * {
            width: 100%;
            overflow: hidden;
            white-space: nowrap;
            text-overflow: ellipsis;
            text-align: center;
            font-size: .75em;
            opacity: .6;
        }
        </style>
        <div id="top">
            <div id="background" part="filter"></div>
            <div id="container"></div>
        </div>
        `

    this.#top = this.#root.getElementById('top')
    this.#background = this.#root.getElementById('background')
    this.#container = this.#root.getElementById('container')
    // this.#header = this.#root.getElementById('header')
    // this.#footer = this.#root.getElementById('footer')

    this.#observer.observe(this.#container)
    this.#container.addEventListener('scroll', () => {
      if (this.#motion || this.#loading) return
      // WebView can also auto-pan the scroll container while a selection
      // handle is dragged. Keep the last settled page until the drag ends.
      if (!this.scrolled && this.#pageOffset != null &&
          this.#view?.document?.getSelection()?.isCollapsed === false) {
        this.#container[this.scrollProp] = this.#pageOffset
        return
      }
      if (!this.scrolled && this.#touchState) return
      // Reflow can assign the existing offset and emit no scroll event.
      // Ignore only a matching programmatic echo, never the reader's next
      // wheel/touch movement (even if the browser coalesced both events).
      if (this.#anchorScrollOffset != null) {
        const expected = this.#anchorScrollOffset
        this.#anchorScrollOffset = null
        if (this.#container[this.scrollProp] === expected) return
      }
      if (this.#pendingScrollFrame)
        cancelAnimationFrame(this.#pendingScrollFrame)
      this.#pendingScrollFrame = requestAnimationFrame(() => {
        this.#pendingScrollFrame = null
        this.#afterScroll('scroll')
      })
    })

    const opts = { passive: false }
    for (const type of this.#rootEvents) document.addEventListener(type, this.#rootInput, opts)
    this.addEventListener('touchstart', this.#onTouchStart.bind(this), opts)
    this.addEventListener('touchmove', this.#onTouchMove.bind(this), opts)
    this.addEventListener('touchend', this.#onTouchEnd.bind(this), opts)
    this.addEventListener('touchcancel', this.#onTouchCancel.bind(this), opts)
    this.addEventListener('load', ({ detail: { doc } }) => {
      doc.addEventListener('touchstart', this.#onTouchStart.bind(this), opts)
      doc.addEventListener('touchmove', this.#onTouchMove.bind(this), opts)
      doc.addEventListener('touchend', this.#onTouchEnd.bind(this), opts)
      doc.addEventListener('touchcancel', this.#onTouchCancel.bind(this), opts)
    })

    this.#mediaQueryListener = () => {
      if (!this.#view) return
      this.#applyBackground()
    }
    this.#mediaQuery.addEventListener('change', this.#mediaQueryListener)
  }
  attributeChangedCallback(name, previous, value) {
    if (previous === value) return
    switch (name) {
      case 'animated':
        if (value == null && this.#motion) this.#motion.finish?.()
        break
      case 'curl':
        this.#motion?.finish?.()
        this.#clearCurl()
        break
      case 'flow':
        this.#requestRender()
        break
      case 'max-block-size':
      case 'background-color':
        this.#top.style.setProperty('--_' + name, value)
        break
      case 'top-margin':
      case 'bottom-margin':
      case 'gap':
      case 'max-column-count':
      case 'column-threshold':
      case 'max-inline-size':
        // needs explicit `render()` as it doesn't necessarily resize
        this.#top.style.setProperty('--_' + name, value)
        this.#requestRender()
        break
      case 'bgimg-url':
      case 'bgimg-blur':
      case 'bgimg-opacity':
      case 'bgimg-fit':
        if (this.#background) this.#applyBackground()
        break
    }
  }
  open(book, language) {
    this.#language = language
    this.bookDir = book.dir
    this.sections = book.sections
  }
  #applyBackground() {
    const url = this.getAttribute('bgimg-url') ?? 'none'
    const blur = parseFloat(this.getAttribute('bgimg-blur') ?? '0')
    const opacity = parseFloat(this.getAttribute('bgimg-opacity') ?? '1')
    const fit = this.getAttribute('bgimg-fit') ?? 'cover'
    applyBackground(this.#background, url, blur, opacity, fit)
  }
  batchStyles(update) {
    this.#batch = true
    try { update() }
    finally {
      this.#batch = false
      if (this.#needsRender) {
        this.#needsRender = false
        this.render()
      }
    }
  }
  #requestRender() {
    if (this.#batch) this.#needsRender = true
    else this.render()
  }
  #beforeRender({ vertical, rtl }, active = true) {
    if (active) {
      this.#vertical = vertical
      this.#rtl = rtl
      this.#top.classList.toggle('vertical', vertical)
      this.#applyBackground()
    }

    const { width, height } = this.#container.getBoundingClientRect()
    if (active) {
      this.#viewportWidth = width
      this.#viewportHeight = height
    }
    const size = vertical ? height : width

    const style = getComputedStyle(this.#top)
    const maxInlineSize = parseFloat(style.getPropertyValue('--_column-threshold')) || parseFloat(style.getPropertyValue('--_max-inline-size'))
    const maxColumnCount = this.hasAttribute('parallel') ? 1 :
      parseInt(style.getPropertyValue('--_max-column-count'))
    const margin = parseFloat(style.getPropertyValue('--_top-margin'))
    if (active) this.#margin = margin

    const g = parseFloat(style.getPropertyValue('--_gap')) / 100
    // The gap will be a percentage of the #container, not the whole view.
    // This means the outer padding will be bigger than the column gap. Let
    // `a` be the gap percentage. The actual percentage for the column gap
    // will be (1 - a) * a. Let us call this `b`.
    //
    // To make them the same, we start by shrinking the outer padding
    // setting to `b`, but keep the column gap setting the same at `a`. Then
    // the actual size for the column gap will be (1 - b) * a. Repeating the
    // process again and again, we get the sequence
    //     x₁ = (1 - b) * a
    //     x₂ = (1 - x₁) * a
    //     ...
    // which converges to x = (1 - x) * a. Solving for x, x = a / (1 + a).
    // So to make the spacing even, we must shrink the outer padding with
    //     f(x) = x / (1 + x).
    // But we want to keep the outer padding, and make the inner gap bigger.
    // So we apply the inverse, f⁻¹ = -x / (x - 1) to the column gap.
    const gap = -g / (g - 1) * size

    const topMargin = parseFloat(style.getPropertyValue('--_top-margin'))
    const bottomMargin = parseFloat(style.getPropertyValue('--_bottom-margin'))

    const flow = this.getAttribute('flow')
    const divisor = maxColumnCount == 0
      ? Math.min(2, Math.ceil(size / maxInlineSize))
      : maxColumnCount
    const spread = flow !== 'scrolled' && !vertical && divisor === 2
    const columnWidth = flow === 'scrolled' ? maxInlineSize : (size / divisor) - gap
    const layout = { flow, height, width, margin, gap, columnWidth, topMargin, bottomMargin }
    if (!active) return layout
    this.#top.classList.toggle('spread', spread)
    if (spread) this.#top.style.setProperty('--spine-width', Math.min(56, Math.max(0, gap)) + 'px')
    // Paginated drags and settling share one position. Native momentum would
    // otherwise continue past release or scroll into a blank padding column.
    this.#container.style.overflow = flow === 'scrolled' ? 'auto' : 'hidden'
    if (flow === 'scrolled') {
      // FIXME: vertical-rl only, not -lr
      this.setAttribute('dir', vertical ? 'rtl' : 'ltr')
      this.#top.style.padding = '0'

      this.heads = null
      this.feet = null
      // this.#header.replaceChildren()
      // this.#footer.replaceChildren()

      return layout
    }

    this.setAttribute('dir', rtl ? 'rtl' : 'ltr')

    const marginalDivisor = vertical
      ? Math.min(2, Math.ceil(width / maxInlineSize))
      : divisor
    const marginalStyle = {
      gridTemplateColumns: `repeat(${marginalDivisor}, 1fr)`,
      gap: `${gap}px`,
      direction: this.bookDir === 'rtl' ? 'rtl' : 'ltr',
    }
    // Object.assign(this.#header.style, marginalStyle)
    // Object.assign(this.#footer.style, marginalStyle)
    const heads = makeMarginals(marginalDivisor, 'head')
    const feet = makeMarginals(marginalDivisor, 'foot')
    this.heads = heads.map(el => el.children[0])
    this.feet = feet.map(el => el.children[0])
    // this.#header.replaceChildren(...heads)
    // this.#footer.replaceChildren(...feet)

    return layout
  }
  refreshDirection() {
    if (!this.#view?.document?.body) return
    const { vertical, rtl } = this.#view.refreshDirection()
    this.#vertical = vertical
    this.#rtl = rtl
    this.#requestRender()
  }
  render() {
    this.#stopMotion()
    this.#clearCurl()
    this.invalidatePreparedSection()
    // ResizeObserver can fire between replacing an iframe and its load event.
    if (!this.#view?.document?.body) return
    this.#view.render(this.#beforeRender({
      vertical: this.#vertical,
      rtl: this.#rtl,
    }))
  }
  get scrolled() {
    return this.getAttribute('flow') === 'scrolled'
  }
  get scrollProp() {
    const { scrolled } = this
    return this.#vertical ? (scrolled ? 'scrollLeft' : 'scrollTop')
      : scrolled ? 'scrollTop' : 'scrollLeft'
  }
  get sideProp() {
    const { scrolled } = this
    return this.#vertical ? (scrolled ? 'width' : 'height')
      : scrolled ? 'height' : 'width'
  }
  get vertical() {
    return this.#vertical
  }
  get size() {
    return this.#container.getBoundingClientRect()[this.sideProp]
  }
  get viewSize() {
    return this.#view?.element.getBoundingClientRect()[this.sideProp] ?? 0
  }
  get start() {
    return Math.abs(this.#container[this.scrollProp])
  }
  get end() {
    return this.start + this.size
  }
  get page() {
    return Math.floor(((this.start + this.end) / 2) / this.size)
  }
  get pages() {
    return Math.round(this.viewSize / this.size)
  }
  scrollBy(dx, dy) {
    const element = this.#container
    const prop = this.scrollProp
    const horizontal = prop === 'scrollLeft'
    const delta = horizontal ? dx : dy
    if (horizontal) element.scrollBy({ left: delta, top: 0, behavior: 'auto' })
    else element.scrollBy({ left: 0, top: delta, behavior: 'auto' })
  }
  // Position, velocity and destination are expressed in reading order.
  // Only horizontal RTL containers have negative DOM scroll coordinates.
  get #sign() {
    return this.#rtl && !this.#vertical ? -1 : 1
  }
  get #useCurl() {
    return this.hasAttribute('curl') && this.hasAttribute('animated') && !this.#curlUnavailable && !this.scrolled && !this.#vertical
      && !!document.startViewTransition && CSS.supports('view-transition-name', 'foliate-fold')
  }
  #clearCurl() {
    this.#curl?.destroy()
    this.#curl = null
  }
  #neighborPreview(dir) {
    const stage = this.#prepared
    if (!stage?.ready || !stage.laidOut || stage.index !== this.#adjacentIndex(dir) ||
        stage.view.direction.vertical !== this.#vertical ||
        stage.view.document.fonts.status === 'loading' ||
        stage.view.element.getBoundingClientRect()[this.sideProp] <= 2 * this.size) return
    return stage
  }
  #beginPreview(dir, fromTop, stage, slide = false) {
    if (this.#curl?.dir === dir && this.#curl.stage === stage) return
    this.#clearCurl()
    const preview = stage ? () => stage.view.preview(dir) : null
    const direction = this.#sign * dir
    let effect
    if (!slide && this.#useCurl) {
      effect = startPageCurl(this.#top, this.#view.element, direction, fromTop,
        this.#top.classList.contains('spread'), preview)
      if (!effect) this.#curlUnavailable = true
    }
    if (!effect && stage)
      effect = startChapterSlide(this.#view.element, direction, preview, this.#vertical)
    if (effect) this.#curl = { ...effect, stage, dir, progress: 0 }
  }
  #stopMotion() {
    this.#motion?.cancel?.()
    this.#motion = null
  }
  #preview(origin, delta, fromTop) {
    const dir = Math.sign(delta)
    const page = origin + dir
    const crossing = page < 1 || page > this.pages - 2
    const stage = crossing && this.hasAttribute('animated') ? this.#neighborPreview(dir) : null
    // Never drag the old document into a blank padding column. The hidden
    // viewport can show only a measured, readable endpoint of its own.
    if (!dir || (crossing && !stage)) {
      this.#clearCurl()
      this.#container[this.scrollProp] = this.#sign * origin * this.size
      return
    }
    if (this.#useCurl || stage) this.#beginPreview(dir, fromTop, stage)
    else this.#clearCurl()
    if (this.#curl) {
      this.#curl.progress = Math.abs(delta)
      this.#curl.paint(this.#curl.progress)
    } else {
      this.#container[this.scrollProp] = this.#sign * (origin + delta) * this.size
    }
  }
  #position() {
    return this.#curl ? this.page + this.#curl.dir * this.#curl.progress : this.start / this.size
  }
  snap(vx, vy, state = this.#touchState) {
    if (!this.size || !this.pages || this.#loading) return
    const origin = state?.startPage ?? this.page
    const delta = state?.progress ?? this.#position() - origin
    const velocity = this.#vertical ? vy : this.#sign * vx
    const dir = Math.sign(delta)
    const speed = velocity * dir
    const drag = Math.abs(state?.drag ?? delta)
    const secondTurn = state?.motion?.dir === dir && Math.sign(state.drag) === dir
      && (drag >= .5 || (drag >= .06 && speed > .4))
    // A flick back towards the starting page may cancel, but cannot turn
    // the opposite way until the finger actually crosses the starting page.
    const commit = speed > -.4 && (Math.abs(delta) >= (this.#useCurl ? .32 : .5)
      || (Math.abs(delta) >= .06 && speed > .4))
    return this.#settle(origin, commit ? dir : 0, 'snap', Math.abs(velocity),
      commit && secondTurn ? dir + state.motion.queued : 0)
  }
  #settle(origin, dir, reason, speed = 0, queued = 0) {
    this.#stopMotion()
    const motion = { origin, dir, queued }
    this.#motion = motion
    motion.promise = this.#finishTurn(motion, reason, speed)
    return motion.promise
  }
  async #finishTurn(motion, reason, speed) {
    const { origin, dir } = motion
    const target = origin + dir
    const crossing = target < 1 || target > this.pages - 2
    const index = crossing ? this.#adjacentIndex(dir) : null
    const stage = crossing ? this.#neighborPreview(dir) : null
    if (crossing && !stage) {
      this.#preview(origin, 0)
      this.#motion = null
      if (index == null) return
      // Only carry an animation budget into a cold turn. The same turn,
      // when already previewed, must install the stage without a second fold.
      const foldUntil = this.#useCurl && !motion.queued
        ? performance.now() + Math.min(foldDuration, this.size / (speed || 1)) : 0
      return this.#goTo({ index, dir, anchor: dir < 0 ? 1 : 0, queued: motion.queued, foldUntil })
    }
    const start = this.#position() - origin
    const distance = Math.abs(dir - start)
    if (distance && !motion.queued && this.hasAttribute('animated')) {
      if ((this.#useCurl || stage) && !this.#curl && dir) this.#beginPreview(dir, false, stage)
      const ready = !this.#curl || await this.#curl.ready
      if (this.#motion !== motion) return
      if (!ready) {
        this.#clearCurl()
        if (stage) this.#beginPreview(dir, false, stage, true)
      }
      if (!motion.queued && this.hasAttribute('animated')) {
        const duration = Math.max(32, Math.min(this.#curl && !this.#curl.slide ? foldDuration : 250,
          this.size / (speed || 1)) * distance)
        const done = await animate(motion, start, dir, duration, delta => {
          if (this.#curl) {
            this.#curl.progress = Math.abs(delta)
            this.#curl.paint(this.#curl.progress)
          } else this.#container[this.scrollProp] = this.#sign * (origin + delta) * this.size
        })
        if (!done || this.#motion !== motion) return
      }
    }
    this.#motion = null
    this.#clearCurl()
    if (crossing)
      return this.#goTo({ index, dir, anchor: dir < 0 ? 1 : 0, queued: motion.queued })
    if (dir) this.#scrollToPage(target, reason)
    else this.#container[this.scrollProp] = this.#sign * origin * this.size
    if (motion.queued) return this.#settle(target, Math.sign(motion.queued), reason,
      0, motion.queued - Math.sign(motion.queued))
  }
  #inputBlocked = false
  setInputBlocked(blocked) {
    this.#inputBlocked = blocked
    if (!blocked) return
    this.#onTouchCancel()
    if (this.#motion) {
      const { origin, from, scrollProp } = this.#motion
      this.#stopMotion()
      // Scrolled mode animates a signed pixel offset, not a page number.
      if (scrollProp) {
        this.#container[scrollProp] = from
        this.#anchorScrollOffset = from
      } else {
        this.#preview(origin, 0)
      }
    }
  }
  #onTouchCancel() {
    const state = this.#touchState
    if (!state) return
    this.#touchState = null
    if (this.#pendingScrollFrame) {
      cancelAnimationFrame(this.#pendingScrollFrame)
      this.#pendingScrollFrame = null
    }
    if (!this.scrolled && !this.#loading) this.#preview(state.startPage, 0)
    this.dispatchEvent(new CustomEvent('doctouchcancel', { bubbles: true, composed: true }))
  }
  #touchPosition(touch) {
    if (touch.screenX || touch.screenY) return { x: touch.screenX, y: touch.screenY }
    // Some WebViews supply only iframe-local coordinates. The iframe
    // moves under the finger during both slides and fold previews.
    const doc = touch.target.ownerDocument
    const frame = doc === document ? null : doc.defaultView.frameElement
    const rect = frame?.getBoundingClientRect()
    return { x: touch.clientX + (rect?.left ?? 0), y: touch.clientY + (rect?.top ?? 0) }
  }
  #onTouchStart(e) {
    if (this.#inputBlocked) return
    if (e.touches.length > 1) return this.#onTouchCancel()
    const touch = e.changedTouches[0]
    const start = this.#touchPosition(touch)
    const motion = this.scrolled ? null : this.#motion
    this.#stopMotion()
    const startPage = motion?.origin ?? this.page
    const initial = this.#position() - startPage
    this.#touchState = {
      startTouch: start, startPage, initial, motion, root: e.target === document.documentElement,
      direction: 'none', delta: { x: 0, y: 0 },
      samples: [{ ...start, t: e.timeStamp }],
    }
    this.dispatchEvent(new CustomEvent('doctouchstart', {
      detail: { touch, touchState: this.#touchState }, bubbles: true, composed: true,
    }))
  }
  #onTouchMove(e) {
    const state = this.#touchState
    if (!state || e.touches.length !== 1 || globalThis.visualViewport?.scale > 1
        || window.getSelection()?.toString() || this.#view?.document?.getSelection()?.isCollapsed === false) return
    const touch = e.changedTouches[0]
    const { x, y } = this.#touchPosition(touch)
    const dx = x - state.startTouch.x, dy = y - state.startTouch.y
    state.delta = { x: dx, y: dy }
    if (state.direction === 'none') {
      if (Math.max(Math.abs(dx), Math.abs(dy)) <= 5) return
      state.direction = Math.abs(dx) > Math.abs(dy) ? 'horizontal' : 'vertical'
    }
    this.dispatchEvent(new CustomEvent('doctouchmove', {
      detail: { touch, touchState: state }, bubbles: true, composed: true,
    }))
    if (this.scrolled) return
    if (e.cancelable) e.preventDefault()
    if (this.#vertical !== (state.direction === 'vertical') || !this.size) return
    const samples = state.samples
    // A deliberate reversal starts a fresh velocity sample. A few pixels
    // of release jitter should not erase the preceding stroke.
    const axis = this.#vertical ? 'y' : 'x'
    const last = samples[samples.length - 1][axis]
    const step = (this.#vertical ? y : x) - last
    if (Math.abs(step) > 5 && step * (last - samples[0][axis]) < 0)
      samples.splice(0, samples.length - 1)
    samples.push({ x, y, t: e.timeStamp })
    while (samples.length > 2 && e.timeStamp - samples[0].t > 80) samples.shift()
    const delta = -(this.#vertical ? dy : dx * this.#sign) / this.size
    state.drag = delta
    state.progress = Math.max(-1, Math.min(1, state.initial + delta))
    if (!this.#loading) this.#preview(state.startPage, state.progress, y < this.#top.clientHeight / 2)
  }
  #onTouchEnd(e) {
    const state = this.#touchState
    if (!state) return
    this.#touchState = null
    this.dispatchEvent(new CustomEvent('doctouchend', {
      detail: { touch: e.changedTouches[0], touchState: state }, bubbles: true, composed: true,
    }))
    if (this.scrolled) return this.#afterScroll('scroll')
    if (state.progress == null) {
      // A tap pauses the visible frame until release. Resume its destination
      // before the click handler adds the next command.
      if (state.motion && !this.#loading && !this.#motion)
        this.#settle(state.startPage, state.motion.dir, 'page', 0, state.motion.queued)
      return
    }
    const first = state.samples[0], last = state.samples[state.samples.length - 1]
    const dt = last.t - first.t
    const scale = dt > 0 && e.timeStamp - last.t < 100 ? 1 / dt : 0
    const vx = (first.x - last.x) * scale, vy = (first.y - last.y) * scale
    if (this.#loading) {
      if (Math.abs(state.progress) >= .5) this.#turnPage(Math.sign(state.progress))
      return
    }
    this.snap(vx, vy, state)
  }
  // allows one to process rects as if they were LTR and horizontal
  #getRectMapper() {
    if (this.scrolled) {
      const size = this.viewSize
      const margin = this.#margin
      return this.#vertical
        ? ({ left, right }) =>
          ({ left: size - right - margin, right: size - left - margin })
        : ({ top, bottom }) => ({ left: top + margin, right: bottom + margin })
    }
    if (this.#vertical) return ({ top, bottom }) => ({ left: top, right: bottom })
    const pxSize = this.pages * this.size
    return this.#rtl
      ? ({ left, right }) => ({ left: pxSize - right, right: pxSize - left })
      : f => f
  }
  // Use the same logical axis and spread width as scrollToAnchor. Two
  // columns visible together belong to one narration page.
  pageForRect(rect) {
    if (this.scrolled || !this.size) return null
    return Math.floor(this.#getRectMapper()(rect).left / this.size)
  }
  async #scrollToRect(rect, reason) {
    if (this.scrolled) {
      const offset = this.#getRectMapper()(rect).left - this.#margin
      return this.#scrollTo(offset, reason)
    }
    const mappedRect = this.#getRectMapper()(rect)
    const left = mappedRect.left
    const pageIndex = Math.floor(left / this.size)
    const pageStart = pageIndex * this.size
    const pageEnd = pageStart + this.size
    const nudgedLeft = Math.min(left + this.#margin / 2, pageEnd - 1)
    const normalizedLeft = Math.max(pageStart, nudgedLeft)
    return this.#scrollToPage(Math.floor(normalizedLeft / this.size) + this.#sign, reason)
  }
  async #scrollTo(offset, reason, smooth = false) {
    this.#stopMotion()
    const element = this.#container
    const { scrollProp, size } = this
    if (this.scrolled && this.#vertical) offset = -offset
    const from = element[scrollProp]
    if (smooth && this.hasAttribute('animated') && Math.abs(from - offset) >= 1) {
      const motion = { from, scrollProp }
      this.#motion = motion
      const duration = Math.max(32, Math.min(250, 250 * Math.abs(from - offset) / (size || 1)))
      const done = await animate(motion, from, offset, duration, x => element[scrollProp] = x)
      if (!done || motion !== this.#motion) return
      this.#motion = null
    }
    element[scrollProp] = offset
    this.#anchorScrollOffset = element[scrollProp]
    this.#afterScroll(reason)
  }
  #scrollToPage(page, reason) {
    return this.#scrollTo(this.size * this.#sign * page, reason)
  }
  // A saved spread can gain a leading fragment on the previous spread
  // after reflow. Prefer the larger overlap only for a single trailing
  // line. With multiple earlier lines or larger changes keep the start
  // visible so that resuming never skips paragraphs.
  pageRange(range) {
    if (this.scrolled || !this.size || range.collapsed) return range
    const rects = Array.from(range.getClientRects()).filter(r => r.width && r.height)
    if (rects.length < 2) return range
    const first = rects[0], page = this.pageForRect(first)
    if (this.pageForRect(rects.at(-1)) !== page + 1) return range
    const [low, high] = this.#vertical ? ['left', 'right'] : ['top', 'bottom']
    for (const rect of rects) {
      if (this.pageForRect(rect) !== page) break
      if (rect[high] <= first[low] || rect[low] >= first[high]) return range
    }
    const visible = getVisibleRange(range.startContainer.ownerDocument,
      (page + 1) * this.size, (page + 2) * this.size, this.#getRectMapper())
    const { startContainer: node, startOffset: offset } = visible
    if (range.comparePoint(node, offset) !== 0) return range
    const before = range.cloneRange(), after = range.cloneRange()
    before.setEnd(node, offset)
    after.setStart(node, offset)
    const length = part => Array.from(part.toString().replace(/\s/gu, '')).length
    return length(after) > length(before) ? visible : range
  }
  async scrollToAnchor(anchor, select, pageAnchor = false) {
    this.#clearCurl()
    this.#anchor = anchor
    this.#pageAnchor = pageAnchor
    if (pageAnchor && anchor?.startContainer) anchor = this.pageRange(anchor)
    const rects = uncollapse(anchor)?.getClientRects?.()
    // if anchor is an element or a range
    if (rects) {
      // when the start of the range is immediately after a hyphen in the
      // previous column, there is an extra zero width rect in that column
      const visible = r => r.width > 0 && r.height > 0
      let rect = Array.from(rects).find(visible)
      // A cover CFI can run from a wrapper to offset 0 *inside* the
      // image. That range excludes the image itself, so the browser
      // returns no boxes. Use the actual endpoint in this document;
      // otherwise the viewport stays on the leading padding column.
      if (!rect && anchor.endContainer?.ownerDocument === this.#view?.document) {
        const { startContainer: start, endContainer: end } = anchor
        for (const node of [end, start]) {
          if (!node?.matches?.('img, svg, image, object, video, canvas')) continue
          rect = Array.from(node.getClientRects()).find(visible)
          if (rect) break
        }
        if (!rect && !rects.length) {
          const parent = start.nodeType === 1 ? start : start.parentElement
          rect = Array.from(parent?.getClientRects() ?? []).find(visible)
        }
      }
      rect ??= rects[0]
      if (!rect) return
      await this.#scrollToRect(rect, 'anchor')
      if (select) this.#selectAnchor()
      return
    }
    // if anchor is a fraction
    if (this.scrolled) {
      await this.#scrollTo(anchor * this.viewSize, 'anchor')
      return
    }
    const { pages } = this
    if (!pages) return
    const textPages = pages - 2
    const newPage = Math.round(anchor * (textPages - 1))
    await this.#scrollToPage(newPage + 1, 'anchor')
  }
  #selectAnchor() {
    const { defaultView } = this.#view.document
    if (this.#anchor.startContainer) {
      const sel = defaultView.getSelection()
      sel.removeAllRanges()
      sel.addRange(this.#anchor)
    }
  }
  #getVisibleRange() {
    if (this.scrolled) return getVisibleRange(this.#view.document,
      this.start + this.#margin, this.end - this.#margin, this.#getRectMapper())
    const size = this.#sign * this.size
    return getVisibleRange(this.#view.document,
      this.start - size, this.end - size, this.#getRectMapper())
  }
  #afterScroll(reason) {
    // During active touch scrolling, defer all relocation work
    // to avoid expensive DOM traversal (getVisibleRange) per frame
    if (reason === 'scroll' && (this.#touchState || this.#motion)) return

    // For scrolled mode, debounce relocate to also skip during momentum scroll
    // Only compute after scrolling has stopped for 200ms
    if (this.scrolled && reason === 'scroll') {
      if (this.#scrollEndTimer) clearTimeout(this.#scrollEndTimer)
      this.#scrollEndTimer = setTimeout(() => {
        this.#scrollEndTimer = null
        this.#doRelocate(reason)
      }, 200)
      return
    }

    this.#doRelocate(reason)
  }
  #doRelocate(reason) {
    // A scroll frame can outlive the previous chapter during a page turn.
    if (!this.#view?.document?.body) return
    this.#pageOffset = this.scrolled ? null : this.#container[this.scrollProp]
    const range = this.#getVisibleRange()
    // don't set new anchor if relocation was to scroll to anchor
    if (reason !== 'anchor') {
      this.#anchor = range
      this.#pageAnchor = true
    } else this.#anchorScrollOffset = this.#container[this.scrollProp]

    const index = this.#index
    const detail = { reason, range, index }
    // Hidden panes and pending column layouts have no measurable text yet.
    // The first and last columns are padding, never reading locations.
    if (this.scrolled) {
      if (!this.viewSize) return
      detail.fraction = this.start / this.viewSize
    } else {
      const { page, pages } = this
      if (!Number.isFinite(pages) || pages <= 2) return
      detail.fraction = (Math.min(Math.max(page, 1), pages - 2) - 1) / (pages - 2)
      detail.size = 1 / (pages - 2)
    }

    this.dispatchEvent(new CustomEvent('relocate', { detail }))
    this.#scheduleNeighbor()
  }
  #canGoToIndex(index) {
    return Number.isInteger(index) && index >= 0 && index < this.sections.length
  }
  // A canceled zip read may still finish after a second request for the
  // same section. Share it until it settles and release the URL exactly once.
  #retain(index) {
    let source = this.#sources.get(index)
    if (!source) {
      const section = this.sections[index]
      const promise = Promise.resolve().then(() => section.load())
      this.#sources.set(index, source = { promise, count: 0 })
      const settled = src => {
        source.settled = true
        source.src = src
        if (!source.count) this.#unload(index, source)
      }
      promise.then(settled, () => settled(null))
    }
    source.count++
    return source.promise
  }
  #unload(index, source) {
    this.#sources.delete(index)
    if (source.src) this.sections[index].unload?.()
  }
  #release(index) {
    const source = this.#sources.get(index)
    if (source && !--source.count && source.settled) this.#unload(index, source)
  }
  #cancelIdle() {
    clearTimeout(this.#prepareTimer)
    if (this.#idle != null) window.cancelIdleCallback?.(this.#idle)
    this.#idle = null
  }
  #discardPrepared() {
    this.#cancelIdle()
    const stage = this.#prepared
    if (!stage) return
    if (this.#curl?.stage === stage) {
      this.#motion?.finish?.()
      this.#clearCurl()
    }
    this.#prepared = null
    stage.resume?.()
    stage.view?.destroy()
    this.#release(stage.index)
  }
  invalidatePreparedSection() {
    // A requested chapter still loading will use the latest settings when
    // its document arrives. Never cancel the user's navigation on resize.
    if (!this.#loading) this.#discardPrepared()
  }
  #scheduleNeighbor() {
    if (this.#destroyed || this.scrolled || this.#loading || !this.#view) return
    const { page, pages } = this
    if (!Number.isFinite(pages) || pages <= 2) return
    if (this.#lastPage != null && page !== this.#lastPage)
      this.#approach = Math.sign(page - this.#lastPage)
    this.#lastPage = page
    // One adjacent chapter at most. Do not warm the previous one just
    // because a regular forward turn landed on a chapter's first page.
    const dir = this.#approach < 0 && page <= 2 ? -1
      : this.#approach >= 0 && page >= pages - 3 ? 1 : 0
    const index = this.#adjacentIndex(dir)
    this.#cancelIdle()
    if (index != null && this.#prepared?.index === index) return
    this.#discardPrepared()
    if (index == null || !this.sections[index].canPrepare) return
    const start = () => {
      this.#idle = null
      if (!this.#destroyed && !this.#loading && !this.#motion && !this.#touchState &&
          index === this.#adjacentIndex(dir))
        this.#prepare(index)
    }
    // Let the visible page paint and rapid commands settle first.
    this.#prepareTimer = setTimeout(() => {
      if (window.requestIdleCallback) this.#idle = window.requestIdleCallback(start, { timeout: 500 })
      else start()
    }, 100)
  }
  #prepare(index) {
    this.#cancelIdle()
    if (this.#prepared?.index === index) return this.#prepared
    this.#discardPrepared()
    const stage = { index }
    this.#prepared = stage
    stage.pending = this.#loadStage(stage).catch(error => {
      if (this.#prepared === stage) {
        if (this.#loading) console.warn('Failed to load section', index, error)
        this.#discardPrepared()
      }
      return false
    })
    return stage
  }
  async #loadStage(stage) {
    const src = await this.#retain(stage.index)
    if (this.#prepared !== stage) return false
    if (!src) throw new Error('Missing chapter source')
    // Unpacking an EPUB is local. Creating the browsing context can request
    // external images, styles or fonts. Wait for a real turn in that case.
    if (!this.#loading && !this.sections[stage.index].canPrepare?.(src)) {
      await new Promise(resolve => { stage.resume = resolve })
      if (this.#prepared !== stage) return false
    }
    const view = stage.view = new View({
      onExpand: () => {
        if (this.#view === view && !this.#loading && !this.#motion && !this.#touchState)
          this.scrollToAnchor(this.#anchor, false, this.#pageAnchor)
      },
    })
    view.mount(this.#container)
    const doc = await view.load(src)
    if (this.#prepared !== stage || !doc) return false
    if (this.#language) {
      doc.documentElement.lang ||= this.#language.canonical ?? ''
      if (!this.#language.isCJK) doc.documentElement.dir ||= this.#language.direction ?? ''
    }
    if (doc.head) {
      const before = doc.createElement('style'), after = doc.createElement('style')
      doc.head.prepend(before)
      doc.head.append(after)
      this.#styleMap.set(doc, [before, after])
      this.#styleDocument(doc, this.#styles)
    }
    // A scrolled footnote extracts a fragment in its load handler, before
    // any measurements. It is never prepared speculatively.
    if (!this.scrolled || this.prepareChapter) {
      view.layout(direction => this.#beforeRender(direction, false), this.prepareChapter)
      stage.laidOut = true
    }
    stage.ready = true
    return true
  }
  #install(stage) {
    const { view, index } = stage
    const doc = view.document
    this.#prepared = null
    this.#view?.destroy()
    this.#release(this.#index)
    this.#view = view
    this.#index = index
    this.#loading.installed = true
    view.activate()
    if (stage.laidOut) this.#beforeRender(view.direction)
    // Only the active document can start narration, scripts, translation,
    // progress tracking, link handlers or annotation overlays.
    this.dispatchEvent(new CustomEvent('load', { detail: { doc, index } }))
    if (!stage.laidOut) view.layout(direction => this.#beforeRender(direction))
    this.dispatchEvent(new CustomEvent('create-overlayer', {
      detail: { doc, index, attach: overlayer => view.overlayer = overlayer },
    }))
  }
  #goTo(target) {
    const request = { queued: target.queued ?? 0, dir: target.dir }
    request.promise = this.#display(target, request)
    return request.promise
  }
  #interruptNavigation() {
    clearTimeout(this.#scrollEndTimer)
    cancelAnimationFrame(this.#pendingScrollFrame)
    const origin = this.#motion?.origin ?? this.#touchState?.startPage
    this.#stopMotion()
    this.#clearCurl()
    this.#touchState = null
    if (!this.scrolled && origin != null)
      this.#container[this.scrollProp] = this.#sign * origin * this.size
    this.#anchorScrollOffset = this.#container[this.scrollProp]
    this.#loading?.cancel?.()
    this.#loading = null
    this.#cancelIdle()
  }
  async #display({ index, anchor, select, pageAnchor, foldUntil = 0 }, request) {
    if (!this.#canGoToIndex(index) || this.#destroyed) return false
    this.#interruptNavigation()
    this.#loading = request
    try {
      if (index !== this.#index) {
        const stage = this.#prepare(index)
        stage.resume?.()
        const canceled = new Promise(resolve => { request.cancel = () => resolve(false) })
        if (!await Promise.race([stage.pending, canceled]) || this.#loading !== request ||
            this.#prepared !== stage || this.#destroyed) return false
        // At an immediate reversal the previous document has already been
        // released. Use the newly measured page if it arrived quickly enough.
        // Never keep a third document or queue a full animation after a wait.
        if (foldUntil && !request.queued && !this.#touchState && !this.#inputBlocked &&
            this.#useCurl && this.#neighborPreview(request.dir) === stage) {
          const remaining = foldUntil - performance.now()
          if (remaining > 100) {
            this.#loading = null
            return this.#settle(this.page, request.dir, 'page', this.size / remaining)
          }
        }
        // Resolve the CFI before activation, including the very first chapter.
        // A missing node must not expose the padding column as a valid page.
        if (typeof anchor === 'function') anchor = anchor(stage.view.document)
        this.#install(stage)
        if (this.#loading !== request || this.#destroyed) return false
      } else this.#discardPrepared()
      await this.scrollToAnchor((typeof anchor === 'function'
        ? anchor(this.#view.document) : anchor) ?? 0, select, pageAnchor)
      if (request !== this.#loading || this.#destroyed) return false
      this.#loading = null
      this.#approach = request.dir ?? 0
      this.#lastPage = null
      this.#scheduleNeighbor()
      if (request.queued) {
        const dir = Math.sign(request.queued)
        if (this.scrolled) await this.#turnPage(dir)
        else await this.#settle(this.page, dir, 'page', 0, request.queued - dir)
      }
      return true
    } catch (error) {
      if (this.#loading === request && !request.installed) this.#discardPrepared()
      console.warn('Failed to load section', index, error)
      return false
    } finally {
      if (this.#loading === request) this.#loading = null
    }
  }
  async goTo(target) {
    const navigation = ++this.#navigation
    if (target?.then) {
      this.#interruptNavigation()
      this.#discardPrepared()
      target = await target
    }
    if (this.#destroyed || navigation !== this.#navigation || !target) return false
    return this.#goTo(target)
  }
  get atStart() {
    return this.#adjacentIndex(-1) == null && this.page <= 1
  }
  get atEnd() {
    if (this.#adjacentIndex(1) != null) return false
    if (!this.scrolled) return this.page >= this.pages - 2
    return this.#remainingScroll < 1
  }
  get #remainingScroll() {
    // Scroll extents are rounded to CSS pixels, offsets may be fractional.
    const box = this.#container
    const limit = this.#vertical ? box.scrollWidth - box.clientWidth
      : box.scrollHeight - box.clientHeight
    return limit - this.start
  }
  #adjacentIndex(dir) {
    if (!dir) return
    for (let index = this.#index + dir; this.#canGoToIndex(index); index += dir)
      if (this.sections[index]?.linear !== 'no') return index
  }
  async #turnPage(dir, distance) {
    if (this.#destroyed) return
    ++this.#navigation
    if (this.#touchState && !this.scrolled) this.#onTouchCancel()
    if (this.#loading) {
      if (this.#loading.dir === -dir && !this.#loading.queued && !this.#loading.installed) {
        this.#loading.cancel?.()
        this.#loading = null
        this.#discardPrepared()
        return true
      }
      this.#loading.queued += dir
      return this.#loading.promise
    }
    if (!this.#view) return this.#goTo({ index: this.#adjacentIndex(dir) })
    this.#cancelIdle()
    if (this.#prepared && this.#prepared.index !== this.#adjacentIndex(dir) && !this.#motion)
      this.#discardPrepared()
    if (this.scrolled) {
      const remaining = dir < 0 ? this.start : this.#remainingScroll
      if (remaining >= 1)
        return this.#scrollTo(this.start + dir * Math.min(remaining, distance ?? this.size), 'page', true)
      return this.#goTo({ index: this.#adjacentIndex(dir), dir, anchor: dir < 0 ? 1 : 0 })
    }
    const motion = this.#motion
    if (motion) {
      if (motion.dir === dir || motion.queued || (!motion.dir && this.#curl?.dir === -dir)) {
        // Catch up to repeated commands without playing a backlog of folds.
        motion.queued += dir
        if (motion.queued) motion.finish?.()
        return motion.promise
      }
      const reverse = this.#settle(motion.origin, motion.dir + dir, 'page')
      if (this.#curl?.stage) return reverse.finally(() => {
        if (!this.#loading && !this.#motion) this.#discardPrepared()
      })
      return reverse
    }
    return this.#settle(this.page, dir, 'page')
  }
  prev(distance) {
    return this.#turnPage(-1, distance)
  }
  next(distance) {
    return this.#turnPage(1, distance)
  }
  prevSection() {
    return this.goTo({ index: this.#adjacentIndex(-1) })
  }
  nextSection() {
    return this.goTo({ index: this.#adjacentIndex(1) })
  }
  firstSection() {
    const index = this.sections.findIndex(section => section.linear !== 'no')
    return this.goTo({ index })
  }
  lastSection() {
    const index = this.sections.findLastIndex(section => section.linear !== 'no')
    return this.goTo({ index })
  }
  get readingBounds() {
    return this.#container.getBoundingClientRect()
  }
  getContents() {
    if (this.#view) return [{
      index: this.#index,
      overlayer: this.#view.overlayer,
      doc: this.#view.document,
    }]
    return []
  }
  #styleDocument(doc, styles) {
    const pair = this.#styleMap.get(doc)
    if (!pair) return false
    const [before, after] = pair
    // A script-created face can belong to multiple FontFaceSets. Reuse its
    // decoded glyph metrics on the very first layout of the next chapter.
    // Leave the CSS declaration in place on older WebViews.
    if (this.#font && typeof styles === 'string') {
      try {
        doc.fonts.add(this.#font.face)
        styles = styles.replace(this.#font.css, '')
      } catch {}
    }
    const [first, last] = Array.isArray(styles) ? styles : ['', styles ?? '']
    if (before.textContent === first && after.textContent === last) return false
    before.textContent = first
    after.textContent = last
    return true
  }
  setStyles(styles, font) {
    const changedFont = font?.css !== this.#font?.css
    if (changedFont) {
      if (this.#font) this.#view?.document?.fonts.delete(this.#font.face)
      this.#font = null
      if (font && window.FontFace) {
        try {
          const face = new FontFace(font.family, font.source, { weight: '100 900', display: 'swap' })
          this.#font = { css: font.css, face }
          // WebKit can transiently report 'error' while the promise is still
          // pending. Use the actual rejection to restore the CSS fallback.
          face.load().catch(() => {
            if (this.#destroyed || this.#font?.face !== face) return
            this.#font = null
            for (const view of [this.#view, this.#prepared?.view]) {
              if (!view?.document?.body) continue
              view.document.fonts.delete(face)
              if (this.#styleDocument(view.document, this.#styles)) view.scheduleExpand()
            }
          })
        } catch {}
      }
    }
    this.#styles = styles
    const view = this.#view
    if (!view || (!this.#styleDocument(view.document, styles) && !changedFont)) return
    this.invalidatePreparedSection()
    this.#applyBackground()
    view.scheduleExpand()
    view.document.fonts.ready.then(() => view.scheduleExpand())
  }
  get writingMode() {
    return this.#view?.writingMode
  }
  destroy() {
    if (this.#destroyed) return
    this.#destroyed = true
    this.#stopMotion()
    this.#clearCurl()
    this.#observer.disconnect()
    this.#loading?.cancel?.()
    this.#loading = null
    this.#discardPrepared()
    this.#view?.destroy()
    this.#release(this.#index)
    this.#view = null
    for (const type of this.#rootEvents) document.removeEventListener(type, this.#rootInput)
    this.#mediaQuery.removeEventListener('change', this.#mediaQueryListener)
    if (this.#pendingScrollFrame) {
      cancelAnimationFrame(this.#pendingScrollFrame)
      this.#pendingScrollFrame = null
    }
    if (this.#scrollEndTimer) {
      clearTimeout(this.#scrollEndTimer)
      this.#scrollEndTimer = null
    }
  }
}

customElements.define('foliate-paginator', Paginator)
