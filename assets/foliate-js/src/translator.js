import { insertSentences, readParagraph } from './sentence.js'

export const TranslationMode = {
  OFF: 'off',
  TRANSLATION_ONLY: 'translation-only',
  ORIGINAL_ONLY: 'original-only',
  BILINGUAL: 'bilingual',
  SENTENCE: 'sentence',
  PARALLEL: 'parallel'
}

if (typeof window !== 'undefined') window.TranslationMode = TranslationMode

const inlineMode = mode => mode === TranslationMode.BILINGUAL ||
  mode === TranslationMode.TRANSLATION_ONLY || mode === TranslationMode.SENTENCE

const hasText = value => value?.removed === true || typeof value === 'string' && value.trim().length > 0

async function translate(text, sentences, isCurrent) {
  const bridge = window.flutter_inappwebview
  if (sentences?.length > 1) {
    // The bridge translates a paragraph in one batch. It can return a single
    // paragraph instead if the service couldn't preserve sentence alignment.
    const result = await bridge.callHandler('translateText', text, sentences)
    if (!isCurrent() || hasText(result) || result == null) return result
    if (Array.isArray(result) && result.length === sentences.length && result.every(hasText))
      return result
  }
  return bridge.callHandler('translateText', text)
}

function* paragraphs(root) {
  for (const child of root.children) {
    if (child.matches('pre, code, math, style, script, svg, [hidden], [data-translation-mark]')) continue
    // A paragraph composed entirely of inline markup is still one request.
    if (child.matches('p, h1, h2, h3, h4, h5, h6, figcaption, dt')
        || (!child.querySelector('p, div, section, li, dd, tr') &&
          Array.from(child.childNodes).some(node =>
            node.nodeType === Node.TEXT_NODE && node.data.trim() ||
            node.matches?.('span, a, em, b, strong, i')))) {
      yield child
    } else yield* paragraphs(child)
  }
}

function translationSpan(doc, text, bySentence) {
  const span = doc.createElement('span')
  span.className = 'translated-text'
  span.setAttribute('data-translation-mark', bySentence ? 'sentence' : '1')
  if (text?.removed === true) {
    span.style.setProperty('display', 'none', 'important')
    return span
  }
  span.style.display = 'block'
  span.style.marginTop = '0.2em'
  span.textContent = text
  return span
}

function hideOriginal(element) {
  const restore = []
  for (const node of element.childNodes) {
    if (node.nodeType === Node.ELEMENT_NODE) {
      const style = node.getAttribute('style')
      restore.push(() => style == null ? node.removeAttribute('style') : node.setAttribute('style', style))
      node.setAttribute('style', 'display: none !important')
      node.setAttribute('data-anx-hidden-source', '')
      restore.push(() => node.removeAttribute('data-anx-hidden-source'))
    } else if (node.nodeType === Node.TEXT_NODE) {
      const text = node.data
      restore.push(() => { node.data = text })
      node.data = ''
    }
  }
  return () => restore.forEach(fn => fn())
}

export class Translator {
  #translationMode = TranslationMode.OFF
  #elements = new Map()
  #observer = new IntersectionObserver(entries => {
    for (const { target, isIntersecting } of entries) {
      const state = this.#elements.get(target)
      if (!state) continue
      state.nearby = isIntersecting
      if (isIntersecting) this.#translateElement(target, state)
    }
  }, { rootMargin: '1280px' })

  async setTranslationMode(mode, resetCache = false) {
    if (!Object.values(TranslationMode).includes(mode)) {
      console.warn(`Invalid translation mode: ${mode}`)
      return
    }
    if (!resetCache && mode === this.#translationMode) return
    this.#translationMode = mode
    const visible = []
    for (const [element, state] of this.#elements) {
      state.restore?.()
      state.restore = null
      state.pending = null
      if (resetCache) {
        delete state.paragraph
        delete state.sentence
      }
      if (!inlineMode(mode)) continue
      if (state.nearby === undefined) {
        // A mode can be set before the observer's first callback. Account
        // for the offset of a horizontally paginated chapter in its iframe.
        const rect = element.getBoundingClientRect()
        const frame = element.ownerDocument.defaultView?.frameElement?.getBoundingClientRect()
        const x = frame?.left ?? 0, y = frame?.top ?? 0
        if (rect.left + x >= window.innerWidth || rect.right + x <= 0 ||
            rect.top + y >= window.innerHeight || rect.bottom + y <= 0) continue
      } else if (!state.nearby) continue
      visible.push(this.#translateElement(element, state))
    }
    await Promise.all(visible)
    if (this.#translationMode !== mode) return
    const annotations = window.reader?.annotationsByValue
    if (annotations?.size) window.renderAnnotations(Array.from(annotations.values()))
  }

  getTranslationMode() {
    return this.#translationMode
  }

  get paragraphs() {
    return this.#elements.keys()
  }

  paragraphAt(element) {
    for (let el = element; el; el = el.parentElement)
      if (this.#elements.has(el)) return el
  }

  observeDocument(doc) {
    if (!doc) return
    const elements = Array.from(paragraphs(doc.body || doc.documentElement))
    for (const element of elements) {
      if (this.#elements.has(element)) continue
      this.#elements.set(element, {})
      this.#observer.observe(element)
    }
    doc.defaultView?.addEventListener('pagehide', () => {
      for (const element of elements) {
        this.#observer.unobserve(element)
        this.#elements.delete(element)
      }
    }, { once: true })
  }

  async #translateElement(element, state) {
    const mode = this.#translationMode
    if (!inlineMode(mode) ||
        state.pending || state.restore) return
    const bySentence = mode === TranslationMode.SENTENCE
    const { text, sentences, boundaries } = bySentence
      ? readParagraph(element) : { text: element.innerText?.trim() }
    if (!text) return
    const key = sentences?.length > 1 ? 'sentence' : 'paragraph'
    const request = {}
    state.pending = request
    const isCurrent = () => state.pending === request && this.#elements.get(element) === state &&
      element.isConnected
    try {
      const cached = state[key]
      const result = cached?.text === text ? cached.result : await translate(text, sentences, isCurrent)
      if (!isCurrent() || (!Array.isArray(result) && !hasText(result))) return
      state[key] = { text, result }
      if (hasText(result)) state.paragraph = state[key]
      const lines = Array.isArray(result) ? result : [result]
      const wrappers = lines.map(line => translationSpan(element.ownerDocument, line, bySentence))
      for (const wrapper of wrappers) wrapper.setAttribute('data-anx-translation-position', '')
      const restore = mode === TranslationMode.TRANSLATION_ONLY ? hideOriginal(element) : null
      if (!restore) for (const wrapper of wrappers) {
        // Only extra bilingual lines are excluded from source ranges. A
        // translation-only wrapper is the text to select and narrate.
        wrapper.setAttribute('data-anx-bilingual', '')
        // The variables live on the book root, so a paper change recolors
        // visible translations without another translation request.
        const style = wrapper.style
        style.border = 'none'
        style.borderRadius = '0.4em'
        style.padding = '0.3em 0.55em'
        style.marginBlock = '0.25em 0.85em'
        style.textIndent = '0'
        style.backgroundColor = 'rgba(128, 128, 128, 0.12)'
        if (CSS.supports('color', 'color-mix(in srgb, black, white)')) {
          style.backgroundColor = 'color-mix(in srgb, var(--anx-ink, currentColor) 8%, var(--anx-paper, transparent))'
          style.color = 'color-mix(in srgb, var(--anx-ink, currentColor) 88%, var(--anx-paper, currentColor))'
        }
      }
      state.restore = () => {
        for (const wrapper of wrappers) wrapper.remove()
        if (wrappers.length > 1) element.normalize()
        restore?.()
      }
      if (Array.isArray(result)) insertSentences(element, boundaries, wrappers)
      else element.append(wrappers[0])
    } catch (error) {
      if (!isCurrent()) return
      state.restore?.()
      state.restore = null
      console.warn('Translation failed:', error)
    } finally {
      if (state.pending === request) state.pending = null
    }
  }

  clearTranslations() {
    this.#observer.disconnect()
    for (const state of this.#elements.values()) state.restore?.()
    this.#elements.clear()
  }

  destroy() {
    this.clearTranslations()
  }
}
