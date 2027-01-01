import { textWalker } from './text-walker.js'

// Conversion paths and section numbers are not portable between different
// parsers. Resolve against the source edition, checking the occurrence count
// before navigating. Never promote a partial scan to a verified position.
export async function resolveSearchPassage(view, { quote, occurrence, totalOccurrences }, reveal = true) {
    const compact = text => text.replace(/\s+/gu, '')
    if (!quote || !Number.isSafeInteger(occurrence) || occurrence < 0 ||
        !Number.isSafeInteger(totalOccurrences) || totalOccurrences <= occurrence) return null
    const needle = compact(quote).toLowerCase()
    if (!needle) return null
    let count = 0, cfi, expected = quote
    // TXT rendering partitions are not real chapter boundaries. Count on the
    // whole source and anchor the beginning if the quote spans two frames.
    const locate = text => {
        let start = -1
        const lower = text.toLowerCase()
        for (let at = lower.indexOf(needle); at >= 0; at = lower.indexOf(needle, at + needle.length))
            if (count++ === occurrence) start = at
        return start
    }
    const plain = view.book.plainText
    let position = plain ? locate(compact(plain)) : -1
    for (const [index, section] of view.book.sections.entries()) {
        if (!section.createDocument && section.linear === 'no') continue
        if (plain && position >= section.compactLength) {
            position -= section.compactLength
            continue
        }
        const doc = await section.createDocument()
        if (!doc?.body) return null
        for (const range of textWalker(doc, function* (strings, makeRange) {
            const parts = strings.map(compact)
            const text = parts.join('')
            const at = plain ? position : locate(text)
            if (at < 0 || at >= text.length) return
            const point = offset => {
                let i = 0
                while (offset >= parts[i].length) offset -= parts[i++].length
                const node = strings[i]
                for (let j = 0; j < node.length; j++)
                    if (!/\s/u.test(node[j]) && offset-- === 0) return [i, j]
            }
            const [start, a] = point(at)
            const [end, b] = point(Math.min(text.length, at + needle.length) - 1)
            if (plain) expected = compact(quote).slice(0, text.length - at)
            yield makeRange(start, a, end, b + 1)
        })) cfi = view.getCFI(index, range)
        if (plain || count > totalOccurrences) break
    }
    return count === totalOccurrences && cfi && (!reveal || await view.showBookPassage(cfi, expected)) ? cfi : null
}

// A search excerpt has ellipses and a shortened context. Reopen just the
// selected chapter offscreen and expand the matching range to its paragraph.
// For plain text, or markup without paragraph elements, retain the actual
// line instead of taking the complete section.
export async function readSearchPassage(view, cfi, match) {
    if (!match || !cfi) return null
    const resolved = await view.resolveNavigation(cfi)
    if (!resolved?.anchor) return null
    const doc = await view.book.sections[resolved.index]?.createDocument()
    if (!doc?.body) return null
    const range = resolved.anchor(doc)
    if (!range || range.toString() !== match) return null
    const block = node => node.parentElement?.closest('p,li,h1,h2,h3,h4,h5,h6,dt,dd,td,th,figcaption')
    const expand = (node, offset, start) => {
        const parent = block(node)
        if (parent) {
            for (const boundary of textWalker(parent, function* (strings, makeRange) {
                if (strings.length) yield makeRange(0, 0, strings.length - 1, strings.at(-1).length)
            })) {
                if (start) range.setStart(boundary.startContainer, boundary.startOffset)
                else range.setEnd(boundary.endContainer, boundary.endOffset)
                return
            }
        }
        if (node.nodeType !== 3) return
        if (start) range.setStart(node, node.data.slice(0, offset).lastIndexOf('\n') + 1)
        else {
            const end = node.data.indexOf('\n', offset)
            range.setEnd(node, end < 0 ? node.data.length : end)
        }
    }
    expand(range.startContainer, range.startOffset, true)
    expand(range.endContainer, range.endOffset, false)
    const text = range.toString().trim()
    if (!text || !text.includes(match.trim())) return null
    return { text, cfi: view.getCFI(resolved.index, range) }
}

// Raw UTF-8 editions (including Markdown) are read as their source text.
// Keep markup inert and preserve offsets in both detached and rendered DOMs.
export async function makePlainBook(file) {
    const text = (await file.text()).replace(/\r\n?/g, '\n')
    const sections = []
    const toc = []
    for (let start = 0; start < text.length;) {
        const next = text.indexOf('\n', start + 65536)
        const end = next < 0 ? text.length : next + 1
        const part = text.slice(start, end)
        start = end
        const id = sections.length
        const html = '<!doctype html><html><head><meta charset="utf-8"></head><body>' +
            '<div style="white-space:pre-wrap;overflow-wrap:anywhere">' +
            part.replaceAll('&', '&amp;').replaceAll('<', '&lt;') + '</div></body></html>'
        const blob = new Blob([html], { type: 'text/html;charset=utf-8' })
        let url
        sections.push({
            id, size: blob.size, compactLength: part.replace(/\s+/gu, '').length,
            load: () => url ??= URL.createObjectURL(blob),
            createDocument: () => new DOMParser().parseFromString(html, 'text/html'),
            unload: () => {
                if (url) URL.revokeObjectURL(url)
                url = undefined
            },
        })
        toc.push({ label: '正文 ' + (id + 1), href: String(id) })
    }
    return {
        sections, toc, plainText: text, metadata: { title: file.name.split('/').pop() },
        getCover: () => null,
        resolveHref: href => ({ index: Number(href) }),
        splitTOCHref: href => [Number(href)],
        getTOCFragment: doc => doc.body,
        destroy: () => sections.forEach(section => section.unload()),
    }
}
