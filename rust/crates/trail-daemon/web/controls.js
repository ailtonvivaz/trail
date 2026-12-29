// What surrounds the device: the pills under it, the card over a screen that cannot be used, the menu and the toasts.
import { moment } from './daemon.js'
import { isAndroid, isPhysical } from './devices.js'
import { BRANDS } from './glow.js'
import { agentMark, icon } from './icons.js'
import { BLURRED, SHARP, SMOOTH, SMOOTH_35, SNAPPY_20, SNAPPY_50, animate, calm, leave, morph } from './motion.js'
import { escaped, fill, text } from './text.js'

const base = document.querySelector('.base'), notices = document.querySelector('.notices'), toasts = document.querySelector('.toasts')
const touchPage = matchMedia('(pointer:coarse)')
const button = (action, drawing, title, more = '') => `<button class="round" data-action="${action}" title="${title}" aria-label="${title}" ${more}>${drawing}</button>`
const wide = (action, drawing, title, kind = 'filled') => `<button class="wide ${kind}" data-action="${action}">${drawing}${title}</button>`

/** The way round a foldable is drawn for each pose. */
const poseIcon = (device, pose) => {
  const family = isAndroid(device) ? 'fold' : 'duo'
  return icon(`${family}-${pose === 'tent' && family === 'fold' ? 'book' : pose}`)
}

const holder = (who, level) => `<span class="mark" title="${escaped(who.sentence)}">${who.mark}</span>${level < 2 ? `<span class="who">${escaped(level ? who.name : who.sentence)}</span>` : ''}<span class="divider"></span><button class="wide tinted" data-action="${who.action}" title="${who.help}">${who.verb}</button>`

/** How much of the sentence fits beside the capture pill: all of it, the name, or the mark alone. */
function fit(who, recording) {
  const side = touchPage.matches ? 40 : 30, capture = 12 + side + (recording ? side + 118 : side), room = base.clientWidth - 32 - capture
  for (const level of [0, 1]) {
    const trial = document.createElement('span')
    trial.className = 'glass pill holder trial'
    trial.innerHTML = holder(who, level)
    base.append(trial)
    const { width } = trial.getBoundingClientRect()
    trial.remove()
    if (width <= room) return level
  }
  return 2
}

/** Who holds the device, for the pill in place of the controls. */
export const agentHolder = agent => ({ name: agent.name, sentence: fill(text.using, agent.name), mark: agentMark(agent.brand), color: BRANDS[agent.brand].color, action: 'take-control', verb: text.takeOver, help: text.takeOverHelp })
export const scenarioHolder = run => ({ name: run.scenario.name, sentence: fill(text.using, run.scenario.name), mark: icon('scenario', 16), color: BRANDS.other.color, action: 'stop-scenario', verb: text.stop, help: text.stop })

function pills({ device, live, who, lock, fold, recording }) {
  const list = []
  if (who) list.push({ key: 'system', who, markup: holder(who, fit(who, recording)) })
  else {
    const android = isAndroid(device)
    list.push({
      key: 'system',
      markup: button('home', icon('home'), text.home) + (android ? button('back', icon('back'), text.back) + button('switcher', icon('app-switcher'), text.recents) : button('switcher', icon('app-switcher'), text.appSwitcher)),
    })
    if (fold?.supportedPoses.length) {
      list.push({ key: 'fold', markup: fold.supportedPoses.map(pose => button('pose', poseIcon(device, pose), text[pose], `data-pose="${pose}" aria-pressed="${pose === fold.pose}"`)).join('') })
    }
    const title = lock?.automatic ? text.lockRotation : text.unlockRotation
    list.push({ key: 'turn', markup: button('turn', icon('rotate-portrait'), text.rotateRight) + (lock ? button('lock', icon('rotation-lock'), title, `aria-pressed="${!lock.automatic}"`) : '') })
    if (touchPage.matches) list.push({ key: 'keyboard', markup: button('keyboard', icon('keyboard'), text.keyboard) })
  }
  list.push({ key: 'capture', markup: `${button('capture', icon('screenshot'), text.capture)}<span class="clip"><button data-action="record">${icon('record')}</button><time>00:00</time><button data-action="stop-recording">${icon('stop', 12)}</button></span>` })
  return list.map(pill => ({ ...pill, live }))
}

const COLLAPSED = { width: '0px', paddingLeft: '0px', paddingRight: '0px', marginLeft: '-8px', ...BLURRED }
const natural = node => {
  const { paddingLeft, paddingRight } = getComputedStyle(node)
  return { width: `${node.getBoundingClientRect().width}px`, paddingLeft, paddingRight, marginLeft: '0px', ...SHARP }
}

/** The pills are always the same ones: the system's becomes the agent's, the others fold into it and the capture only moves. */
export function drawControls(state) {
  const wanted = state.device ? pills(state) : [], shown = new Map([...base.children].filter(node => node.dataset.key && !('leaving' in node.dataset)).map(node => [node.dataset.key, node]))
  const first = !base.childElementCount, focused = base.contains(document.activeElement)
  for (const [key, node] of shown) if (!wanted.some(pill => pill.key === key)) {
    node.dataset.leaving = ''
    leave(node, [natural(node), COLLAPSED], SMOOTH)
  }
  let before = null
  for (const pill of wanted) {
    let node = shown.get(pill.key)
    if (!node) {
      node = document.createElement('span')
      node.dataset.key = pill.key
      node.className = 'glass pill'
      node.innerHTML = node.markup = pill.markup
      if (before) before.after(node)
      else base.prepend(node)
      if (!first) animate(node, [COLLAPSED, natural(node)], SMOOTH)
    } else if (node.markup !== pill.markup) {
      // The same buttons in another state only change; other buttons morph.
      const same = (a, b) => a.replace(/ (aria-pressed|title|aria-label)="[^"]*"/g, '') === b.replace(/ (aria-pressed|title|aria-label)="[^"]*"/g, '')
      if (same(node.markup, pill.markup)) node.innerHTML = pill.markup
      else morph(node, pill.markup, () => node.classList.toggle('holder', Boolean(pill.who)))
      node.markup = pill.markup
    }
    if (pill.key === 'system') {
      node.classList.toggle('holder', Boolean(pill.who))
      if (pill.who) node.style.setProperty('--agent', pill.who.color)
    }
    node.inert = !pill.live
    node.classList.toggle('resting', !pill.live)
    before = node
  }
  if (focused && !base.contains(document.activeElement)) base.querySelector('[data-key=system] button')?.focus({ preventScroll: true })
  drawClip(state.recording)
}

let clock = 0
function drawClip(recording) {
  const clip = base.querySelector('.pill:not([data-leaving]) .clip')
  clearInterval(clock)
  if (!clip) return
  const start = clip.querySelector('[data-action=record]'), stop = clip.querySelector('[data-action=stop-recording]'), time = clip.querySelector('time')
  clip.classList.toggle('active', Boolean(recording))
  start.title = recording ? text.recording : text.record
  start.disabled = Boolean(recording)
  stop.title = text.stopRecording
  stop.disabled = !recording
  for (const node of [start, stop]) node.setAttribute('aria-label', node.title)
  if (!recording) return
  const since = moment(recording.createdAt), two = value => String(value).padStart(2, '0')
  const tick = () => {
    const seconds = Math.max(0, Math.floor((Date.now() - since) / 1000)), hours = Math.floor(seconds / 3600)
    time.textContent = [...(hours ? [hours] : []), two(Math.floor(seconds / 60) % 60), two(seconds % 60)].join(':')
  }
  tick()
  clock = setInterval(tick, 1000)
}

/** The rotate drawing follows the way the device is held. */
export function drawTurn(angle) {
  const drawing = base.querySelector('[data-key=turn]:not([data-leaving]) [data-action=turn] svg')
  if (drawing) drawing.style.rotate = `${angle}deg`
}
export function mirrorTurn(left) {
  const node = base.querySelector('[data-action=turn]')
  if (!node) return
  node.classList.toggle('left', left)
  node.title = left ? text.rotateLeft : text.rotateRight
  node.setAttribute('aria-label', node.title)
}

/** Touching a device somebody else holds: the pill shakes and its button lights up. */
export function shakeHolder() {
  const pill = base.querySelector('.holder:not([data-leaving])'), act = pill?.querySelector('.wide')
  if (!pill || pill.getAnimations().some(animation => animation.id === 'shake')) return
  const lit = 'rgb(52 120 246/.22)', clear = 'rgb(52 120 246/0)'
  act.animate([{ background: clear }, { background: lit, offset: .14 }, { background: lit, offset: .67 }, { background: clear }], { duration: 850, easing: 'ease-out' })
  if (calm.matches) return
  pill.animate(Array.from({ length: 25 }, (_, i) => { const f = 1 - (1 - i / 24) ** 2; return { translate: `${(Math.sin(f * Math.PI * 5) * 5 * (1 - f)).toFixed(2)}px 0` } }), 360).id = 'shake'
}

/** `surface`: { busy?, icon?, title, detail?, actions?: [[action, icon, title, kind]] } or null when the screen is there. */
export function drawNotice(surface) {
  const old = notices.querySelector('.notice:not([inert])'), smaller = { opacity: 0, scale: .96 }
  const markup = surface ? `${surface.busy ? '<div class="spinner"></div>' : surface.icon ? icon(surface.icon, 28) : ''}<strong>${escaped(surface.title)}</strong>${surface.detail ? `<p>${escaped(surface.detail)}</p>` : ''}${surface.actions?.length ? `<div class="actions">${surface.actions.map(([action, drawing, title, kind]) => wide(action, drawing ? icon(drawing, 16) : '', title, kind)).join('')}</div>` : ''}` : ''
  if ((old?.markup ?? '') === markup) return
  if (old) leave(old, [{ opacity: 1, scale: 1 }, smaller], SNAPPY_20)
  if (!markup) return
  const node = document.createElement('div')
  node.className = 'notice'
  node.setAttribute('role', 'status')
  node.innerHTML = node.markup = markup
  notices.append(node)
  animate(node, [smaller, { opacity: 1, scale: 1 }], SNAPPY_20)
}

/** Whether a download carries the device's frame: the person's last choice, on at first as in Trail Desktop. */
const frameChoice = {
  on: true,
  // An editor's panel may refuse the page any storage.
  read() { try { this.on = localStorage.getItem('download-frame') !== 'off' } catch (error) { console.debug('Trail cannot read the frame choice', error) } },
  flip() {
    this.on = !this.on
    try { localStorage.setItem('download-frame', this.on ? 'on' : 'off') } catch (error) { console.debug('Trail cannot keep the frame choice', error) }
  },
}
frameChoice.read()

const LINGER = 4000, LINGER_TO_DOWNLOAD = 8000, LINGER_DONE = 2500, EXPORTING_AT_LEAST = 600, TICK_SHOWN = 260
const SMALLER = { opacity: 0, scale: .94 }, WHOLE = { opacity: 1, scale: 1 }

/** `download(framed)` gives the person the file; with it the toast has a button and stays longer. */
export function toast(title, { picture, drawing, download } = {}) {
  const node = document.createElement('div'), low = { translate: '0 60px', opacity: 0 }, high = { translate: '0 0', opacity: 1 }
  toasts.querySelectorAll('.toast:not([inert])').forEach(other => other.dismiss())
  node.className = 'toast glass'
  // The picture and the close button stay; only what is between them changes.
  node.innerHTML = `${picture ? '<img alt="">' : icon(drawing ?? 'info', 18)}<span class="middle"><span>${escaped(title)}</span>${download ? `<button class="download">${text.download}</button><button class="unfold" aria-haspopup="menu" aria-expanded="false" title="${text.downloadOptions}" aria-label="${text.downloadOptions}">${icon('chevron-down', 12)}</button>` : ''}</span><button class="dismiss" title="${text.close}" aria-label="${text.close}">${icon('close', 12)}</button><span class="said" role="status"></span>`
  if (picture) node.firstChild.src = picture
  const middle = node.querySelector('.middle'), unfold = node.querySelector('.unfold'), dismiss = node.querySelector('.dismiss'), said = node.querySelector('.said')
  let timer = 0, linger = download ? LINGER_TO_DOWNLOAD : LINGER, hovered = false, exporting = false, options = null
  const count = () => {
    clearTimeout(timer)
    if (!hovered && !exporting && !options && !node.inert) timer = setTimeout(() => node.dismiss(), linger)
  }
  const become = (sentence, part) => { morph(middle, `<span>${escaped(sentence)}</span>${part}`); said.textContent = sentence }

  const outside = event => { if (!options.contains(event.target) && !unfold.contains(event.target)) fold() }
  const fold = () => {
    if (!options) return
    const folding = options
    options = null
    unfold.setAttribute('aria-expanded', 'false')
    removeEventListener('pointerdown', outside, true)
    leave(folding, [WHOLE, SMALLER], SNAPPY_20)
    count()
  }
  const showOptions = () => {
    options = document.createElement('div')
    options.className = 'choices glass'
    options.setAttribute('role', 'menu')
    options.innerHTML = `<button role="menuitemcheckbox" aria-checked="${frameChoice.on}"><i>${icon('check', 14)}</i>${text.deviceFrame}</button>`
    const row = options.firstChild
    row.onclick = () => {
      frameChoice.flip()
      row.setAttribute('aria-checked', frameChoice.on)
      setTimeout(() => { fold(); if (!node.inert) unfold.focus({ focusVisible: false }) }, TICK_SHOWN)
    }
    options.onkeydown = event => { if (event.key === 'Escape') { fold(); unfold.focus() } }
    node.append(options)
    unfold.setAttribute('aria-expanded', 'true')
    clearTimeout(timer)
    animate(options, [SMALLER, WHOLE], SNAPPY_20)
    row.focus({ focusVisible: false })
    addEventListener('pointerdown', outside, true)
  }
  const deliver = async () => {
    fold()
    exporting = true
    clearTimeout(timer)
    dismiss.focus({ focusVisible: false })
    become(text.exporting, '<i class="spinner"></i>')
    // The change to this sentence ends before the next one begins.
    const settled = new Promise(resolve => setTimeout(resolve, EXPORTING_AT_LEAST))
    try {
      await download(frameChoice.on)
      await settled
      if (node.inert) return
      become(text.downloaded, icon('check', 14))
      animate(middle.querySelector(':scope>.icon'), [{ opacity: 0, scale: .3 }, WHOLE], { ...SNAPPY_50, delay: 120 })
      linger = LINGER_DONE
    } catch (error) {
      console.debug('Trail could not download the capture', error.code, error.message)
      return toast(text.downloadFailed, { drawing: 'alert' })
    } finally {
      exporting = false
    }
    count()
  }

  node.dismiss = () => {
    fold()
    clearTimeout(timer)
    leave(node, [high, low], SMOOTH_35)
  }
  dismiss.onclick = () => node.dismiss()
  if (download) {
    node.querySelector('.download').onclick = deliver
    unfold.onclick = () => options ? fold() : showOptions()
  }
  node.onpointerenter = event => { if (event.pointerType === 'mouse') { hovered = true; clearTimeout(timer) } }
  node.onpointerleave = () => { hovered = false; count() }
  toasts.append(node)
  said.textContent = title
  animate(node, [low, high], SMOOTH_35)
  count()
}

/** What else the device does, beside its name. Without it the name goes back to the middle by itself. */
export function drawMore(shown) {
  const place = document.querySelector('.options'), more = place.firstElementChild
  if (!more.firstChild) more.innerHTML = button('more', icon('more'), text.more, 'aria-haspopup="menu" aria-expanded="false"')
  if (place.inert === !shown) return
  place.inert = !shown
  place.classList.toggle('away', !shown)
  if (!shown) document.querySelector('.menu[aria-modal]')?.dispatchEvent(new Event('cancel', { cancelable: true }))
}

export function openMenu(device, live, choose) {
  const menu = document.createElement('dialog'), anchor = document.querySelector('.more button')
  const items = [
    ...(live ? [['shake', 'shake', text.shake]] : []),
    ...(isPhysical(device) ? [['release', 'stop-using', text.stopUsing]] : [['restart', 'restart', text.restart], ['shut-down', 'power', text.shutDown]]),
  ]
  menu.className = 'menu'
  menu.setAttribute('role', 'menu')
  menu.setAttribute('aria-label', text.more)
  menu.innerHTML = items.map(([action, drawing, title]) => `<button role="menuitem" data-choice="${action}">${icon(drawing, 16)}${title}</button>`).join('')
  menu.setAttribute('aria-modal', 'true')
  document.querySelector('.stage').append(menu)
  const close = () => {
    // It leaves on its own while the page already answers.
    menu.removeAttribute('aria-modal')
    menu.close()
    menu.setAttribute('open', '')
    leave(menu, [WHOLE, SMALLER], SNAPPY_20)
    anchor.setAttribute('aria-expanded', 'false')
    anchor.focus({ preventScroll: true, focusVisible: false })
  }
  menu.oncancel = event => { event.preventDefault(); close() }
  menu.onclick = event => {
    const choice = event.target.closest('[data-choice]')?.dataset.choice
    close()
    if (choice) choose(choice)
  }
  menu.onkeydown = event => {
    const rows = [...menu.querySelectorAll('button')], step = { ArrowDown: 1, ArrowUp: -1 }[event.key]
    if (!step) return
    event.preventDefault()
    rows[(rows.indexOf(document.activeElement) + step + rows.length) % rows.length].focus()
  }
  menu.showModal()
  anchor.setAttribute('aria-expanded', 'true')
  const place = anchor.getBoundingClientRect(), middle = place.left + place.width / 2
  const left = Math.max(8, Math.min(innerWidth - menu.offsetWidth - 8, middle - menu.offsetWidth / 2))
  menu.style.left = `${left}px`
  menu.style.top = `${place.bottom + 8}px`
  menu.style.transformOrigin = `${middle - left}px 0`
  animate(menu, [SMALLER, WHOLE], SNAPPY_20)
}
