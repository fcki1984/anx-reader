// Only move the two clipped layers. Neither scroll position nor the active
// chapter changes while a finger is down.
export const startChapterSlide = (content, direction, preview, vertical) => {
  const { element, hide } = preview()
  const axis = vertical ? 'Y' : 'X'
  const distance = direction * element.getBoundingClientRect()[vertical ? 'height' : 'width']
  const paint = progress => {
    content.style.transform = `translate${axis}(${-distance * progress}px)`
    element.style.transform = `translate${axis}(${distance * (1 - progress)}px)`
  }
  paint(0)
  return {
    paint, slide: true, ready: Promise.resolve(true),
    destroy() {
      content.style.transform = ''
      element.style.transform = ''
      hide()
    },
  }
}

// Capture only the face of the turning leaf. A root View Transition snapshot
// can be clipped but cannot independently rotate just its left or right half.
// Paint the visible line boxes on detached paper, without duplicating an
// iframe, running book code, or changing the selection and reading position.
const printedLeaf = (content, box, right, color) => {
  const started = performance.now()
  const frame = content.querySelector('iframe')
  const doc = frame?.contentDocument
  if (!doc?.body || (!doc.caretPositionFromPoint && !doc.caretRangeFromPoint)) return
  const { width, height, left, top } = box
  const half = width / 2
  const rect = frame.getBoundingClientRect()
  const x = left + (right ? half : 0) - rect.left, y = top - rect.top
  const paper = doc.createElement('canvas')
  paper.width = Math.ceil(half)
  paper.height = Math.ceil(height)
  const ctx = paper.getContext('2d')
  if (!ctx) return
  ctx.fillStyle = color
  ctx.fillRect(0, 0, half, height)
  const intersects = r => r.width > 0 && r.height > 0 &&
    r.right > x && r.left < x + half && r.bottom > y && r.top < y + height
  const caret = (x, y) => {
    const pos = doc.caretPositionFromPoint?.(x, y)
    if (pos) return [pos.offsetNode, pos.offset]
    const range = doc.caretRangeFromPoint?.(x, y)
    return [range?.startContainer, range?.startOffset]
  }
  const lines = doc.createRange()
  const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      // A complex chapter can exceed a frame budget even for a short page.
      // Keep the clipped snapshots and paper shading in that case.
      if ((++visited & 127) === 0 && performance.now() - started > 16)
        throw new Error('Leaf capture budget')
      if (node.nodeType === Node.TEXT_NODE)
        return node.data.trim() ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
      const bounds = node.getBoundingClientRect()
      if (bounds.width && bounds.height && !intersects(bounds)) return NodeFilter.FILTER_REJECT
      return node.localName === 'img' ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
    },
  })
  let printed = 0, visited = 0
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (node.localName === 'img') {
      const r = node.getBoundingClientRect()
      if (node.complete && node.naturalWidth && intersects(r)) {
        ctx.drawImage(node, r.left - x, r.top - y, r.width, r.height)
        printed++
      }
      continue
    }
    lines.selectNodeContents(node)
    const style = doc.defaultView.getComputedStyle(node.parentElement)
    if (style.visibility !== 'visible') continue
    const rects = lines.getClientRects()
    for (const r of rects) {
      if (!intersects(r)) continue
      if (performance.now() - started > 18) return
      const mid = (r.top + r.bottom) / 2
      let text = node.data
      if (rects.length > 1) {
        const [start, a] = caret(r.left + .1, mid), [end, b] = caret(r.right - .1, mid)
        if (start !== node || end !== node || a === b) return
        text = text.slice(Math.min(a, b), Math.max(a, b))
      }
      if (!text.trim()) continue
      ctx.font = style.font || `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`
      ctx.direction = style.direction
      ctx.textAlign = 'left'
      ctx.textBaseline = 'middle'
      ctx.fillStyle = style.color
      ctx.save()
      ctx.translate(r.left - x, mid - y)
      ctx.scale(r.width / (ctx.measureText(text).width || r.width), 1)
      ctx.fillText(text, 0, 0)
      ctx.restore()
      printed++
    }
  }
  return printed ? paper : null
}

// In reading order the recto lifts from the right, stands over the spine,
// then its verso comes to rest on the left. The two uncovered pages and
// the gutter never move. Mirroring the canvas handles backward and RTL turns.
const paintLeaf = (ctx, snapshot, box, direction, fromTop, progress, pages) => {
  const { width, height, left, top } = box
  const spine = width / 2
  const angle = Math.PI * progress
  const lift = Math.sin(angle)
  const reach = spine * Math.cos(angle)
  const outer = spine + reach
  const tip = Math.min(22, height * .05, Math.abs(reach) * .05) * lift * (fromTop ? -1 : 1)
  const x = value => left + (direction > 0 ? value : width - value)
  const start = x(0)
  const edge = [outer + tip, outer, outer - tip].map(n => Math.min(width, Math.max(0, n)))
  // The straight inner edge stays registered to the book's centre. Only
  // the outer edge bends as the reader lifts a corner.
  snapshot.clipPath = `polygon(${start}px ${top}px, ${x(edge[0])}px ${top}px,
    ${x(edge[1])}px ${top + height / 2}px, ${x(edge[2])}px ${top + height}px,
    ${start}px ${top + height}px)`
  ctx.clearRect(0, 0, width, height)
  if (progress === 0 || progress === 1) return
  const side = reach >= 0 ? 1 : -1
  const trace = () => {
    ctx.beginPath()
    ctx.moveTo(edge[0], 0)
    ctx.lineTo(edge[1], height / 2)
    ctx.lineTo(edge[2], height)
  }
  // The moving leaf casts a shadow on the stationary page below it.
  ctx.save()
  const extent = Math.min(110, spine * .36) * lift
  const shadow = ctx.createLinearGradient(outer - tip, 0, outer - tip + side * extent, 0)
  shadow.addColorStop(0, `rgba(0,0,0,${.32 * lift})`)
  shadow.addColorStop(1, 'rgba(0,0,0,0)')
  trace()
  const rim = side > 0 ? width : 0
  ctx.lineTo(rim, height)
  ctx.lineTo(rim, 0)
  ctx.fillStyle = shadow
  ctx.fill()
  trace()
  ctx.lineTo(spine, height)
  ctx.lineTo(spine, 0)
  ctx.clip()
  const paper = pages[side > 0 ? 0 : 1]
  if (paper) {
    ctx.save()
    ctx.globalAlpha = Math.min(1, lift * 4)
    if (direction < 0) ctx.transform(-1, 0, 0, 1, width, 0)
    const projected = Math.abs(reach)
    const x = direction === side ? spine : spine - projected
    ctx.transform(1, 0, -direction * 2 * tip / height, 1, direction * tip, 0)
    ctx.drawImage(paper, x, -lift * 5, projected, height + lift * 10)
    ctx.restore()
  }
  const roll = ctx.createLinearGradient(spine, 0, outer, 0)
  roll.addColorStop(0, `rgba(0,0,0,${.4 * lift})`)
  roll.addColorStop(.33, `rgba(0,0,0,${.13 * lift})`)
  roll.addColorStop(.74, `rgba(255,255,255,${.22 * lift})`)
  roll.addColorStop(1, `rgba(0,0,0,${.17 * lift})`)
  ctx.fillStyle = roll
  ctx.fillRect(0, 0, width, height)
  ctx.restore()
  trace()
  ctx.lineWidth = 1 + 2 * lift
  ctx.strokeStyle = `rgba(255,255,255,${.85 * lift})`
  ctx.stroke()
}

// The old root snapshot holds the printed page still. The live iframe
// previews an adjacent spread or a separately paginated chapter.
export const startPageCurl = (page, content, direction, fromTop, spread, preview) => {
  const box = page.getBoundingClientRect()
  const { width, height, left, top } = box
  const color = getComputedStyle(page).backgroundColor
  const canvas = document.createElement('canvas')
  canvas.setAttribute('aria-hidden', 'true')
  canvas.dataset.fold = spread ? 'leaf' : 'page'
  canvas.style.cssText = `position:fixed;pointer-events:none;view-transition-name:foliate-fold;
    left:${left}px;top:${top}px;width:${width}px;height:${height}px`
  canvas.width = width
  canvas.height = height
  const ctx = canvas.getContext('2d')
  if (!ctx) return null
  if (direction < 0) ctx.transform(-1, 0, 0, 1, width, 0)

  // Keep the snapshot alive until the finger lifts, even during a long pause.
  const style = document.createElement('style')
  style.textContent = `
    @keyframes foliate-hold { from { opacity:1 } to { opacity:1 } }
    ::view-transition-group(*), ::view-transition-image-pair(*),
    ::view-transition-new(*), ::view-transition-old(*) {
      animation:none; mix-blend-mode:normal; pointer-events:none
    }
    ::view-transition-group(foliate-fold) { z-index:2 }
    ::view-transition-old(root) { animation:foliate-hold 1s infinite; z-index:1 }
  `
  document.head.append(style)
  const snapshot = style.sheet.cssRules[style.sheet.cssRules.length - 1].style

  const pages = []
  const capture = (element, right) => {
    try { return printedLeaf(element, box, right, color) }
    catch { return null }
  }
  if (spread) pages[0] = capture(content, direction > 0)
  let lastProgress = 0
  const paint = progress => {
    lastProgress = progress
    if (spread) return paintLeaf(ctx, snapshot, box, direction, fromTop, progress, pages)
    const x = width * (1 - progress)
    const bend = Math.sin(progress * Math.PI)
    const tilt = Math.min(width * .18, height * .15) * bend * (fromTop ? -1 : 1)
    const x0 = x + tilt, x1 = x - tilt
    const toScreen = x => left + (direction > 0 ? x : width - x)
    const edge = toScreen(0)
    snapshot.clipPath = `polygon(${edge}px ${top}px, ${toScreen(x0)}px ${top}px,
      ${toScreen(x1)}px ${top + height}px, ${edge}px ${top + height}px)`
    ctx.clearRect(0, 0, width, height)
    if (progress === 0 || progress === 1) return

    // Reflect the outer two corners across the crease. The perpendicular
    // distance to that line also controls the light rolling over the paper.
    const slope = (x0 - x1) / height
    const reflect = (x, y) => {
      const dx = 2 * (width - x) / (1 + slope * slope)
      return [width - dx, y - dx * slope]
    }
    const radius = Math.min(80, width * .18) * bend
    const shade = ctx.createLinearGradient(x, height / 2,
      x + radius, height / 2 + slope * radius)
    shade.addColorStop(0, 'rgba(0,0,0,.4)')
    shade.addColorStop(1, 'rgba(0,0,0,0)')
    ctx.fillStyle = shade
    ctx.beginPath()
    ctx.moveTo(x0, 0)
    ctx.lineTo(width, 0)
    ctx.lineTo(width, height)
    ctx.lineTo(x1, height)
    ctx.fill()

    ctx.beginPath()
    ctx.moveTo(x0, 0)
    ctx.lineTo(...reflect(x0, 0))
    ctx.lineTo(...reflect(x1, height))
    ctx.lineTo(x1, height)
    ctx.closePath()
    ctx.shadowColor = 'rgba(0,0,0,.35)'
    ctx.shadowBlur = 10
    ctx.fillStyle = color
    ctx.fill()
    ctx.shadowBlur = 0
    const roll = ctx.createLinearGradient(x, height / 2,
      x - radius * 2, height / 2 - slope * radius * 2)
    roll.addColorStop(0, 'rgba(0,0,0,.24)')
    roll.addColorStop(.24, 'rgba(255,255,255,.23)')
    roll.addColorStop(1, 'rgba(0,0,0,.09)')
    ctx.fillStyle = roll
    ctx.fill()
  }

  let transition, neighbor
  const destroy = () => {
    if (!style.isConnected) return
    transition?.skipTransition()
    neighbor?.hide()
    content.style.visibility = ''
    content.style.transform = ''
    canvas.remove()
    style.remove()
  }
  try {
    transition = document.startViewTransition(() => {
      if (!style.isConnected) return
      if (preview) {
        neighbor = preview()
        content.style.visibility = 'hidden'
      } else content.style.transform = `translateX(${-direction * width}px)`
      if (spread) {
        pages[1] = capture(neighbor?.element ?? content, direction < 0)
        paint(lastProgress)
      }
      document.body.append(canvas)
    })
  } catch {
    destroy()
    return null
  }
  const ready = transition.ready.then(() => true, () => {
    destroy()
    return false
  })
  return { paint, destroy, ready }
}
