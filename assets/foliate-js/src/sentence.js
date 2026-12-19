// Offsets are UTF-16 indices, as used by Text.splitText and EPUB CFI.
const abbreviation = /(?:\b(?:mr|mrs|ms|dr|prof|sr|jr|st|vs|fig|no|e\.g|i\.e)|\b[a-z](?:\.[a-z])*)\.$/i

// Keep a selection that spans original sentences consistent with its CFI.
// A selection entirely inside one translated sentence still returns its text.
export function selectionText(range) {
  if (!range.commonAncestorContainer.querySelector?.('[data-anx-bilingual],[data-anx-hidden-source]'))
    return range.toString()
  const fragment = range.cloneContents()
  for (const el of fragment.querySelectorAll('[data-anx-bilingual],[data-anx-hidden-source]')) el.remove()
  return fragment.textContent
}

function* sentenceEnds(text) {
  const punctuation = /(?:[。！？!?]+|\.{2,}|…{2,}|\.)(?:["'”’」』】）》〉)\]]*)/g
  let match
  while ((match = punctuation.exec(text))) {
    const end = punctuation.lastIndex
    if (match[0] === '.') {
      // Keep decimals, URLs, initials and common titles together.
      if (/\w/.test(text[end] ?? '') || abbreviation.test(text.slice(Math.max(0, end - 20), end))) continue
    }
    yield end
  }
  yield text.length
}

const isNote = el => el.getAttribute('epub:type')?.split(/\s+/).includes('noteref')
  || el.getAttribute('role') === 'doc-noteref'
  || (el.matches('sup') && el.querySelector('a[href]'))
  || (el.matches('a[href]') && (el.querySelector('sup') || /^\s*\[?\d+\]?\s*$/.test(el.textContent)))

function readSource(element) {
  let source = ''
  const parts = []
  const visit = node => {
    if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE) {
      source += node.data
      parts.push({ node, end: source.length })
      return
    }
    if (node.nodeType !== Node.ELEMENT_NODE) return
    if (node.matches('script, style, rt, rp, [hidden], [data-translation-mark]')
        || node.style?.display === 'none' || node.style?.visibility === 'hidden') return
    if (isNote(node)) {
      const previous = parts.at(-1)
      if (previous) previous.note = node
      source += ' '
      return
    }
    if (node.matches('br')) source += '\n'
    for (const child of node.childNodes) visit(child)
  }
  visit(element)

  return { source: source.trimEnd(), parts }
}

// Build live ranges without ever splitting the book's text nodes. The same
// segmentation is used for interleaved translations and parallel reading.
export function* sentenceRanges(element) {
  const { source, parts } = readSource(element)
  let start = 0, index = 0
  for (const end of sentenceEnds(source)) {
    const text = source.slice(start, end).trim()
    const offset = text ? source.indexOf(text, start) : -1
    start = end
    if (!text) continue
    const range = element.ownerDocument.createRange()
    while (parts[index].end <= offset) index++
    const first = parts[index]
    range.setStart(first.node, first.node.length + offset - first.end)
    const limit = offset + text.length
    while (parts[index].end < limit) index++
    const last = parts[index]
    range.setEnd(last.node, last.node.length + limit - last.end)
    yield { text, range }
  }
}

// Keep inline markup and event listeners in the book. Only a text node
// containing a sentence boundary needs splitting.
export function readParagraph(element) {
  const { source, parts } = readSource(element)
  const text = source.trimStart()
  const sentences = []
  const boundaries = []
  let start = 0, index = 0
  for (const end of sentenceEnds(source)) {
    const sentence = source.slice(start, end).trim()
    start = end
    if (!sentence) continue
    sentences.push(sentence)
    if (end === source.length) break
    while (parts[index].end < end) index++
    const { node, end: partEnd, note } = parts[index]
    const offset = node.length - (partEnd - end)
    let after = node
    if (offset === node.length) {
      if (note) after = note
      while (after.parentNode !== element && !after.nextSibling) after = after.parentNode
    }
    // Never make a translated sentence part of a clickable link.
    if (after.parentElement?.closest('a')) return { text }
    boundaries.push({ after, offset })
  }
  return { text, sentences, boundaries }
}

export function insertSentences(element, boundaries, wrappers) {
  element.append(wrappers.at(-1))
  // Reverse order keeps offsets valid when several sentences share a node.
  for (let i = boundaries.length - 1; i >= 0; i--) {
    const { after, offset } = boundaries[i]
    if (after.nodeType !== Node.ELEMENT_NODE && offset < after.length) after.splitText(offset)
    after.after(wrappers[i])
  }
}

// Selection controls work on source text. Adjacent paragraphs must be in the
// same spine item so a single EPUB range can be restored after repagination.
const block = 'p,li,blockquote,h1,h2,h3,h4,h5,h6,dt,dd,div,pre'
const excluded = '[data-translation-mark],rt,rp,script,style,[hidden]'
const parent = node => node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement

function paragraphRange(element) {
  let result
  for (const { range } of sentenceRanges(element)) {
    if (!result) result = range
    else result.setEnd(range.endContainer, range.endOffset)
  }
  return result
}

export function sourceSelection(range, scope) {
  const start = parent(range.startContainer)
  const element = start.closest(block)
  if (!element || start.closest(excluded)) return
  if (scope === 'restore') return range
  if (scope === 'sentence') {
    for (const item of sentenceRanges(element)) {
      if (item.range.intersectsNode(range.startContainer) &&
          range.compareBoundaryPoints(Range.START_TO_END, item.range) > 0 &&
          range.compareBoundaryPoints(Range.END_TO_START, item.range) < 0)
        return item.range
    }
    return
  }
  if (scope === 'word') {
    const { source, parts } = readSource(element)
    const first = parts.find(p => p.node === range.startContainer)
    if (!first) return
    const position = first.end - first.node.length + range.startOffset
    const part = Intl.Segmenter
      ? new Intl.Segmenter(undefined, { granularity: 'word' }).segment(source).containing(position)
      : Array.from(source.matchAll(/[\p{L}\p{M}\p{N}]+/gu),
          m => ({ index: m.index, segment: m[0] }))
          .find(m => m.index <= position && m.index + m.segment.length > position)
    if (!part || !part.segment.trim()) return
    const offset = part.index, end = offset + part.segment.length
    const a = parts.find(p => p.end > offset), b = parts.find(p => p.end >= end)
    if (!a || !b) return
    const word = range.cloneRange()
    word.setStart(a.node, a.node.length + offset - a.end)
    word.setEnd(b.node, b.node.length + end - b.end)
    return word
  }
  if (scope === 'paragraph') return paragraphRange(element)
  if (scope !== 'previous') return
  const doc = element.ownerDocument
  const walk = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT)
  walk.currentNode = element
  for (let node = walk.previousNode(); node; node = walk.previousNode()) {
    if (!node.matches(block) || node.contains(element) || node.closest(excluded)
        || !node.getClientRects().length || node.querySelector(block)) continue
    const previous = paragraphRange(node)
    const last = parent(range.endContainer).closest(block)
    if (!previous || !last) continue
    const end = paragraphRange(last)
    if (!end) return
    previous.setEnd(end.endContainer, end.endOffset)
    return previous
  }
}

export function sourceQuote(range) {
  const copy = range.cloneContents()
  for (const node of copy.querySelectorAll(excluded)) node.remove()
  for (const node of copy.querySelectorAll(block + ',br')) node.after('\n')
  return copy.textContent.replace(/[ \t]*\n\s*/g, '\n').trim()
}

export const isAdjustedSelection = (doc, range) => {
  const last = doc.__anxAdjustedRange
  return !!last && !!range && last.startContainer === range.startContainer
    && last.endContainer === range.endContainer && last.startOffset === range.startOffset
    && last.endOffset === range.endOffset
}
