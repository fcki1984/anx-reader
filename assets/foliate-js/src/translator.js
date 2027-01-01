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

async function translate(text, sentences, isCurrent, inlineStatus) {
  const bridge = window.flutter_inappwebview
  if (sentences?.length > 1) {
    // The bridge translates a paragraph in one batch. It can return a single
    // paragraph instead if the service couldn't preserve sentence alignment.
    const result = await bridge.callHandler('translateText', text, sentences)
    if (!isCurrent() || hasText(result) || result == null) return result
    if (Array.isArray(result) && result.length === sentences.length && (inlineStatus || result.every(hasText)))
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

// These labels belong to the reader UI, never to the source selection,
// CFI text or narration, even while the translation service is slow.
function statusMark(element, label, retry) {
  const mark = element.ownerDocument.createElement(retry ? 'button' : 'span')
  mark.setAttribute('data-translation-mark', 'status')
  mark.setAttribute('data-anx-bilingual', '')
  mark.style.cssText = 'display:block;color:inherit;background:transparent;font:inherit;font-size:.85em;padding:.35em;border:0'
  mark.textContent = label
  if (retry) {
    mark.type = 'button'
    mark.style.textDecoration = 'underline'
    mark.addEventListener('click', event => {
      event.preventDefault()
      event.stopPropagation()
      retry()
    }, { once: true })
  }
  return mark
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
  #status
  #elements = new Map()
  #observer = new IntersectionObserver(entries => {
    for (const { target, isIntersecting } of entries) {
      const state = this.#elements.get(target)
      if (!state) continue
      state.nearby = isIntersecting
      if (isIntersecting) this.#translateElement(target, state)
    }
  }, { rootMargin: '1280px' })

  async setTranslationMode(mode, resetCache = false, options) {
    if (!Object.values(TranslationMode).includes(mode)) {
      console.warn(`Invalid translation mode: ${mode}`)
      return
    }
    if (!resetCache && mode === this.#translationMode) return
    this.#status = options?.inlineStatus && options.retry ? options : null
    this.#translationMode = mode
    const visible = []
    for (const [element, state] of this.#elements) {
      state.restore?.()
      state.restore = null
      state.pending = null
      if (resetCache) {
        delete state.paragraph
        delete state.sentence
        delete state.partial
      }
      if (!inlineMode(mode)) continue
      if (!this.#isNearby(element, state)) continue
      visible.push(this.#translateElement(element, state))
    }
    await Promise.all(visible)
    if (this.#translationMode !== mode) return
    const annotations = window.reader?.annotationsByValue
    if (annotations?.size) window.renderAnnotations(Array.from(annotations.values()))
  }

  #isNearby(element, state) {
    if (state.nearby !== undefined) return state.nearby
    // A mode change or a spoken chapter can precede the observer callback.
    const rect = element.getBoundingClientRect()
    const frame = element.ownerDocument.defaultView?.frameElement?.getBoundingClientRect()
    const x = frame?.left ?? 0, y = frame?.top ?? 0
    return rect.left + x < window.innerWidth && rect.right + x > 0 &&
      rect.top + y < window.innerHeight && rect.bottom + y > 0
  }

  async prepareNarration(doc) {
    // Translation-only replaces source nodes. Do not construct a cursor on
    // nodes that the currently visible translation is about to remove.
    if (this.#translationMode !== TranslationMode.TRANSLATION_ONLY) return
    const visible = []
    for (const [element, state] of this.#elements) {
      if (element.ownerDocument === doc && this.#isNearby(element, state))
        visible.push(state.pending ?? this.#translateElement(element, state))
    }
    await Promise.all(visible)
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
    let done
    const request = new Promise(resolve => { done = resolve })
    state.pending = request
    const isCurrent = () => state.pending === request && this.#elements.get(element) === state &&
      element.isConnected
    try {
      const status = this.#status
      const cached = state[key]
      const retry = () => {
        if (this.#elements.get(element) !== state) return
        state.restore?.()
        state.restore = null
        this.#translateElement(element, state)
      }
      const missing = () => status.cachedOnly
        ? statusMark(element, status.uncached)
        : statusMark(element, status.retry, retry)
      const pending = status && !status.cachedOnly && cached?.text !== text &&
        statusMark(element, status.loading)
      if (pending) {
        element.append(pending)
        state.restore = () => pending.remove()
      }
      let result
      if (cached?.text === text) result = cached.result
      else if (status && state.partial?.text === text && key === 'sentence') {
        // A retry only submits the lines that were missing.
        const old = state.partial.lines
        const gaps = sentences.filter((_, i) => !hasText(old[i]))
        const values = await translate(gaps.join(' '), gaps, isCurrent, true)
        const lines = Array.isArray(values) ? values : [values]
        let i = 0
        result = old.map(line => hasText(line) ? line : lines[i++])
      } else result = await translate(text, sentences, isCurrent, status)
      if (!isCurrent()) return
      if (pending) pending.remove()
      state.restore = null
      const partial = status && Array.isArray(result) && !result.every(hasText)
      if ((!Array.isArray(result) && !hasText(result)) || (partial && !result.some(hasText))) {
        if (status) {
          const label = missing()
          element.append(label)
          state.restore = () => label.remove()
        }
        return
      }
      if (partial) state.partial = { text, lines: result }
      else {
        delete state.partial
        state[key] = { text, result }
      }
      if (hasText(result)) state.paragraph = state[key]
      const lines = Array.isArray(result) ? result : [result]
      const wrappers = lines.map(line => hasText(line) ? translationSpan(element.ownerDocument, line, bySentence) : missing())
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
      done()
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
