// The device on the stage: its frame as the daemon drew it, the screen inside, its physical buttons and the light around it.
import { client, post, postForBlob } from './daemon.js'
import { artwork, isAndroid, isPhysical } from './devices.js'
import * as geometry from './geometry.js'
import { ACCENT, BRANDS, glow } from './glow.js'
import { icon } from './icons.js'
import { GLOW, SETTLE, SMOOTH_45, animate, leave, transition } from './motion.js'
import { text } from './text.js'
import { TouchTrail, touchCursor } from './input.js'

/** Shaken in the hand: sideways points and degrees of each swing, smaller every time. */
const SWINGS = [[-7, -1.6], [7, 1.6], [-5, -1.1], [4, .7], [-2, -.3]], SWING = 60
const PADDING = 22, BUTTON_ROOM = 40, REVEAL = 80, HIDE = 112
const BUTTONS = { volumeUp: 'volume-up', volumeDown: 'volume-down', power: 'side-button', action: 'action-button', cameraControl: 'camera-control' }
const dark = matchMedia('(prefers-color-scheme: dark)')

/** Decoded once per page: the daemon names each picture by its content. */
const pictures = new Map()
function picture(deviceId, revision, layer) {
  const kept = pictures.get(layer.sha256)
  if (kept) return kept
  const loading = postForBlob('/v0/device-frame-assets', { deviceId, revision, sha256: layer.sha256, ...client })
    .then(blob => loaded(URL.createObjectURL(new Blob([blob], { type: layer.contentType }))))
  pictures.set(layer.sha256, loading)
  loading.catch(() => pictures.delete(layer.sha256))
  return loading
}
async function loaded(address) {
  const image = new Image()
  image.src = address
  await image.decode()
  return image
}
/** The last frame of each device seen: coming back to one draws it at once, while the daemon is asked again. */
const frames = new Map()
const inline = ({ png }) => `data:image/png;base64,${png}`

function place(node, rect, within) {
  Object.assign(node.style, {
    left: `${(rect.x - within.x) / within.width * 100}%`, top: `${(rect.y - within.y) / within.height * 100}%`,
    width: `${rect.width / within.width * 100}%`, height: `${rect.height / within.height * 100}%`,
  })
}
const whole = size => ({ x: 0, y: 0, width: size.width, height: size.height })

/** The part of a layer's picture that is drawn, cut out only when it is not all of it. */
function cut(image, layer) {
  const { sourceRect: part, pixelSize } = layer
  if (!part.x && !part.y && part.width === pixelSize.width && part.height === pixelSize.height) return image
  const canvas = document.createElement('canvas')
  Object.assign(canvas, { width: Math.round(part.width), height: Math.round(part.height) })
  canvas.getContext('2d').drawImage(image, part.x, part.y, part.width, part.height, 0, 0, canvas.width, canvas.height)
  return canvas
}

/** The case's outline in frame pixels, read from its picture: buttons stick out of a few rows, the case out of most. */
function outline(image, layer, frame) {
  const width = 240, height = Math.max(1, Math.round(width * frame.frameSize.height / frame.frameSize.width)), canvas = document.createElement('canvas')
  Object.assign(canvas, { width, height })
  const context = canvas.getContext('2d', { willReadFrequently: true }), scale = width / frame.frameSize.width, to = layer.destinationRect
  context.drawImage(cut(image, layer), to.x * scale, to.y * scale, to.width * scale, to.height * scale)
  const { data } = context.getImageData(0, 0, width, height), solid = (x, y) => data[(y * width + x) * 4 + 3] > 127
  const median = values => values.sort((a, b) => a - b)[values.length >> 1]
  const edge = (length, across, hit) => {
    const found = []
    for (let i = Math.round(length * .2); i < length * .8; i += 2) for (let j = 0; j < across; j++) if (hit(i, j)) { found.push(j); break }
    return found.length ? median(found) : 0
  }
  const left = edge(height, width, (y, x) => solid(x, y)), right = edge(height, width, (y, x) => solid(width - 1 - x, y))
  const top = edge(width, height, (x, y) => solid(x, y)), bottom = edge(width, height, (x, y) => solid(x, height - 1 - y))
  return { x: left / scale, y: top / scale, width: (width - left - right) / scale, height: (height - top - bottom) / scale }
}

// Two mirrored cubics per corner. The first two controls lie on the straight edge,
// so the curvature starts at zero and the two halves meet on the diagonal.
function continuousOutline(w, h, radius) {
  const reach = radius * 1.5, d = radius * .3
  const path = [
    `M ${reach} 0 H ${w - reach}`,
    `C ${w - radius} 0 ${w - 2 * d} 0 ${w - d} ${d} S ${w} ${radius} ${w} ${reach}`,
    `V ${h - reach} C ${w} ${h - radius} ${w} ${h - 2 * d} ${w - d} ${h - d} S ${w - radius} ${h} ${w - reach} ${h}`,
    `H ${reach} C ${radius} ${h} ${2 * d} ${h} ${d} ${h - d} S 0 ${h - radius} 0 ${h - reach}`,
    `V ${reach} C 0 ${radius} 0 ${2 * d} ${d} ${d} S ${radius} 0 ${reach} 0 Z`,
  ]
  return `path("${path.join(' ')}")`
}

export class DeviceView {
  #frame = null
  #outline = null
  #asked = 0
  #askedTurns = null
  #askedTimer = 0
  #angle = null
  #lightFor = ''
  #cursorFor = ''
  #shaking = null
  #lightTimer = 0
  #box = { width: 0, height: 0 }

  /** `onButton(button, 'down' | 'up')`: a physical button pressed on the page. */
  constructor(device, onButton) {
    this.device = device
    this.onButton = onButton
    this.screen = this.picture = this.lock = null
    this.node = document.createElement('div')
    this.node.className = 'device-view'
    this.node.innerHTML = '<div class="body"><div class="under"></div><div class="screen"><canvas class="video"></canvas><canvas class="trail" aria-hidden="true"></canvas></div><div class="over"></div><div class="buttons"></div></div>'
    const find = name => this.node.querySelector(name)
    this.body = find('.body')
    this.screenNode = find('.screen')
    this.video = find('.video')
    this.trail = new TouchTrail(find('.trail'))
    const last = frames.get(device.deviceId)
    if (last) this.#show(last.frame, last.images)
    this.resolveFrame()
  }

  get android() { return isAndroid(this.device) }
  get foldable() { return geometry.isFoldable(this.screen ?? this.#frame?.screenGeometry) }
  get shell() { return this.#frame ? geometry.shellTurns(this.#frame.screenGeometry) : this.android && isPhysical(this.device) ? 0 : null }
  get held() {
    return geometry.heldTurns({ physicalAndroid: this.android && isPhysical(this.device), asked: this.#askedTurns, lock: this.lock, screen: this.screen, picture: this.picture })
  }
  get hasFrame() { return Boolean(this.#frame) }

  // ---------- what the device says ----------

  setScreen(screen) {
    this.screen = screen
    if (this.#askedTurns !== null && geometry.turnsOf(screen.devicePhysicalOrientation) === this.#askedTurns) this.#askedTurns = null
    const drawn = this.#frame?.screenGeometry
    if (drawn && !geometry.sameDevice(drawn, screen)) this.#show(null)
    if (!drawn || !geometry.sameDrawing(drawn, screen)) this.resolveFrame()
    this.layout()
  }

  setPicture(value) { this.picture = value; this.layout() }
  setLock(value) { this.lock = value; this.layout(true) }

  /** The device wobbles as it is shaken: sideways on the page, whichever way it is held. */
  shake() {
    const turned = (this.#angle ?? 0) * Math.PI / 180, duration = SWINGS.length * SWING + SETTLE.duration
    const pose = ([x, roll], more) => ({ translate: `${x * Math.cos(turned)}px ${-x * Math.sin(turned)}px`, rotate: `${roll}deg`, ...more })
    this.#shaking?.cancel()
    this.#shaking = animate(this.body, [
      pose([0, 0], { easing: 'ease-out' }),
      ...SWINGS.map((swing, i) => pose(swing, { offset: (i + 1) * SWING / duration, easing: i === SWINGS.length - 1 ? SETTLE.easing : 'ease-in-out' })),
      pose([0, 0]),
    ], { duration })
  }

  /** The turn a person just asked for shows at once; the device's own report takes over. */
  ask(turns) {
    this.#askedTurns = turns
    clearTimeout(this.#askedTimer)
    if (turns !== null) this.#askedTimer = setTimeout(() => this.ask(null), 4000)
    this.layout(true)
  }

  async resolveFrame() {
    const asked = ++this.#asked, { deviceId } = this.device
    try {
      const frame = await post('/v0/device-frames', { deviceId, ...client })
      if (asked !== this.#asked || frame.revision === this.#frame?.revision) return
      const images = await Promise.all(frame.layers.map(layer => picture(deviceId, frame.revision, layer)))
      if (asked === this.#asked && !(this.screen && !geometry.sameDevice(frame.screenGeometry, this.screen))) {
        frames.set(deviceId, { frame, images })
        this.#show(frame, images)
      }
    } catch (error) {
      // A device without artwork shows its bare screen.
      console.debug('Trail has no frame for this device', deviceId, error.code ?? error)
    }
  }

  // ---------- drawing ----------

  #show(frame, images = []) {
    this.#frame = frame
    const under = this.node.querySelector('.under'), over = this.node.querySelector('.over'), style = this.screenNode.style
    under.replaceChildren()
    over.replaceChildren()
    style.maskImage = style.webkitMaskImage = ''
    this.#outline = null
    frame?.layers.forEach((layer, i) => {
      if (layer.role === 'display_mask') return this.#mask(layer, images[i])
      const drawn = cut(images[i], layer), node = drawn instanceof HTMLImageElement ? drawn.cloneNode() : drawn
      node.alt = ''
      node.draggable = false
      place(node, layer.destinationRect, whole(frame.frameSize))
      ;(layer.role === 'shell_underlay' ? under : over).append(node)
      this.#outline ??= outline(images[i], layer, frame)
    })
    this.#buttons(frame?.buttons ?? [])
    this.layout()
  }

  #mask(layer, image) {
    const drawn = cut(image, layer), address = drawn instanceof HTMLCanvasElement ? drawn.toDataURL() : drawn.src, style = this.screenNode.style
    const occludes = layer.maskPolarity === 'occluded_alpha', url = `url("${address}")`
    style.maskImage = occludes ? `linear-gradient(#000,#000),${url}` : url
    style.maskComposite = occludes ? 'exclude' : ''
    this.mask = { rect: layer.destinationRect, occludes }
  }

  #buttons(buttons) {
    const layer = this.node.querySelector('.buttons'), frame = this.#frame
    layer.replaceChildren(...buttons.map(item => {
      const label = text[item.button], node = document.createElement('button'), { artwork, rect } = item
      node.className = 'hardware'
      node.title = label
      node.setAttribute('aria-label', label)
      node.tabIndex = -1
      place(node, rect, whole(frame.frameSize))
      const parts = [node]
      let cap = null
      if (artwork) {
        const well = artwork.well ? artwork.well.rect : whole(frame.frameSize), box = document.createElement('div')
        cap = document.createElement('img')
        box.className = 'well'
        place(box, well, whole(frame.frameSize))
        if (artwork.well) box.style.maskImage = `url("${inline(artwork.well.image)}")`
        cap.src = inline(artwork.image)
        cap.alt = ''
        place(cap, artwork.restRect, well)
        node.reveal = shown => place(cap, shown ? artwork.revealedRect : artwork.restRect, well)
        box.append(cap)
        parts.unshift(box)
      }
      const glyph = document.createElement('span'), side = this.#side(rect)
      glyph.className = `glass glyph ${side}`
      glyph.innerHTML = icon(item.button === 'power' && this.android ? 'power' : BUTTONS[item.button], 16)
      node.append(glyph)
      const press = phase => {
        node.classList.toggle('pressed', phase === 'down')
        if (cap && artwork.pressedImage) cap.src = inline(phase === 'down' ? artwork.pressedImage : artwork.image)
        this.onButton(item.button, phase)
      }
      let down = false
      node.onpointerdown = event => {
        if (event.button) return
        event.preventDefault()
        node.setPointerCapture(event.pointerId)
        down = true
        press('down')
      }
      node.onpointerup = node.onpointercancel = () => { if (down) { down = false; press('up') } }
      return parts
    }).flat())
    this.#revealed = false
  }

  #revealed = false
  #side({ x, y, width, height }) {
    const { width: W, height: H } = this.#frame.frameSize, distances = { left: x + width / 2, right: W - x - width / 2, top: y + height / 2, bottom: H - y - height / 2 }
    return Object.entries(distances).sort((a, b) => a[1] - b[1])[0][0]
  }

  /** The buttons come out while the pointer is around the case, not over the screen. */
  approach(event) {
    const layer = this.node.querySelector('.buttons')
    if (!layer.childElementCount) return
    const near = [...layer.querySelectorAll('.hardware')].some(node => {
      const box = node.getBoundingClientRect(), x = Math.max(box.left - event.clientX, 0, event.clientX - box.right), y = Math.max(box.top - event.clientY, 0, event.clientY - box.bottom)
      return Math.hypot(x, y) < (this.#revealed ? HIDE : REVEAL)
    })
    const point = this.screenAt(event), over = point && point.x > 0 && point.x < 1 && point.y > 0 && point.y < 1
    this.reveal(near && !over && event.type !== 'pointerleave')
  }

  reveal(shown) {
    if (shown === this.#revealed) return
    this.#revealed = shown
    const layer = this.node.querySelector('.buttons')
    layer.classList.toggle('revealed', shown)
    layer.querySelectorAll('.hardware').forEach(node => node.reveal?.(shown))
  }

  resize(width, height) { this.#box = { width, height }; this.layout() }

  /** The device in its own pixels, as drawn: the frame, or the bare screen without one. */
  #drawn() {
    if (this.#frame) return { size: this.#frame.frameSize, display: this.#frame.displayRect, radii: this.#frame.cornerRadii }
    const pixels = this.picture ?? this.screen?.pixelSize ?? { width: 1080, height: 2340 }
    const turns = this.shell === null ? 0 : (this.picture?.turns ?? 0), size = turns % 2 ? { width: pixels.height, height: pixels.width } : { width: pixels.width, height: pixels.height }
    const continuous = !this.screen?.cornerRadii && !this.foldable && artwork(this.device) === 'iphone'
    const corner = Math.min(size.width, size.height) * (continuous ? .14 : .06)
    const radii = this.screen?.cornerRadii ?? { topLeft: corner, topRight: corner, bottomRight: corner, bottomLeft: corner }
    return { size, display: whole(size), radii, continuous }
  }

  layout(turning = false) {
    const { size, display, radii, continuous } = this.#drawn(), { width: boxWidth, height: boxHeight } = this.#box
    if (!boxWidth || !boxHeight) return
    const shell = this.shell ?? 0, turns = (this.held ?? shell) - shell, sideways = Math.abs(turns) % 2 === 1
    const room = 2 * (PADDING + (this.#frame?.buttons?.length ? BUTTON_ROOM - PADDING : 0)), across = sideways ? size.height : size.width, along = sideways ? size.width : size.height
    const scale = Math.max(.01, Math.min((boxWidth - room) / across, (boxHeight - 2 * PADDING) / along)), width = size.width * scale, height = size.height * scale
    const angle = this.#angle === null ? turns * 90 : geometry.nearestAngle(this.#angle, turns), moves = this.#angle !== null && angle !== this.#angle
    this.#angle = angle
    this.scale = scale
    this.node.style.transition = turning || moves ? transition('transform', SMOOTH_45) : 'none'
    this.node.classList.toggle('bare', !this.#frame)
    Object.assign(this.node.style, { width: `${width}px`, height: `${height}px`, transform: `translate(-50%,-50%) rotate(${angle}deg)` })
    this.node.style.setProperty('--upright', `${-angle}deg`)
    place(this.screenNode, display, whole(size))
    const corner = name => `${radii[name] * scale}px`, style = this.screenNode.style
    style.borderRadius = ['topLeft', 'topRight', 'bottomRight', 'bottomLeft'].map(corner).join(' ')
    const radius = radii.topLeft * scale
    style.clipPath = continuous ? continuousOutline(width, height, radius) : ''
    this.node.querySelector('.under').style.clipPath = continuous ? continuousOutline(width + 2, height + 2, radius + 1) : ''
    this.node.classList.toggle('continuous', Boolean(continuous))
    if (this.#frame && this.mask && style.maskImage) {
      const { rect, occludes } = this.mask, both = value => occludes ? `auto,${value}` : value
      style.maskSize = both(`${rect.width * scale}px ${rect.height * scale}px`)
      style.maskPosition = (occludes ? '0 0,' : '') + `${(rect.x - display.x) * scale}px ${(rect.y - display.y) * scale}px`
      style.maskRepeat = 'no-repeat'
    }
    this.#layoutVideo(display.width * scale, display.height * scale)
    this.#cursors()
    this.#relight()
  }

  #layoutVideo(width, height) {
    if (!this.picture) return
    const question = { picture: this.picture, screen: this.screen, shell: this.shell, android: this.android, foldable: this.foldable }
    const turns = this.turns = geometry.pictureTurns(question), sideways = turns % 2 === 1
    this.halfTurned = geometry.isHalfTurned(question)
    const across = sideways ? this.picture.height : this.picture.width, along = sideways ? this.picture.width : this.picture.height
    let scale = Math.min(width / across, height / along)
    // A pixel of rounding between the frame and the video is not a black line at the edge.
    if (Math.abs(width / across / (height / along) - 1) < .02) scale = Math.max(width / across, height / along)
    this.fitted = { x: (width - across * scale) / 2, y: (height - along * scale) / 2, width: across * scale, height: along * scale }
    Object.assign(this.video.style, { width: `${this.picture.width * scale}px`, height: `${this.picture.height * scale}px`, transform: `translate(-50%,-50%) rotate(${turns * 90}deg)` })
  }

  /** The cursor follows the size of the screen, the accent and whoever holds the device. */
  #cursors() {
    if (!this.fitted) return
    const unit = Math.max(this.fitted.width, this.fitted.height) / 700, theme = dark.matches ? 'dark' : 'light', key = [Math.round(unit * 72), theme, this.brand].join()
    if (key === this.#cursorFor) return
    this.#cursorFor = key
    const { style } = this.screenNode
    style.setProperty('--touch', touchCursor(unit, ACCENT[theme], 'hovering'))
    style.setProperty('--touch-pressed', touchCursor(unit, ACCENT[theme], 'pressed'))
    if (this.brand) style.setProperty('--touch-blocked', touchCursor(unit, BRANDS[this.brand][theme].join(), 'blocked'))
  }

  // ---------- points ----------

  /** A page point on the picture as shown: 0…1 inside, beyond it outside; null before the first picture. */
  screenAt({ clientX, clientY }) {
    if (!this.fitted) return null
    const box = this.screenNode.getBoundingClientRect(), radians = this.#angle * Math.PI / 180
    const x = clientX - box.left - box.width / 2, y = clientY - box.top - box.height / 2
    const localX = x * Math.cos(radians) + y * Math.sin(radians) + this.screenNode.offsetWidth / 2, localY = y * Math.cos(radians) - x * Math.sin(radians) + this.screenNode.offsetHeight / 2
    return { x: (localX - this.fitted.x) / this.fitted.width, y: (localY - this.fitted.y) / this.fitted.height }
  }
  near(point, pixels) {
    const outside = value => Math.max(-value, value - 1, 0)
    return outside(point.x) * this.fitted.width <= pixels && outside(point.y) * this.fitted.height <= pixels
  }
  local({ x, y }) { return { x: this.fitted.x + x * this.fitted.width, y: this.fitted.y + y * this.fitted.height } }
  toDevice(point) {
    const { x, y } = geometry.devicePoint(point, this.turns, this.halfTurned), within = value => Math.max(0, Math.min(1, value))
    return { x: within(x), y: within(y) }
  }
  fromDevice(point) { return this.fitted && this.local(geometry.screenPoint(point, this.turns, this.halfTurned)) }

  // ---------- light ----------

  light(brand) {
    if (this.brand === brand) return
    this.brand = brand
    this.#cursors()
    const old = this.body.querySelector('.glow:not([inert])')
    if (old) leave(old, [{ opacity: 1 }, { opacity: 0 }], GLOW)
    if (brand) animate(this.#lit(), [{ opacity: 0 }, { opacity: 1 }], GLOW)
  }

  #case() {
    const { size, display, radii } = this.#drawn(), box = this.#outline ?? whole(size), bezel = this.#frame ? Math.max(0, display.x - box.x) : 0, k = this.scale ?? 1
    return { x: box.x * k, y: box.y * k, width: box.width * k, height: box.height * k, radius: (Math.max(...Object.values(radii)) + bezel) * k }
  }
  #lit() {
    const box = this.#case(), node = glow(this.brand, box, !dark.matches)
    this.#lightFor = this.#lightKey(box)
    this.body.prepend(node)
    return node
  }
  #lightKey(box) { return [this.brand, dark.matches, ...Object.values(box).map(Math.round)].join() }
  /** The halo keeps its width on screen, so another size is another painting: once, when the size rests. */
  #relight() {
    clearTimeout(this.#lightTimer)
    this.#lightTimer = setTimeout(() => {
      const node = this.body.querySelector('.glow:not([inert])')
      if (!node || !this.brand || this.#lightFor === this.#lightKey(this.#case())) return
      node.remove()
      this.#lit()
    }, 80)
  }
}
