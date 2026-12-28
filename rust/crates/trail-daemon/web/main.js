// The mirror page: which device is on the stage, what it is doing, and what a person may do with it.
import { Observations, client, post } from './daemon.js'
import { agentOf, artwork, firstToShow, hasScreen, isBusy, isLit, transport } from './devices.js'
import { agentHolder, drawControls, drawMore, drawNotice, drawTurn, mirrorTurn, openMenu, scenarioHolder, shakeHolder, toast } from './controls.js'
import { heldName, nearestAngle, turnsOf } from './geometry.js'
import { ACCENT, BRANDS } from './glow.js'
import { icon } from './icons.js'
import { followKeyboard, followPointer } from './input.js'
import { SMOOTH_35, animate, leave, morph } from './motion.js'
import { Picker } from './picker.js'
import { DeviceView } from './shell.js'
import { ScreenStream } from './stream.js'
import { text } from './text.js'
import { VideoScreen } from './video.js'

/** A wait shorter than this says nothing: the screen is about to be there. */
const PATIENCE = 1500
const REOPENINGS = 3, REOPENING_DELAY = 1500, SECOND_PRESS = 400

const stage = document.querySelector('.stage'), center = document.querySelector('.center'), chip = document.querySelector('.chip')
const touchPage = matchMedia('(pointer:coarse)'), dark = matchMedia('(prefers-color-scheme: dark)')

let devices = null, captures = [], selected = null, picker = null
let reachable = true, unreachableAt = performance.now()
/** What this page asked of each device and has not finished, what failed, and what waits for a yes. */
const pending = new Map(), failures = new Map(), questions = new Map()
/** The device on the stage and everything that follows it. */
let shown = null

const field = document.createElement('input')
Object.assign(field, { className: 'field', type: 'text', autocomplete: 'off', autocapitalize: 'off', spellcheck: false, enterKeyHint: 'enter' })
field.setAttribute('autocorrect', 'off')
field.setAttribute('aria-label', text.keyboard)
stage.append(field)

// ---------- which device ----------

const remembered = {
  // An editor's panel may refuse the page any storage.
  read() { try { return localStorage.getItem('device') } catch (error) { console.debug('Trail cannot read the last device', error); return null } },
  write(id) { try { localStorage.setItem('device', id) } catch (error) { console.debug('Trail cannot keep the last device', error) } },
}
const asked = new URLSearchParams(location.search).get('device') ?? remembered.read()
const find = id => devices?.find(device => device.deviceId === id)

function choose(id) {
  if (id === selected) return
  selected = id
  remembered.write(id)
  const address = new URL(location.href)
  address.searchParams.set('device', id)
  history.replaceState(null, '', address)
  render()
  focusScreen()
}

function received({ devices: list }) {
  devices = list
  if (!find(selected)) {
    const first = selected === null && list.find(device => [device.deviceId, device.reference, device.name].includes(asked)) || firstToShow(list)
    selected = first?.deviceId ?? null
  }
  for (const [id, failure] of failures) if (find(id)?.displayState !== failure.displayState) failures.delete(id)
  render()
}

// ---------- the device on the stage ----------

/** A topic that says why it has nothing right now carries no data. */
const reading = value => value.state === 'available' ? value.data : null

function show(device) {
  const last = shown
  cancelTouch()
  if (last) retire(last)
  if (!device) { shown = null; return }
  const id = device.deviceId, view = new DeviceView(device, pressHardware)
  const now = shown = {
    id, view, agent: null, run: null, lock: null, fold: null, stream: null, touch: null, turnAngle: 0,
    reopenings: 0, reopenTimer: 0, waitsSince: 0, lost: null, unsupported: false, stops: [],
  }
  now.video = new VideoScreen(view.video, {
    onPicture: picture => view.setPicture(picture),
    onFirst: () => render(),
    requestKeyframe: () => now.stream?.requestKeyframe(),
    onUnsupported: () => { now.unsupported = true; render() },
  })
  const follow = (topic, apply) => now.stops.push(observations.observe(topic, id, value => {
    apply(value)
    if (now === shown) render()
  }))
  follow('deviceDrivers', value => { now.agent = agentOf(value) })
  follow('scenarioRun', ({ run }) => { now.run = run.verdict === 'running' ? run : null })
  follow('screenGeometry', value => {
    const geometry = reading(value)?.geometry
    if (geometry) view.setScreen(geometry)
  })
  follow('rotationLock', value => { now.lock = reading(value)?.state ?? null; view.setLock(now.lock) })
  follow('fold', value => { now.fold = reading(value)?.state ?? null })

  center.prepend(view.node)
  view.resize(center.clientWidth, center.clientHeight)
  if (last) animate(view.body, [{ opacity: 0, scale: .96 }, { opacity: 1, scale: 1 }], SMOOTH_35)
}

function retire(old) {
  old.stops.forEach(stop => stop())
  closeStream(old)
  old.video.close()
  old.view.trail.clear()
  cancelAnimationFrame(old.touch?.frame)
  animate(old.view.body, [{ scale: 1 }, { scale: .96 }], SMOOTH_35)
  leave(old.view.node, [{ opacity: 1 }, { opacity: 0 }], SMOOTH_35)
}

// ---------- the live screen ----------

function openStream(now) {
  clearTimeout(now.reopenTimer)
  now.reopenTimer = 0
  now.lost = null
  now.waitsSince ||= performance.now()
  now.stream = new ScreenStream(now.id, {
    chunk: chunk => now.video.push(chunk),
    state: (state, error) => {
      if (state === 'live') {
        now.video.restart()
        now.reopenings = 0
      } else if (state === 'lost') lose(now, error)
      if (now === shown) render()
    },
    touch: event => { if (now === shown) followTouch(now, event) },
    rejected: error => refused(error),
  })
}

function closeStream(now) {
  clearTimeout(now.reopenTimer)
  now.reopenTimer = now.reopenings = now.waitsSince = 0
  now.stream?.close()
  now.stream = now.lost = null
  now.unsupported = false
}

/** A Session that was replaced comes back by itself; only a screen that keeps failing is told. */
function lose(now, error) {
  console.debug('Trail lost the screen', now.id, error?.code, error?.message)
  now.waitsSince ||= performance.now()
  if (++now.reopenings > REOPENINGS) { now.lost = error; return }
  now.reopenTimer = setTimeout(() => {
    now.stream?.close()
    if (now === shown && hasScreen(find(now.id) ?? {})) openStream(now)
  }, REOPENING_DELAY)
}

function reopen() {
  if (!shown) return
  closeStream(shown)
  render()
}

const isLive = now => now?.stream?.state === 'live'
const holderOf = now => now?.run ? scenarioHolder(now.run) : now?.agent ? agentHolder(now.agent) : null

/** Nobody else's finger goes to a device somebody holds. `quiet` asks without telling the person. */
function blocked(quiet) {
  if (!isLive(shown)) return true
  if (!shown.run && !shown.agent) return false
  if (!quiet) shakeHolder()
  return true
}

function refused(error) {
  if (error.reason === 'ios_simulator_voiceover_touch_unsupported') return toast(text.readerTouch, { drawing: 'gesture' })
  if (shown?.agent || shown?.run) return shakeHolder()
  console.debug('Trail refused an input', error.code, error.message)
}

// ---------- touches: the person's own and everybody else's ----------

const ink = () => ACCENT[dark.matches ? 'dark' : 'light']
const cancelTouch = followPointer({
  node: center,
  get screen() { return shown.view.screenNode },
  get trail() { return shown.view.trail },
  screenAt: event => shown?.view.screenAt(event) ?? null,
  near: (point, pixels) => shown.view.near(point, pixels),
  toDevice: point => shown.view.toDevice(point),
  local: point => shown.view.local(point),
  stream: () => shown?.stream,
  color: ink,
  blocked,
  focus: () => focusScreen(),
})

const brandInk = author => {
  const agent = agentOf({ controller: author && { client: author } })
  return agent ? BRANDS[agent.brand][dark.matches ? 'dark' : 'light'].join() : ink()
}

/** Draws a touch made elsewhere: a whole gesture is played along its path, another mirror's finger is followed. */
function followTouch(now, event) {
  const { trail } = now.view, color = brandInk(event.author), at = point => now.view.fromDevice(point)
  if (event.contacts) {
    const { phase, point } = event.contacts[0], place = at(point)
    if (!place) return
    if (phase === 'began') { now.touch = { start: place, moved: 0 }; trail.begin(place, color) }
    else if (phase === 'cancelled') trail.clear()
    else {
      if (now.touch) now.touch.moved = Math.max(now.touch.moved, Math.hypot(place.x - now.touch.start.x, place.y - now.touch.start.y))
      trail.move(place)
      if (phase === 'ended') trail.end((now.touch?.moved ?? 0) < 4)
    }
    return
  }
  const { points, kind } = event, first = points[0] && at(points[0])
  if (!first) return
  cancelAnimationFrame(now.touch?.frame)
  const lift = Math.max(event.durationMs ?? 0, points.at(-1).ms), began = performance.now(), touch = now.touch = { frame: 0 }
  trail.begin(first, color)
  const step = () => {
    const elapsed = performance.now() - began, next = points.findIndex(point => point.ms > elapsed)
    let point = points.at(-1)
    if (next > 0) {
      const from = points[next - 1], to = points[next], part = (elapsed - from.ms) / (to.ms - from.ms)
      point = { x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part }
    }
    const place = at(point)
    if (place) trail.move(place)
    if (elapsed < lift) touch.frame = requestAnimationFrame(step)
    else trail.end(kind !== 'swipe' && kind !== 'drag')
  }
  touch.frame = requestAnimationFrame(step)
}

for (const type of ['pointermove', 'pointerdown', 'pointerleave']) center.addEventListener(type, event => { if (!event.target.closest?.('.notice,.toast')) shown?.view.approach(event) })

// ---------- keyboard ----------

/** On a touch page the focus opens the on-screen keyboard, so there only its button asks for it. */
function focusScreen() { if (!touchPage.matches) field.focus({ preventScroll: true }) }
followKeyboard(field, { stream: () => shown?.stream, deviceId: () => shown?.id, blocked: () => blocked(), failed: refused })

// ---------- what a person asks of a device ----------

const WORDS = {
  start: { busy: text.starting, failed: text.startFailed, name: text.start },
  stop: { busy: text.stopping, failed: text.stopFailed, name: text.shutDown },
  restart: { busy: text.restarting, failed: text.restartFailed, name: text.restart },
  use: { busy: text.opening, failed: text.openFailed, name: text.use },
  release: { busy: text.releasing, failed: text.actionFailed, name: text.stopUsing },
  takeOver: { busy: text.takingOver, failed: text.actionFailed, name: text.takeOver },
}
const PATHS = {
  start: '/v0/device-starts', stop: '/v0/device-stops', restart: '/v0/device-restarts',
  use: '/v0/device-uses', release: '/v0/device-use-releases', takeOver: '/v0/device-takeovers',
}
const explained = error => error.code === 'daemon_unavailable' ? text.unreachable : error.message

/** Goes on by itself when the person moves to another device meanwhile. */
async function change(deviceId, verb, confirmed = false) {
  if (pending.has(deviceId)) return
  pending.set(deviceId, verb)
  failures.delete(deviceId)
  questions.delete(deviceId)
  render()
  try {
    await post(PATHS[verb], { deviceId }, { confirmed })
  } catch (error) {
    if (error.code === 'confirmation_required') questions.set(deviceId, verb)
    else failures.set(deviceId, { verb, detail: explained(error), displayState: find(deviceId)?.displayState })
  } finally {
    pending.delete(deviceId)
    render()
  }
}

/** A quick request that shows nothing when it works: its effect comes back as the device's state. */
async function ask(path, body) {
  try {
    return await post(path, body)
  } catch (error) {
    console.debug('Trail could not do it', path, error.code, error.message)
    toast(error.code === 'daemon_unavailable' ? text.unreachable : text.actionFailed, { drawing: 'alert' })
    return null
  }
}

const command = (name, fields) => shown.stream.command(name, fields).catch(error => {
  // The stream already told `rejected`; one that closed meanwhile shows its own card.
  console.debug('Trail did not take the command', name, error.code)
  return Promise.reject(error)
})
const tell = (name, fields) => { if (!blocked()) command(name, fields).catch(() => toast(text.actionFailed, { drawing: 'alert' })) }

function shake() {
  if (blocked()) return
  shown.view.shake()
  tell('shake')
}

let homeAt = -Infinity
function pressHome() {
  const again = performance.now() - homeAt < SECOND_PRESS
  homeAt = again ? -Infinity : performance.now()
  tell(again ? 'appSwitcher' : 'home')
}

function pressHardware(button, phase) {
  // A press that began is always let go, even when somebody took the device meanwhile.
  if (phase === 'down' && blocked()) return
  if (isLive(shown)) command('button', { button, buttonPhase: phase }).catch(() => {})
}

const heldNow = now => now.view.held ?? turnsOf(now.fold?.orientation) ?? turnsOf(now.view.screen?.devicePhysicalOrientation) ?? 0

function turn(left) {
  if (blocked()) return
  const { view } = shown, turns = (heldNow(shown) + (left ? 3 : 1)) % 4
  view.ask(turns)
  render()
  command('orientation', { orientation: heldName(turns) }).catch(() => {
    view.ask(null)
    toast(text.actionFailed, { drawing: 'alert' })
    render()
  })
}

/** What is on the screen now, small, for the toast that says it was saved. */
function thumbnail({ view }) {
  const { width, height } = view.video
  if (!width || !height) return undefined
  const small = document.createElement('canvas'), scale = 104 / Math.min(width, height)
  Object.assign(small, { width: Math.round(width * scale), height: Math.round(height * scale) })
  small.getContext('2d').drawImage(view.video, 0, 0, small.width, small.height)
  return small.toDataURL('image/jpeg', .8)
}

/** Hands the browser the file of a Capture, drawn by the daemon: an image as PNG, a video as an MP4 that plays anywhere. */
const downloadOf = (captureId, kind) => async framed => {
  const exportId = crypto.randomUUID()
  await post('/v0/capture-exports', { exportId, captureId, framed, ...(kind === 'video' ? { codec: 'h264' } : { background: 'none' }) })
  const link = document.createElement('a')
  link.href = `/captures/${captureId}/${exportId}`
  link.download = ''
  link.click()
}

let capturing = false
async function capture() {
  if (capturing || !isLive(shown)) return
  capturing = true
  const picture = thumbnail(shown)
  try {
    const { capture: { captureId } } = await post('/v0/captures', { deviceId: shown.id, kind: 'image', ...client })
    toast(text.imageSaved, { picture, drawing: 'screenshot', download: downloadOf(captureId, 'image') })
  } catch (error) {
    console.debug('Trail could not save the image', error.code, error.message)
    toast(text.captureFailed, { drawing: 'alert' })
  } finally {
    capturing = false
  }
}

const recordingOf = id => captures.find(item => item.deviceId === id && item.kind === 'video' && item.phase === 'recording')
async function stopRecording() {
  const recording = recordingOf(selected)
  if (!recording) return
  const picture = shown && thumbnail(shown)
  if (!await ask('/v0/capture-stops', { captureId: recording.captureId })) return
  toast(text.videoSaved, { picture, drawing: 'video-file', download: downloadOf(recording.captureId, 'video') })
}

const ACTIONS = {
  choose: () => { picker = picker ?? new Picker(chip, () => ({ devices: devices ?? [], selected }), choose, () => { picker = null }) },
  more: () => {
    const device = find(selected)
    openMenu(device, isLive(shown) && !shown.agent && !shown.run, choice => choice === 'shake' ? shake() : change(device.deviceId, choice === 'shut-down' ? 'stop' : choice))
  },
  home: pressHome,
  back: () => tell('back'),
  switcher: () => tell('appSwitcher'),
  pose: node => { if (!blocked()) ask('/v0/device-fold-changes', { deviceId: shown.id, ...client, pose: node.dataset.pose }) },
  turn: (_, event) => turn(event.altKey),
  lock: () => { if (!blocked() && shown.lock) ask('/v0/device-rotation-lock-changes', { deviceId: shown.id, ...client, automatic: !shown.lock.automatic }) },
  keyboard: () => { if (document.activeElement === field) field.blur(); else field.focus({ preventScroll: true }) },
  capture,
  record: () => { if (isLive(shown)) ask('/v0/captures', { deviceId: shown.id, kind: 'video', ...client }) },
  'stop-recording': stopRecording,
  'take-control': () => ask('/v0/device-control-releases', { deviceId: shown.id }),
  'stop-scenario': () => ask('/v0/scenario-run-cancellations', { deviceId: shown.id }),
  start: () => change(selected, 'start'),
  use: () => change(selected, 'use'),
  release: () => change(selected, 'release'),
  'take-over': () => change(selected, 'takeOver'),
  again: () => change(selected, failures.get(selected).verb),
  confirm: () => change(selected, questions.get(selected), true),
  dismiss: () => { failures.delete(selected); questions.delete(selected); render() },
  reopen,
}

stage.addEventListener('click', event => {
  const node = event.target.closest('[data-action]')
  if (!node || node.closest('[inert]')) return
  ACTIONS[node.dataset.action](node, event)
  // A click with the pointer leaves the keyboard on the device; one from the keyboard stays where it was.
  if (event.detail && node.closest('.base') && node.dataset.action !== 'keyboard') focusScreen()
})
// The button that opens and closes the on-screen keyboard must not take the focus it reads.
stage.addEventListener('mousedown', event => { if (event.target.closest('[data-action=keyboard]')) event.preventDefault() })
for (const type of ['keydown', 'keyup']) addEventListener(type, event => { if (event.key === 'Alt') mirrorTurn(type === 'keydown') })
addEventListener('blur', () => mirrorTurn(false))

// ---------- what covers a screen that cannot be used ----------

const waited = since => {
  const left = since + PATIENCE - performance.now()
  if (left <= 0) return true
  setTimeout(render, left + 10)
  return false
}

/** The card for the device as it is now; null when its screen is there or about to be. */
function surface(device) {
  if (!reachable) return waited(unreachableAt) ? { busy: true, title: text.reconnecting, detail: text.unreachable } : null
  if (!devices) return null
  if (!device) return { icon: 'devices', title: text.none }
  const id = device.deviceId, question = questions.get(id), failure = failures.get(id), via = transport(device)
  if (question) return { icon: 'warning', title: `${WORDS[question].name}: ${device.name}`, detail: text.interrupts, actions: [['confirm', '', WORDS[question].name, 'filled'], ['dismiss', '', text.cancel, 'plain']] }
  if (pending.has(id)) return { busy: true, title: WORDS[pending.get(id)].busy }
  if (failure) return { icon: 'alert', title: WORDS[failure.verb].failed, detail: failure.detail, actions: [['again', '', text.retry, 'filled'], ['dismiss', '', text.cancel, 'plain']] }
  switch (device.displayState) {
    case 'starting': return { busy: true, title: text.starting }
    case 'stopping': return { busy: true, title: text.stopping }
    case 'opening': return { busy: true, title: text.opening }
    case 'reconnecting': return { busy: true, title: text.reconnecting, detail: text.reconnectingHelp }
    case 'off': return device.observedState === 'unavailable' ? { icon: 'unavailable', title: text.unavailable, detail: device.diagnostic?.message } : { icon: 'power', title: text.off, actions: [['start', 'power', text.start, 'filled']] }
    case 'connected': return { icon: via || 'connect-phone', title: via === 'wifi' ? text.viaWifi : text.viaUsb, actions: [['use', 'use', text.use, 'filled']] }
    case 'inUseByOtherTrail': return { icon: 'person-using', title: text.otherTrail, actions: [['take-over', 'take-over', text.takeOver, 'filled']] }
    case 'needsAttention': return { icon: 'alert', title: text.attention, detail: device.diagnostic?.message }
    case 'failed': return { icon: 'alert', title: text.openFailed, detail: text.openFailedHelp, actions: [['use', '', text.retry, 'filled'], ['release', '', text.stopUsing, 'plain']] }
    case 'disconnected': return { icon: 'usb-off', title: text.disconnected, detail: text.reconnectingHelp }
  }
  if (shown.unsupported) return { icon: 'video-off', title: text.noVideo }
  if (shown.lost) return { icon: 'video-off', title: text.mirrorLost, detail: explained(shown.lost), actions: [['reopen', '', text.retry, 'filled']] }
  if (isLive(shown) && shown.video.hasPicture) { shown.waitsSince = 0; return null }
  return waited(shown.waitsSince ||= performance.now()) ? { busy: true, title: text.connecting } : null
}

// ---------- the page ----------

function drawChip(device) {
  const markup = device ? `${icon(artwork(device))}<span></span>${icon('choose', 14)}` : `<span></span>${icon('choose', 14)}`, name = device?.name ?? text.choose, key = markup + name
  chip.title = text.choose
  chip.dataset.lit = Boolean(device && isLit(device))
  document.title = device ? `${device.name} · Trail` : 'Trail'
  if (chip.key === key) return
  chip.key = key
  morph(chip, markup, () => { chip.querySelector(':scope>span').textContent = name })
}

let scheduled = false
/** Several values that arrive together are one drawing. */
function render() {
  if (scheduled) return
  scheduled = true
  queueMicrotask(() => { scheduled = false; draw() })
}

function draw() {
  const device = find(selected)
  if ((shown?.id ?? null) !== (device?.deviceId ?? null)) show(device)
  if (shown) {
    shown.view.device = device
    if (hasScreen(device) && !pending.has(device.deviceId)) { if (!shown.stream && !shown.reopenTimer) openStream(shown) }
    else if (shown.stream) closeStream(shown)
  }
  const card = surface(device), on = Boolean(device && hasScreen(device)), who = on ? holderOf(shown) : null
  const live = isLive(shown) && !card
  if (shown) {
    const { node } = shown.view
    node.classList.toggle('lit', on && shown.video.hasPicture === true)
    node.classList.toggle('dim', on && Boolean(card))
    node.classList.toggle('blocked', Boolean(who))
    shown.view.light(who && on ? shown.run ? 'other' : shown.agent.brand : undefined)
    if (who) cancelTouch()
  }
  drawChip(device)
  drawMore(Boolean(device && isLit(device) && !isBusy(device) && !pending.has(device.deviceId)))
  drawControls({ device, live, who, lock: shown?.lock, fold: shown?.fold, recording: recordingOf(selected) })
  if (shown) drawTurn(shown.turnAngle = nearestAngle(shown.turnAngle, heldNow(shown)))
  drawNotice(card)
  picker?.update()
}

const observations = new Observations(connected => {
  if (connected === reachable) return
  reachable = connected
  if (!connected) unreachableAt = performance.now()
  // A daemon restart can outlast all screen retries. A fresh welcome gives the stream a new chance.
  else if (shown?.lost) closeStream(shown)
  render()
})
observations.observe('devices', null, received)
observations.observe('captures', null, value => { captures = value.captures; render() })
// The frame of a device whose artwork just arrived is asked again.
observations.observe('deviceArt', null, () => shown?.view.resolveFrame())

new ResizeObserver(() => {
  shown?.view.resize(center.clientWidth, center.clientHeight)
  render()
}).observe(center)
dark.addEventListener('change', () => shown?.view.layout())
render()
