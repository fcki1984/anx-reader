// The old root snapshot holds the printed page still. The live iframe behind
// it previews the adjacent column, without scrolling or duplicating the book.
export const startPageCurl = (page, content, direction, fromTop) => {
  const { width, height, left, top } = page.getBoundingClientRect()
  const color = getComputedStyle(page).backgroundColor
  const canvas = document.createElement('canvas')
  canvas.setAttribute('aria-hidden', 'true')
  canvas.style.cssText = `position:fixed;pointer-events:none;view-transition-name:foliate-fold;
    left:${left}px;top:${top}px;width:${width}px;height:${height}px`
  canvas.width = width
  canvas.height = height
  const ctx = canvas.getContext('2d')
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

  const paint = progress => {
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

  const transition = document.startViewTransition(() => {
    if (!style.isConnected) return
    content.style.transform = `translateX(${-direction * width}px)`
    document.body.append(canvas)
  })
  const destroy = () => {
    transition.skipTransition()
    content.style.transform = ''
    canvas.remove()
    style.remove()
  }
  return { paint, destroy, ready: transition.ready.then(() => true, () => false) }
}
