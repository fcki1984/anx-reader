// The original EPUB remains the coordinate system for annotations and progress.
// Sentence translations may split this node later. epubcfi combines the CFI
// chunk first, so its original first text node still identifies the mapping.
const offsets = new WeakMap()
const sources = new WeakMap()

function chapterNodes(doc) {
    const nodes = []
    if (!doc?.body) return nodes
    const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_TEXT)
    while (walker.nextNode()) {
        const node = walker.currentNode
        if (!node.data.trim() || node.parentElement?.closest(
            'script,style,noscript,svg,math,textarea,[hidden],[data-translation-mark]')) continue
        nodes.push(node)
    }
    return nodes
}

export const originalTexts = doc =>
    sources.get(doc) ?? chapterNodes(doc).map(node => node.data)

export async function replaceChapter(doc, replace) {
    const nodes = chapterNodes(doc)
    const input = nodes.map(node => node.data)
    sources.set(doc, input)
    const updates = await replace(input)
    if (!Array.isArray(updates)) return
    for (const [i, text, passes] of updates) {
        const node = nodes[i]
        if (!node || node.data !== input[i] || typeof text !== 'string') continue
        node.data = text
        if (passes.length) offsets.set(node, passes)
    }
}

function mapBoundary(edits, offset, forward, start) {
    const a = forward ? 0 : 2, b = 2 - a
    let shift = 0
    for (let i = 0; i < edits.length; i += 4) {
        const from = edits[i+a], end = edits[i+a+1]
        if (offset < from) break
        const to = edits[i+b], last = edits[i+b+1]
        // A deletion collapses two boundaries. A selection beginning there
        // belongs after the removed text, one ending there belongs before it.
        if (offset === from && (end > from || !start)) return to
        if (offset < end) return start ? to : last
        shift = last - end
    }
    return offset + shift
}

export function mapOffset(chunk, offset, forward, start) {
    if (offset == null) return offset
    const passes = offsets.get(Array.isArray(chunk) ? chunk[0] : chunk)
    if (!passes) return offset
    return forward
        ? passes.reduce((n, edits) => mapBoundary(edits, n, true, start), offset)
        : passes.reduceRight((n, edits) => mapBoundary(edits, n, false, start), offset)
}
