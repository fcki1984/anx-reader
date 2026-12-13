// Offsets are UTF-16 indices, as used by Text.splitText and EPUB CFI.
const abbreviation = /(?:\b(?:mr|mrs|ms|dr|prof|sr|jr|st|vs|fig|no|e\.g|i\.e)|\b[a-z](?:\.[a-z])*)\.$/i

// Keep a selection that spans original sentences consistent with its CFI.
// A selection entirely inside one translated sentence still returns its text.
export function selectionText(range) {
  if (!range.commonAncestorContainer.querySelector?.('[data-translation-mark="sentence"]'))
    return range.toString()
  const fragment = range.cloneContents()
  for (const el of fragment.querySelectorAll('[data-translation-mark="sentence"]')) el.remove()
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
