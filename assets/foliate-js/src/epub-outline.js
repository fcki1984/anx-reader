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
        if (/\S/.test(node.data) && !node.parentElement.closest(skip)) return node
}

export async function scanEpubOutline(view, rule = null) {
    const pattern = rule ? new RegExp(rule.pattern,
        (rule.caseSensitive ? '' : 'i') + (rule.multiLine ? 'm' : '')) : null
    const fractions = view.getSectionFractions()
    const sections = view.book.sections
    const rows = []
    let lastYield = performance.now()
    for (const [i, section] of sections.entries()) {
        if (!section.createDocument || section.linear === 'no') continue
        const doc = await section.createDocument()
        if (!doc?.body) continue
        const start = fractions[i]?.fraction ?? i / sections.length
        const end = fractions[i + 1]?.fraction ?? (i + 1) / sections.length
        const candidates = doc.body.querySelectorAll(pattern ? blocks : headings)
        for (const [j, element] of candidates.entries()) {
            if (performance.now() - lastYield > 24) {
                await new Promise(resolve => setTimeout(resolve, 0))
                lastYield = performance.now()
            }
            if (element.closest(skip) || element.querySelector(blocks)) continue
            const label = element.textContent.trim().replace(/\s+/g, ' ')
            if (!label || label.length > 200) continue
            const rank = rankOf(label)
            if (pattern && !pattern.test(label)) {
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
                rank: rank || (element.matches(headings) ? structural : 2),
                fraction: start + (end - start) * j / candidates.length,
            })
        }
    }
    return rows
}

// Both publisher fragments and user-defined CFIs can point into one XHTML.
// Resolve them in the same detached document, never in the live reader.
export async function readChapter(view, href, { nextHref, maxChars } = {}) {
    if (!href) return ''
    const start = await view.resolveNavigation(href)
    const section = view.book.sections[start?.index]
    if (!section?.createDocument) return ''
    const doc = await section.createDocument()
    if (!doc?.body) return ''

    const range = doc.createRange()
    range.selectNodeContents(doc.body)
    const boundary = (location, atStart) => {
        const point = location.anchor?.(doc)
        if (point === 0 || !location.anchor) return atStart
        const node = point?.startContainer ?? point
        if (!node?.nodeType || !doc.body.contains(node)) return false
        const offset = point.startOffset ?? 0
        if (atStart) range.setStart(node, offset)
        else range.setEnd(node, offset)
        return true
    }
    if (!boundary(start, true)) return ''
    if (nextHref) {
        const end = await view.resolveNavigation(nextHref)
        if (end?.index === start.index && !boundary(end, false)) return ''
    }
    const fragment = range.cloneContents()
    for (const hidden of fragment.querySelectorAll('script,style,[hidden],[aria-hidden="true"]'))
        hidden.remove()
    for (const block of fragment.querySelectorAll(blocks + ',br'))
        block.after('\n')
    const text = fragment.textContent.replace(/\n\s*\n/g, '\n').trim()
    if (!(maxChars > 0) || text.length <= maxChars) return text
    const end = /[\uD800-\uDBFF]/.test(text[maxChars - 1]) ? maxChars - 1 : maxChars
    return text.slice(0, end)
}
