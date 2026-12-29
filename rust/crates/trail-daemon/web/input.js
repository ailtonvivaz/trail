// A person's finger and keyboard on the mirror, and the trail every touch leaves.
import { client, post } from './daemon.js'
import { calm } from './motion.js'

const TRAIL = 300, RIPPLE = 500
const clamp = value => Math.max(0, Math.min(1, value))

/** A single ribbon that thins behind the finger, and the ring of a short tap. It draws only while there is a touch. */
export class TouchTrail {
  #points = []
  #releasedAt = 0
  #tap = false
  #frame = 0

  constructor(canvas) { this.canvas = canvas }

  begin(point, color) {
    if (calm.matches) return
    this.clear()
    const scale = Math.min(2, devicePixelRatio || 1), { clientWidth: width, clientHeight: height } = this.canvas
    Object.assign(this.canvas, { width: Math.ceil(width * scale), height: Math.ceil(height * scale) })
    Object.assign(this, { scale, color, unit: Math.max(width, height) / 700 })
    this.#points = [{ ...point, t: performance.now() }]
    this.#releasedAt = 0
    this.#tap = false
    this.#frame = requestAnimationFrame(now => this.#draw(now))
  }

  move(point) {
    const points = this.#points, last = points.at(-1), t = performance.now()
    if (!last || this.#releasedAt) return
    if (Math.hypot(point.x - last.x, point.y - last.y) < 1) { last.t = t; return }
    points.push({ ...point, t })
    while (points.length > 2 && t - points[1].t > 400) points.shift()
  }

  end(tap) {
    if (!this.#points.length || this.#releasedAt) return
    this.#releasedAt = performance.now()
    this.#tap = tap
  }

  clear() {
    cancelAnimationFrame(this.#frame)
    this.#points = []
    this.canvas.width = this.canvas.height = 0
  }

  #draw(now) {
    const context = this.canvas.getContext('2d'), since = this.#releasedAt ? now - this.#releasedAt : 0
    if (this.#releasedAt && since > RIPPLE) return this.clear()
    context.setTransform(this.scale, 0, 0, this.scale, 0, 0)
    context.clearRect(0, 0, this.canvas.width, this.canvas.height)
    if (this.#tap) this.#ring(context, clamp(since / RIPPLE))
    else {
      const line = smoothed(this.#points.filter((point, i, all) => now - point.t < TRAIL || now - (all[i + 1]?.t ?? 0) < TRAIL))
      if (line.length > 1) ribbon(context, line, now, this.unit, this.color)
    }
    this.#frame = requestAnimationFrame(next => this.#draw(next))
  }

  #ring(context, progress) {
    const eased = 1 - (1 - progress) ** 3, radius = 11 * (.7 + 1.8 * eased) * this.unit, { x, y } = this.#points.at(-1)
    const circle = (r, width, style) => {
      Object.assign(context, { lineWidth: width * this.unit, strokeStyle: style })
      context.beginPath()
      context.arc(x, y, r, 0, 7)
      context.stroke()
    }
    circle(radius + 1.6 * this.unit, .75, `rgba(255,255,255,${.4 * (1 - eased)})`)
    circle(radius, 2.5, `rgba(${this.color},${.95 * (1 - eased)})`)
  }
}

/**
 * The cursor over the screen: the ring the trail draws under the finger, with a dot where it lands. Lighter while it
 * hovers; an X in the agent's color while somebody else holds the device.
 */
export function touchCursor(unit, color, look) {
  const diameter = 18 * unit, side = Math.max(6, Math.ceil(diameter + 6)), middle = side / 2, stroke = diameter / 18, reach = .16 * diameter, thin = Math.max(1, .057 * diameter)
  const [fill, line, dot] = look === 'pressed' ? [.3, 1, 1] : [.15, .55, .8]
  const circle = (radius, paint) => `<circle cx="${middle}" cy="${middle}" r="${radius}" ${paint}/>`
  const cross = (paint, opacity, width) => `<path d="M${middle - reach} ${middle - reach}l${2 * reach} ${2 * reach}M${middle + reach} ${middle - reach}l${-2 * reach} ${2 * reach}" stroke="${paint}" stroke-opacity="${opacity}" stroke-width="${width}" stroke-linecap="round"/>`
  const ink = `rgb(${color})`, drawing = `<svg xmlns="http://www.w3.org/2000/svg" width="${side}" height="${side}" fill="none">`
    + circle(diameter / 2, 'stroke="#000" stroke-opacity=".14" stroke-width="2.5"')
    + circle(diameter / 2, 'stroke="#fff" stroke-opacity=".4" stroke-width=".75"')
    + circle(diameter / 2, `fill="${ink}" fill-opacity="${fill}"`)
    + circle(diameter / 2 - stroke, `stroke="${ink}" stroke-opacity="${line}" stroke-width="${2 * stroke}"`)
    + (look === 'blocked' ? cross('#fff', .35, thin + .75) + cross(ink, .8, thin) : circle(1.75, 'fill="#fff" fill-opacity=".4"') + circle(1.25, `fill="${ink}" fill-opacity="${dot}"`))
    + '</svg>'
  return `url("data:image/svg+xml,${encodeURIComponent(drawing)}") ${Math.floor(middle)} ${Math.floor(middle)}, ${look === 'blocked' ? 'not-allowed' : 'pointer'}`
}

/** A Catmull-Rom curve through the samples; one glued to the last is the hand's tremor and is left out. */
function smoothed(points) {
  const kept = []
  points.forEach((point, i) => {
    const last = kept.at(-1)
    if (!last || i === points.length - 1 || Math.hypot(point.x - last.x, point.y - last.y) >= 4) kept.push(point)
  })
  if (kept.length < 2) return kept
  const length = kept.slice(1).reduce((sum, point, i) => sum + Math.hypot(point.x - kept[i].x, point.y - kept[i].y), 0)
  const step = Math.max(2.5, length / 240), curve = [kept[0]]
  for (let i = 1; i < kept.length; i++) {
    const b = kept[i - 1], c = kept[i], a = kept[i - 2] ?? b, d = kept[i + 1] ?? c
    const count = Math.max(1, Math.ceil(Math.hypot(c.x - b.x, c.y - b.y) / step))
    for (let j = 1; j <= count; j++) {
      const f = j / count, axis = k => .5 * (2 * b[k] + (c[k] - a[k]) * f + (2 * a[k] - 5 * b[k] + 4 * c[k] - d[k]) * f * f + (3 * b[k] - a[k] - 3 * c[k] + d[k]) * f ** 3)
      curve.push({ x: axis('x'), y: axis('y'), t: b.t + (c.t - b.t) * f })
    }
  }
  return curve
}

function ribbon(context, line, now, unit, color) {
  const reached = [0]
  for (let i = 1; i < line.length; i++) reached.push(reached[i - 1] + Math.hypot(line[i].x - line[i - 1].x, line[i].y - line[i - 1].y))
  const total = Math.max(.001, reached.at(-1)), sides = line.map((point, i) => {
    const before = line[Math.max(0, i - 1)], after = line[Math.min(line.length - 1, i + 1)], span = Math.hypot(after.x - before.x, after.y - before.y) || 1
    const life = Math.min(clamp(1 - (now - point.t) / TRAIL), reached[i] / total), half = 4 * unit * life
    const x = (after.y - before.y) / span * half, y = (after.x - before.x) / span * half
    return { life, half, left: [point.x - x, point.y + y], right: [point.x + x, point.y - y] }
  })
  const alive = sides.findIndex(side => side.life > .002)
  if (alive < 0 || alive >= line.length - 1) return
  const shown = sides.slice(alive), head = line.at(-1), tail = line[alive], half = shown.at(-1).half
  const ink = context.createLinearGradient(tail.x, tail.y, head.x, head.y)
  ink.addColorStop(0, `rgba(${color},.35)`)
  ink.addColorStop(.5, `rgba(${color},.8)`)
  ink.addColorStop(1, `rgba(${color},.9)`)
  // A path that comes back on itself has no tail end to fade towards.
  context.fillStyle = Math.hypot(head.x - tail.x, head.y - tail.y) < total * .4 ? `rgba(${color},.8)` : ink
  context.beginPath()
  shown.forEach(side => context.lineTo(...side.left))
  shown.reverse().forEach(side => context.lineTo(...side.right))
  context.closePath()
  context.moveTo(head.x + half, head.y)
  context.arc(head.x, head.y, half, 0, 2 * Math.PI, true)
  context.fill()
}

const EDGE = 24, TAP = .01
const inside = ({ x, y }) => x >= 0 && x <= 1 && y >= 0 && y <= 1

/**
 * One finger on the mirror. `mirror`: node, screen (the element that holds the pointer, and its cursor, during a touch), screenAt(event) → point of the screen (0…1, outside it too), near(point, pixels),
 * toDevice(point), local(point), trail, stream(), blocked() → true when somebody else holds the device, focus().
 */
export function followPointer(mirror) {
  let gesture = null, waiting = null, travelled = 0, start = null, last = null, held = null
  const hold = (screen, pointerId) => {
    screen.setPointerCapture(pointerId)
    screen.classList.add('pressed')
    held = { screen, pointerId }
  }
  const reset = () => {
    gesture = waiting = start = last = null
    if (!held) return
    held.screen.classList.remove('pressed')
    if (held.screen.hasPointerCapture(held.pointerId)) held.screen.releasePointerCapture(held.pointerId)
    held = null
  }
  const begin = point => {
    gesture = { id: crypto.randomUUID() }
    start = last = point
    travelled = 0
    mirror.stream()?.pointer(gesture, 'began', mirror.toDevice(point))
    mirror.trail.begin(mirror.local(point), mirror.color())
  }
  const cancel = () => {
    if (gesture) {
      mirror.stream()?.pointer(gesture, 'cancelled', mirror.toDevice(last))
      mirror.trail.clear()
    }
    reset()
  }
  /** Where a drag from outside crossed the screen's edge: an edge swipe counts only from a touch that begins on it. */
  const crossing = (outside, within) => {
    let near = 1, far = 0
    const at = f => ({ x: outside.x + (within.x - outside.x) * f, y: outside.y + (within.y - outside.y) * f })
    for (let i = 0; i < 20; i++) { const middle = (near + far) / 2; if (inside(at(middle))) near = middle; else far = middle }
    return at(near)
  }

  mirror.node.addEventListener('pointerdown', event => {
    if (held || event.button || !event.isPrimary || event.target.closest('button')) return
    const point = mirror.screenAt(event)
    if (!point || !inside(point) && !mirror.near(point, EDGE)) return
    event.preventDefault()
    if (mirror.blocked()) return
    mirror.focus()
    hold(mirror.screen, event.pointerId)
    if (inside(point)) begin(point)
    else waiting = point
  })
  mirror.node.addEventListener('pointermove', event => {
    if (event.pointerId !== held?.pointerId) return
    if (mirror.blocked(true)) return cancel()
    const point = mirror.screenAt(event)
    if (!point) return cancel()
    if (waiting) {
      if (!inside(point)) { waiting = point; return }
      const edge = crossing(waiting, point)
      waiting = null
      begin(edge)
    }
    // A finger that left the screen does not come back as the same touch.
    if (!inside(point)) return cancel()
    travelled = Math.max(travelled, Math.hypot(point.x - start.x, point.y - start.y))
    last = point
    mirror.stream()?.pointer(gesture, 'moved', mirror.toDevice(point))
    for (const sample of event.getCoalescedEvents?.() ?? []) mirror.trail.move(mirror.local(mirror.screenAt(sample)))
    mirror.trail.move(mirror.local(point))
  })
  mirror.node.addEventListener('pointerup', event => {
    if (event.pointerId !== held?.pointerId) return
    if (!gesture) return reset()
    const point = mirror.screenAt(event)
    if (!point || !inside(point)) return cancel()
    const place = mirror.toDevice(point)
    if (travelled) mirror.stream()?.pointer(gesture, 'moved', place)
    mirror.stream()?.pointer(gesture, 'ended', place)
    mirror.trail.end(travelled < TAP)
    reset()
  })
  const interrupted = event => { if (event.pointerId === held?.pointerId) cancel() }
  mirror.node.addEventListener('pointercancel', interrupted)
  // A child can lose implicit touch capture when the screen takes it.
  mirror.node.addEventListener('lostpointercapture', event => {
    if (event.target === held?.screen) interrupted(event)
  })
  return cancel
}

const KEYS = {
  Enter: 'return', Backspace: 'deleteBackward', Tab: 'tab', Escape: 'escape',
  ArrowUp: 'arrowUp', ArrowDown: 'arrowDown', ArrowLeft: 'arrowLeft', ArrowRight: 'arrowRight',
}

/** The keyboard goes to the device while `field` has the focus. A text field, so accents and input methods work. */
export function followKeyboard(field, { stream, deviceId, blocked, failed }) {
  let pending = [], sending = false
  const drain = async () => {
    if (sending) return
    sending = true
    while (pending.length) {
      const entry = pending.shift()
      try {
        if (entry.deviceId !== deviceId()) continue
        if (entry.text) await stream()?.command('type', { text: entry.text })
        else await post('/v0/input-actions', {
          deviceId: entry.deviceId, ...client, actionId: crypto.randomUUID(), action: { scope: 'physical', kind: 'pressKey', key: entry.key },
          completion: { mode: 'dispatch', timeoutMilliseconds: 5000, pollIntervalMilliseconds: 50, quietWindowMilliseconds: 100 },
        })
      } catch (error) {
        pending = []
        failed(error)
      }
    }
    sending = false
  }
  const enqueue = entry => {
    const last = pending.at(-1)
    if (entry.text && last?.text && last.deviceId === deviceId()) last.text += entry.text
    else pending.push({ ...entry, deviceId: deviceId() })
    drain()
  }
  const take = () => {
    const typed = field.value
    field.value = ''
    if (typed && !blocked()) enqueue({ text: typed })
  }
  field.addEventListener('keydown', event => {
    if (event.isComposing || event.ctrlKey && !event.altKey || event.metaKey) return
    const key = KEYS[event.key]
    if (!key) return
    event.preventDefault()
    if (!blocked()) enqueue({ key })
  })
  field.addEventListener('input', event => { if (!event.isComposing) take() })
  field.addEventListener('compositionend', take)
}
