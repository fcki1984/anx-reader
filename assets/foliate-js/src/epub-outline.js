import { headingMatcher } from './heading-matcher.js'

// Scan detached spine documents. Neither the live text nor its CFI paths
// should change when a reader previews or applies an alternate outline.
const headings = 'h1,h2,h3,h4,h5,h6,[role="heading"]'
const blocks = headings + ',p,div,section,article,li,blockquote,pre'
const skip = 'nav,script,style,rt,rp,aside,[hidden],[aria-hidden="true"],[role="doc-toc"]'
const number = '[一二三四五六七八九十零〇百千万萬两兩0-9０-９]+'
const numbered = new RegExp('^(?:第' + number + '([卷部章节節回篇])|卷' + number + ')(?=$|[\\s：:、.·—-])')
const english = /^(volume|vol\.?|book|part|chapter|section)\s*(?:\d+|[ivxlcdm]+)(?=$|[\s:.-])/i

function rankOf(label) {
    const cn = label.match(numbered)
    if (cn) {
        if (!cn[1] || /[卷部]/.test(cn[1])) return 1
        return /[节節]/.test(cn[1]) ? 3 : 2
    }
    const en = label.match(english)
    if (en) return /^section$/i.test(en[1]) ? 3 : /^chapter$/i.test(en[1]) ? 2 : 1
    return 0
}

function firstText(doc, element) {
    const walker = doc.createTreeWalker(element, NodeFilter.SHOW_TEXT)
    for (let node = walker.nextNode(); node; node = walker.nextNode())
        if (/\S/.test(node.data) && !node.parentElement.closest(skip + ',' + note)) return node
}

const note = 'sup,[role="doc-noteref"],[epub\\:type~="noteref"]'
const tocLabel = /^(?:[总總]?目[录錄]|tableofcontents|contents)$/i

function headingLabel(element) {
    // Removing anchors from the real document would change later CFI paths.
    let text = element
    if (element.querySelector(note)) {
        text = element.cloneNode(true)
        for (const ref of text.querySelectorAll(note)) ref.remove()
    }
    return text.textContent.trim().replace(/\s+/g, ' ')
        .replace(/(?:\s*\[\d+\])+$/, '').trim()
}

// Locate publisher links in the same detached spine as the headings. Keep
// their href for navigation and a separate CFI for current-chapter lookup.
async function publisherAnchors(view) {
    const bySection = new Map()
    const visit = async (items, depth) => {
        for (const item of items ?? []) {
            const href = item.href || item.subitems?.[0]?.href
            const location = href && await view.resolveNavigation(href)
            if (!view.book.sections[location?.index]?.createDocument)
                throw new Error('Unresolved contents entry')
            const { index, anchor } = location
            if (!bySection.has(index)) bySection.set(index, [])
            bySection.get(index).push({ href, label: item.label, depth, anchor })
            await visit(item.subitems, depth + 1)
        }
    }
    await visit(view.book.toc, 1)
    return bySection
}

export async function scanEpubOutline(view, rule = null) {
    const publisher = rule?.supplement ? await publisherAnchors(view) : null
    const pattern = rule && !publisher ? new RegExp(rule.pattern,
        (rule.caseSensitive ? '' : 'i') + (rule.multiLine ? 'm' : '')) : null
    const matcher = pattern && globalThis.__anxHeadingWorker
        ? headingMatcher(globalThis.__anxHeadingWorker, pattern) : null
    try {
        return await scanSections(view, rule, publisher, pattern, matcher)
    } finally {
        matcher?.close()
    }
}

async function scanSections(view, rule, publisher, pattern, matcher) {
    const fractions = view.getSectionFractions()
    const sections = view.book.sections
    const rows = []
    let lastYield = performance.now()
    let inContents = false
    let lastLink
    for (const [i, section] of sections.entries()) {
        const links = publisher?.get(i) ?? []
        if (!section.createDocument || section.linear === 'no' && !links.length) continue
        const doc = await section.createDocument()
        if (!doc?.body) {
            if (links.length) throw new Error('Unreadable contents entry')
            continue
        }
        const start = fractions[i]?.fraction ?? i / sections.length
        const end = fractions[i + 1]?.fraction ?? (i + 1) / sections.length
        const candidates = doc.body.querySelectorAll(pattern ? blocks : headings)
        const anchors = links.map(({ anchor, ...link }) => {
            const target = anchor?.(doc) ?? (anchor ? null : 0)
            const node = target === 0 ? doc.body : target?.startContainer ?? target
            if (!node || !doc.body.contains(node)) throw new Error('Broken contents fragment')
            const range = doc.createRange()
            range.setStart(node, target?.startOffset ?? 0)
            range.collapse(true)
            return { ...link, node, position: view.getCFI(i, range) }
        })
        let cursor = 0
        const addLink = fraction => {
            const { node, label, href, depth, position } = anchors[cursor++]
            lastLink = { node, label }
            inContents = true
            // Publisher levels must always close the headings added since
            // the previous link, including before an existing subchapter.
            rows.push({ label, href, position, rank: depth, fraction })
        }
        const getLabel = element => element.closest(skip) || element.querySelector(blocks)
            ? null : headingLabel(element)
        const labels = matcher ? Array.from(candidates, getLabel) : null
        const matches = matcher ? await matcher.match(labels) : null
        for (const [j, element] of candidates.entries()) {
            if (performance.now() - lastYield > 24) {
                await new Promise(resolve => setTimeout(resolve, 0))
                lastYield = performance.now()
            }
            const fraction = start + (end - start) * j / candidates.length
            while (cursor < anchors.length) {
                const { node } = anchors[cursor]
                if (!element.contains(node) && !(node.compareDocumentPosition(element)
                    & Node.DOCUMENT_POSITION_FOLLOWING)) break
                addLink(fraction)
            }
            if (publisher && !inContents) continue
            const label = labels ? labels[j] : getLabel(element)
            if (!label || tocLabel.test(label.replace(/\s+/g, ''))) continue
            if (lastLink) {
                const duplicate = element.contains(lastLink.node) ||
                    label.replace(/\s/g, '') === lastLink.label?.replace(/\s/g, '')
                lastLink = null
                if (duplicate) continue
            }
            const rank = rankOf(label)
            if (pattern && !(matches ? matches[j] : pattern.test(label))) {
                // Keep the parents of a matching chapter or section. A mixed
                // outline also accepts section labels absent from the TXT rule.
                if (!rank || !(rule.id === 'default_chapter_rule'
                    || rule.id === 'cn_sections' && rank < 3
                    || ['cn_only_numeric', 'en_chapter_number'].includes(rule.id) && rank === 1)) continue
            }
            const first = firstText(doc, element)
            if (!first) continue
            const range = doc.createRange()
            range.setStart(first, first.data.search(/\S/))
            range.collapse(true)
            const structural = Number(element.getAttribute('aria-level')) || Number(element.localName[1]) || 1
            rows.push({
                href: view.getCFI(i, range),
                label,
                rank: publisher ? 100 + Math.min(9, Math.max(1, Math.floor(structural)))
                    : rank || (element.matches(headings) ? structural : 2),
                fraction,
            })
        }
        while (cursor < anchors.length) addLink(candidates.length ? end : start)
    }
    return rows
}

// Resolve only the requested document. Opening a discussion must not call
// goTo(), load the chapter into the renderer or change the reader's history.
export async function resolveTocLocation(view, href) {
    if (!href) return null
    const location = await view.resolveNavigation(href)
    const section = view.book.sections[location?.index]
    if (!section?.createDocument) return null
    const doc = await section.createDocument()
    if (!doc?.body) return null
    const target = location.anchor ? location.anchor(doc) : 0
    const node = target === 0 ? doc.body : target?.startContainer ?? target
    if (!node || !doc.body.contains(node)) return null
    const range = doc.createRange()
    if (target?.startContainer) range.setStart(node, target.startOffset)
    else {
        const first = firstText(doc, node)
        if (first) range.setStart(first, first.data.search(/\S/))
        else range.setStart(node, 0)
    }
    range.collapse(true)
    return view.getCFI(location.index, range)
}

// Anchors are DOM nodes (publisher fragments), ranges (CFIs) or zero
// (start of the document). A missing fragment must not widen the excerpt.
function setBoundary(range, doc, location, start) {
    const point = location.anchor ? location.anchor(doc) : 0
    const node = point === 0 ? doc.body : point?.startContainer ?? point
    if (!node?.nodeType || !doc.body.contains(node)) return false
    if (start) range.setStart(node, point.startOffset ?? 0)
    else range.setEnd(node, point.startOffset ?? 0)
    return true
}

// Read detached documents in spine order without loading or moving the view.
// With no outline, an explicit null ends at the book and an omitted boundary ends at the file.
export async function readChapter(view, href, { nextHref, maxChars, chapterHrefs } = {}) {
    const start = typeof href === 'number' ? { index: href } : href && await view.resolveNavigation(href)
    const { sections } = view.book
    if (!sections[start?.index]) return ''
    const end = nextHref && await view.resolveNavigation(nextHref)
    if (nextHref && (!sections[end?.index] || end.index < start.index)) return ''
    const boundaries = new Map()
    // Automatic context follows the next distinct text location, even when
    // the publisher lists a volume and its opening chapter in a different
    // order. A non-linear note is always a standalone document.
    const standalone = sections[start.index].linear === 'no'
    let last = standalone ? start.index
        : chapterHrefs || nextHref === null ? sections.length - 1 : end?.index ?? start.index
    for (const link of chapterHrefs ?? []) {
        if (link === href) continue
        const target = await view.resolveNavigation(link)
        if (!sections[target?.index] || target.index < start.index || target.index > last) continue
        if (!standalone && sections[target.index].linear === 'no') continue
        if (target.index > start.index) last = target.index
        if (!boundaries.has(target.index)) boundaries.set(target.index, [])
        boundaries.get(target.index).push(target)
    }
    const parts = []
    let length = 0
    for (let index = start.index; index <= last; index++) {
        const section = sections[index]
        if (index !== start.index && section.linear === 'no') continue
        const doc = await section.createDocument?.()
        if (!doc?.body) return ''
        const range = doc.createRange()
        range.selectNodeContents(doc.body)
        if (index === start.index && !setBoundary(range, doc, start, true)) return ''
        if (index === end?.index && !setBoundary(range, doc, end, false)) return ''
        let complete = false
        for (const boundary of boundaries.get(index) ?? []) {
            const candidate = range.cloneRange()
            if (!setBoundary(candidate, doc, boundary, false)) return ''
            // Different fragments can point to nested nodes at the same
            // chapter start. Do not stop on an alias or on an earlier link.
            if (candidate.compareBoundaryPoints(Range.END_TO_END, range) > 0) continue
            if (index === start.index && (candidate.collapsed || !candidate.toString().trim())) continue
            range.setEnd(candidate.endContainer, candidate.endOffset)
            complete = true
        }
        const fragment = range.cloneContents()
        for (const hidden of fragment.querySelectorAll('script,style,[hidden],[aria-hidden="true"]'))
            hidden.remove()
        for (const block of fragment.querySelectorAll(blocks + ',br'))
            block.after('\n')
        const text = fragment.textContent.replace(/\n\s*\n/g, '\n').trim()
        if (!text && complete) break
        if (!text) continue
        length += text.length + (parts.length ? 1 : 0)
        parts.push(text)
        if (complete || maxChars > 0 && length >= maxChars) break
    }
    const text = parts.join('\n')
    if (!(maxChars > 0) || text.length <= maxChars) return text
    const limit = /[\uD800-\uDBFF]/.test(text[maxChars - 1]) ? maxChars - 1 : maxChars
    return text.slice(0, limit)
}
