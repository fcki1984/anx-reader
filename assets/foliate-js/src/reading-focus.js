import { readParagraph, sentenceRanges } from './sentence.js'

// Keep the chapter, its pagination and all source nodes intact. Only the
// current passage is displayed in a sibling of the paginator.
const css = `
/* The app has no explicit height on foliate-view. A block host with an
   auto height collapses around the size-contained paginator. */
:host { position:relative; display:block; height:100%; }
foliate-paginator, #anx-parallel, #anx-thoughts { opacity:0!important; pointer-events:none!important; }
#anx-reading-focus {
  position:absolute; inset:0; z-index:8; display:flex; flex-direction:column;
  box-sizing:border-box; padding:min(var(--top),18vh) 0 min(var(--bottom),18vh); overflow:hidden;
}
#anx-reading-focus #background {
  position:absolute; inset:0; z-index:-1; pointer-events:none;
}
#anx-reading-focus article {
  flex:1; min-height:0; overflow:auto; overscroll-behavior:contain;
  touch-action:pan-y; display:flex; flex-direction:column; padding:0 clamp(16px,6vw,68px);
}
#anx-reading-focus p {
  margin:auto; padding:1em 0; width:fit-content; max-width:32em; flex:none;
  white-space:pre-line; overflow-wrap:anywhere; user-select:text; -webkit-user-select:text;
}
#anx-reading-focus nav {
  display:flex; align-items:center; justify-content:center; flex-wrap:wrap;
  padding:6px 0; gap:4px; font:15px system-ui,sans-serif;
}
#anx-reading-focus button {
  font:inherit; border:0; color:inherit; padding:0 10px; height:44px; min-width:44px;
  border-radius:22px; background:transparent; cursor:pointer; touch-action:manipulation;
}
#anx-reading-focus button[data-symbol] { font-size:26px }
#anx-reading-focus button[aria-pressed=true] {
  font-weight:600; box-shadow:inset 0 0 0 1px currentColor;
  background:color-mix(in srgb,currentColor 8%,transparent);
}
#anx-reading-focus button:disabled { opacity:.28; cursor:default; }
`

const blocks = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,dt,dd,figcaption,td,div,section,article,body'
const paragraphs = doc => Array.from(doc.querySelectorAll(blocks)).filter(el => {
  if (el.closest('[hidden],[data-translation-mark],script,style') ||
      el.querySelector(blocks) || !el.textContent.trim()) return false
  // An iframe can already be loaded but still have a zero-sized first frame.
  if (doc.defaultView.getComputedStyle(el).visibility === 'hidden') return false
  if (!el.getClientRects().length) {
    for (let parent = el; parent; parent = parent.parentElement)
      if (doc.defaultView.getComputedStyle(parent).display === 'none') return false
  }
  return true
})

export class ReadingFocus {
  #view
  #root = document.createElement('section')
  #scroll = document.createElement('article')
  #text = document.createElement('p')
  #buttons = {}
  #items = []
  #section
  #paragraph = 0
  #sentence = 0
  #sentences = []
  #bySentence = false
  #moving = false
  #range
  #swipe
  #timer

  constructor(view, labels = {}) {
    this.#view = view
    this.#root.id = 'anx-reading-focus'
    this.#root.setAttribute('aria-label', labels.help ?? 'Focus reading')
    const style = document.createElement('style')
    style.textContent = css
    const nav = document.createElement('nav')
    const button = (key, label, action, symbol) => {
      const button = document.createElement('button')
      this.#buttons[key] = button
      button.dataset.action = key
      if (symbol) button.dataset.symbol = ''
      button.textContent = symbol ?? labels[key] ?? label
      button.setAttribute('aria-label', labels[key] ?? label)
      button.onclick = action
      nav.append(button)
    }
    button('previous', 'Previous', () => this.move(-1), '‹')
    button('paragraph', 'Paragraph', () => this.#switch(false))
    button('sentence', 'Sentence', () => this.#switch(true))
    button('next', 'Next', () => this.move(1), '›')
    button('close', 'Exit focus reading', () => {
      view.setReadingFocus(false)
      view.dispatchEvent(new Event('reading-focus-close'))
    }, '×')
    this.#scroll.append(this.#text)
    this.#scroll.addEventListener('touchstart', e => {
      this.#swipe = e.touches.length === 1 ? e.touches[0] : null
    }, { passive: true })
    this.#scroll.addEventListener('touchend', e => {
      if (!this.#swipe || e.touches.length || !window.getSelection().isCollapsed) return
      const dx = e.changedTouches[0].clientX - this.#swipe.clientX
      const dy = e.changedTouches[0].clientY - this.#swipe.clientY
      if (Math.abs(dx) > Math.max(50, Math.abs(dy) * 2))
        dx > 0 ? view.goLeft() : view.goRight()
    }, { passive: true })
    this.#scroll.addEventListener('scroll', () => {
      clearTimeout(this.#timer)
      this.#timer = setTimeout(() => this.#rememberScroll(), 160)
    })
    this.#root.append(style, this.#scroll, nav)
  }

  open() {
    const { renderer, lastLocation } = this.#view
    const current = renderer.getContents()[0]
    if (!current) return false
    let range = lastLocation?.range
    if (lastLocation?.cfi) {
      try {
        range = this.#view.resolveCFI(lastLocation.cfi).anchor(current.doc) ?? range
      } catch { /* use the visible range if the edition has changed */ }
    }
    if (!this.#load(current, range)) return false
    const background = renderer.shadowRoot.querySelector('#background')
    if (background) this.#root.prepend(background.cloneNode(false))
    renderer.inert = true
    this.#view.shadowRoot.append(this.#root)
    this.#render()
    return true
  }

  #load({ doc, index }, range, direction = 1) {
    const items = paragraphs(doc)
    let i = direction > 0 ? 0 : items.length - 1
    if (range?.startContainer.ownerDocument === doc) {
      const start = items.findIndex(el => range.intersectsNode(el))
      if (start >= 0) i = start
    }
    for (; items[i]; i += direction) {
      const parts = Array.from(sentenceRanges(items[i]))
      if (!parts.length) continue
      this.#items = items
      this.#section = index
      this.#paragraph = i
      this.#sentences = parts
      this.#sentence = direction > 0 ? 0 : parts.length - 1
      if (range) {
        const first = parts.findIndex(part =>
          part.range.compareBoundaryPoints(Range.START_TO_END, range) > 0)
        if (first >= 0) this.#sentence = first
      }
      this.#range = null
      return true
    }
    return false
  }

  #adjacent(dir, from = this.#section) {
    const sections = this.#view.book.sections
    for (let i = from + dir; sections[i]; i += dir)
      if (sections[i].linear !== 'no') return i
  }

  async move(dir) {
    if (this.#moving) return
    const next = this.#sentence + dir
    if (this.#bySentence && this.#sentences[next]) {
      this.#sentence = next
    } else {
      let i = this.#paragraph + dir
      for (; this.#items[i]; i += dir) {
        const parts = Array.from(sentenceRanges(this.#items[i]))
        if (!parts.length) continue
        this.#paragraph = i
        this.#sentences = parts
        this.#sentence = this.#bySentence && dir < 0 ? parts.length - 1 : 0
        break
      }
      if (!this.#items[i]) {
        let index = this.#adjacent(dir)
        if (index == null) return
        this.#moving = true
        try {
          const renderer = this.#view.renderer
          while (index != null) {
            await renderer.goTo({ index, anchor: dir > 0 ? 0 : 1 })
            if (!this.#root.isConnected) return
            const current = renderer.getContents()[0]
            if (current?.index !== index) return
            if (this.#load(current, null, dir)) break
            index = this.#adjacent(dir, index)
          }
          if (index == null) {
            // An illustration-only appendix is not a reading unit.
            const old = this.#paragraph
            await renderer.goTo({ index: this.#section })
            if (!this.#root.isConnected) return
            this.#items = paragraphs(renderer.getContents()[0].doc)
            this.#sentences = Array.from(sentenceRanges(this.#items[old]))
            this.#buttons[dir > 0 ? 'next' : 'previous'].disabled = true
            this.#anchor()
            return
          }
          if (!this.#bySentence) this.#sentence = 0
        } finally {
          this.#moving = false
        }
      }
    }
    this.#render()
    this.#anchor()
  }

  #switch(bySentence) {
    if (bySentence === this.#bySentence || this.#moving) return
    this.#rememberScroll()
    this.#bySentence = bySentence
    this.#render()
    this.#anchor()
  }

  #rememberScroll() {
    if (this.#moving || this.#bySentence || !this.#root.isConnected ||
        this.#scroll.scrollHeight <= this.#scroll.clientHeight) return
    const top = this.#scroll.getBoundingClientRect().top + 2
    const first = Array.from(this.#text.children).findIndex(el => el.getBoundingClientRect().bottom > top)
    if (first >= 0 && this.#sentence !== first) {
      this.#sentence = first
      this.#anchor()
    }
  }

  #anchor() {
    // Translation may have split or rejoined text nodes since the last redraw.
    const element = this.#items[this.#paragraph]
    const range = this.#sentences[this.#sentence]?.range
    if (!range) return
    this.#range = range.cloneRange()
    this.#range.collapse(true)
    const renderer = this.#view.renderer
    renderer.scrollToAnchor(!this.#sentence && renderer.scrolled ? element : this.#range.cloneRange())
  }

  position(index) {
    return index === this.#section && this.#range?.startContainer.isConnected ? this.#range : null
  }

  #render() {
    clearTimeout(this.#timer)
    const element = this.#items[this.#paragraph]
    const style = element.ownerDocument.defaultView.getComputedStyle(element)
    const renderer = this.#view.renderer
    const root = this.#root.style
    for (const edge of ['top', 'bottom']) {
      const margin = parseFloat(renderer.getAttribute(edge + '-margin')) || 0
      root.setProperty('--' + edge, Math.max(6, margin) + 'px')
    }
    // The renderer host is transparent. Use the same ink and paper together,
    // even when a publisher forces a dark paragraph color in night mode.
    const theme = element.ownerDocument.defaultView.getComputedStyle(element.ownerDocument.documentElement)
    root.color = theme.getPropertyValue('--anx-ink').trim() || style.color
    root.backgroundColor = theme.getPropertyValue('--anx-paper').trim()
      || renderer.getAttribute('background-color') || 'white'
    for (const prop of ['fontFamily', 'fontSize', 'lineHeight', 'letterSpacing', 'fontWeight', 'direction'])
      this.#text.style[prop] = style[prop]
    this.#text.replaceChildren()
    if (this.#bySentence) {
      this.#text.textContent = this.#sentences[this.#sentence].text
    } else {
      const source = readParagraph(element).text
      let offset = 0
      for (const { text } of this.#sentences) {
        const end = source.indexOf(text, offset) + text.length
        const part = document.createElement('span')
        part.textContent = source.slice(offset, end)
        this.#text.append(part)
        offset = end
      }
    }
    this.#scroll.scrollTop = 0
    const current = this.#text.children[this.#sentence]
    if (current && this.#sentence && this.#scroll.scrollHeight > this.#scroll.clientHeight)
      this.#scroll.scrollTop = current.getBoundingClientRect().top - this.#scroll.getBoundingClientRect().top
    this.#buttons.sentence.setAttribute('aria-pressed', this.#bySentence)
    this.#buttons.paragraph.setAttribute('aria-pressed', !this.#bySentence)
    this.#buttons.previous.disabled = !this.#paragraph &&
      (!this.#bySentence || !this.#sentence) && this.#adjacent(-1) == null
    this.#buttons.next.disabled = this.#paragraph === this.#items.length - 1 &&
      (!this.#bySentence || this.#sentence === this.#sentences.length - 1) && this.#adjacent(1) == null
  }

  relocate() {
    if (this.#moving) return
    const current = this.#view.renderer.getContents()[0]
    if (current && current.index !== this.#section &&
        this.#load(current, this.#view.lastLocation?.range)) this.#render()
  }

  follow(range) {
    if (this.#moving) return
    const current = this.#view.renderer.getContents()[0]
    if (current?.doc !== range?.startContainer?.ownerDocument) return
    if (this.#load(current, range)) this.#render()
  }

  destroy() {
    clearTimeout(this.#timer)
    this.#rememberScroll()
    this.#view.renderer.inert = false
    this.#root.remove()
  }
}
