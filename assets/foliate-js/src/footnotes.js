const getTypes = el => new Set(el?.getAttributeNS?.('http://www.idpf.org/2007/ops', 'type')?.split(' '))
const getRoles = el => new Set(el?.getAttribute?.('role')?.split(' '))

const isSuper = el => {
    const { verticalAlign } = getComputedStyle(el)
    return verticalAlign === 'super' || /^\d/.test(verticalAlign)
}

const refTypes = ['biblioref', 'glossref', 'noteref']
const refRoles = ['doc-biblioref', 'doc-glossref', 'doc-noteref']
const isFootnoteReference = a => {
    const types = getTypes(a)
    const roles = getRoles(a)
    return {
        yes: refRoles.some(r => roles.has(r)) || refTypes.some(t => types.has(t)),
        maybe: () => !types.has('backlink') && !roles.has('doc-backlink')
            && (isSuper(a) || a.children.length === 1 && isSuper(a.children[0])
                || isSuper(a.parentElement)),
    }
}

const getReferencedType = el => {
    const types = getTypes(el)
    const roles = getRoles(el)
    return roles.has('doc-biblioentry') || types.has('biblioentry') ? 'biblioentry'
        : roles.has('definition') || types.has('glossdef') ? 'definition'
            : roles.has('doc-endnote') || types.has('endnote') || types.has('rearnote') ? 'endnote'
                : roles.has('doc-footnote') || types.has('footnote') ? 'footnote'
                    : roles.has('note') || types.has('note') ? 'note' : null
}

const isInline = 'a, span, sup, sub, em, strong, i, b, small, big'
const extractFootnote = (doc, anchor) => {
    let el = anchor(doc)
    const target = el
    while (el.matches(isInline)) {
        const parent = el.parentElement
        if (!parent) break
        el = parent
    }
    if (el === doc.body) {
        const sibling = target.nextElementSibling
        if (sibling && !sibling.matches(isInline)) return sibling
        throw new Error('Failed to extract footnote')
    }
    return el
}

export class FootnoteHandler extends EventTarget {
    detectFootnotes = true
    #currentView
    #request = 0
    #cancelPending
    close() {
        ++this.#request
        this.#cancelPending?.()
        this.#cancelPending = null
        const view = this.#currentView
        this.#currentView = null
        if (view) {
            this.dispatchEvent(new CustomEvent('close', { detail: { view } }))
            view.close?.()
        }
    }
    #showFragment(book, { index, anchor }, href, currentRequest) {
        const view = document.createElement('foliate-view')
        this.#currentView = view
        return new Promise((resolve, reject) => {
            const cancel = () => resolve()
            this.#cancelPending = cancel
            const finish = () => {
                if (this.#cancelPending === cancel) this.#cancelPending = null
                resolve()
            }
            view.addEventListener('load', e => {
                try {
                    if (currentRequest !== this.#request) return finish()
                    const { doc } = e.detail
                    const el = anchor(doc)
                    const type = getReferencedType(el)
                    const hidden = el?.matches?.('aside') && type === 'footnote'
                    if (el) {
                        const range = el.startContainer ? el : doc.createRange()
                        if (!el.startContainer) {
                            if (el.matches('li, aside')) range.selectNodeContents(el)
                            else range.selectNode(el)
                        }
                        const frag = range.extractContents()
                        doc.body.replaceChildren()
                        doc.body.appendChild(frag)
                    }
                    const detail = { view, href, type, hidden, target: el }
                    this.dispatchEvent(new CustomEvent('render', { detail }))
                    finish()
                } catch (e) {
                    reject(e)
                }
            })
            view.open(book)
                .then(() => {
                    if (currentRequest !== this.#request) {
                        view.close?.()
                        return false
                    }
                    this.dispatchEvent(new CustomEvent('before-render', { detail: { view } }))
                    return true
                })
                .then(active => active && view.goTo(index))
                .catch(error => {
                    if (currentRequest === this.#request) {
                        if (this.#cancelPending === cancel) this.#cancelPending = null
                        reject(error)
                    }
                    else finish()
                })
        })
    }
    handle(book, e) {
        const { a, href } = e.detail
        const { yes, maybe } = isFootnoteReference(a)
        if (!yes && !(this.detectFootnotes && maybe())) return
        e.preventDefault()
        // Invalidate the previous note before resolving its replacement. Even
        // an old rejection must not make the reader follow the link instead.
        this.close()
        const request = this.#request
        return Promise.resolve().then(() => book.resolveHref(href)).then(target => {
            if (request !== this.#request) return
            const fragment = yes ? target : {
                index: target.index, anchor: doc => extractFootnote(doc, target.anchor),
            }
            return this.#showFragment(book, fragment, href, request)
        }).catch(error => {
            if (request !== this.#request) return
            this.close()
            throw error
        })
    }
}
