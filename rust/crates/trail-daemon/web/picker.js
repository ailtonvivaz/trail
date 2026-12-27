// The list of devices: the Desktop's sidebar as a card under the device's name, or a sheet on a narrow page.
import { artwork, isLit, isMissing, isBusy, isPhysical, matches, tier, transport } from './devices.js'
import { icon } from './icons.js'
import { SMOOTH, SMOOTH_35, SMOOTH_45, SNAPPY_20, SNAPPY_30, animate, leave } from './motion.js'
import { escaped, text } from './text.js'

const narrow = matchMedia('(max-width:520px)')

export class Picker {
  #rows = new Map()

  /** `source()` → { devices, selected }; `choose(deviceId)`; `closed()`. */
  constructor(button, source, choose, closed) {
    Object.assign(this, { button, source, closed })
    const menu = this.menu = document.createElement('dialog')
    menu.className = 'picker'
    menu.setAttribute('aria-label', text.choose)
    menu.innerHTML = `<div class="head"><i class="grip"></i><label class="search">${icon('search', 16)}<input type="search" aria-label="${text.search}" placeholder="${text.search}" autocomplete="off"></label><button class="close" title="${text.close}" aria-label="${text.close}">${icon('close', 14)}</button></div><div class="items"></div>`
    document.querySelector('.stage').append(menu)
    this.input = menu.querySelector('input')
    this.items = menu.querySelector('.items')
    this.input.oninput = () => { this.update(); this.items.scrollTop = 0 }
    this.update()
    menu.oncancel = event => { event.preventDefault(); this.close() }
    menu.onkeydown = event => this.#key(event)
    menu.querySelector('.close').onclick = () => this.close()
    menu.onclick = event => {
      const row = event.target.closest('[data-device]')
      if (row) { this.close(); return choose(row.dataset.device) }
      const box = menu.getBoundingClientRect()
      if (event.target === menu && (event.clientX < box.left || event.clientX > box.right || event.clientY < box.top || event.clientY > box.bottom)) this.close()
    }
    this.#drag(menu.querySelector('.head'))
    button.setAttribute('aria-expanded', 'true')
    menu.showModal()
    if (narrow.matches) animate(menu, [{ translate: '0 100%' }, { translate: '0 0' }], SMOOTH_45)
    else animate(menu, [{ opacity: 0, scale: .94, translate: '0 -10px' }, { opacity: 1, scale: 1, translate: '0 0' }], SNAPPY_30)
    if (matchMedia('(pointer:coarse)').matches) this.input.blur()
    else this.input.focus()
    this.items.querySelector('[aria-current=true]')?.scrollIntoView({ block: 'nearest' })
  }

  #node(key, tag, name) {
    if (!this.#rows.has(key)) {
      const node = document.createElement(tag)
      node.className = name
      this.#rows.set(key, node)
    }
    return this.#rows.get(key)
  }

  /** One node per device: it is what moves when the device changes place. */
  #row(device, selected) {
    const node = this.#node(device.deviceId, 'button', 'device'), via = transport(device), missing = isMissing(device), name = via === 'wifi' ? 'Wi-Fi' : 'USB'
    const end = isBusy(device) ? '<span class="spinner"></span>' : isPhysical(device) && via && !missing ? `<span role="img" aria-label="${name}" title="${name}">${icon(via, 16)}</span>` : ''
    const markup = `<span class="art">${icon(`${artwork(device)}-disc`, 21)}</span><span class="names"><strong>${escaped(device.name)}</strong><small>${escaped(device.runtime)}</small></span><span class="connection">${end}</span>`
    if (node.markup !== markup) node.innerHTML = node.markup = markup
    node.dataset.device = device.deviceId
    node.dataset.lit = isLit(device)
    node.disabled = missing
    node.setAttribute('aria-current', device.deviceId === selected)
    return node
  }

  update() {
    const { devices, selected } = this.source(), found = devices.filter(device => matches(device, this.input.value)).sort((a, b) => tier(a) - tier(b)), wanted = []
    for (const [key, title, group] of [['h-here', text.available, found.filter(device => !isMissing(device))], ['h-gone', text.unavailable, found.filter(isMissing)]]) {
      if (!group.length) continue
      const heading = this.#node(key, 'h2', '')
      heading.textContent = title
      wanted.push(heading, ...group.map(device => this.#row(device, selected)))
    }
    if (!wanted.length) {
      const none = this.#node('none', 'p', '')
      none.setAttribute('role', 'status')
      none.textContent = text.none
      wanted.push(none)
    }
    const { items, menu } = this, current = [...items.children].filter(node => !node.inert)
    if (current.length === wanted.length && current.every((node, i) => node === wanted[i])) return
    const moves = menu.open && current.length, origin = items.getBoundingClientRect().top - items.scrollTop, focused = document.activeElement
    const places = new Map(current.map(node => [node, node.getBoundingClientRect().top - origin])), height = menu.getBoundingClientRect().height
    items.querySelectorAll('[inert]').forEach(node => node.remove())
    current.forEach(node => node.getAnimations().forEach(animation => animation.id === 'move' && animation.cancel()))
    items.replaceChildren(...wanted)
    if (items.contains(focused)) focused.focus({ preventScroll: true })
    if (!moves) return
    const start = items.getBoundingClientRect().top - items.scrollTop
    for (const node of wanted) {
      const before = places.get(node), after = node.getBoundingClientRect().top - start
      const animation = before === undefined ? animate(node, [{ opacity: 0 }, { opacity: 1 }], SMOOTH_35)
        : Math.abs(before - after) > 1 ? animate(node, [{ translate: `0 ${before - after}px` }, { translate: '0 0' }], SMOOTH) : null
      if (animation) animation.id = 'move'
    }
    const grown = menu.getBoundingClientRect().height
    if (Math.abs(height - grown) > 1) {
      items.style.overflow = 'hidden'
      const animation = animate(menu, [{ height: `${height}px` }, { height: `${grown}px` }], SMOOTH)
      if (animation) animation.onfinish = () => { items.style.overflow = '' }
      else items.style.overflow = ''
    }
  }

  /** The dialog leaves at once, so the page answers; what fades is a copy of it. */
  close() {
    const { menu, items, button } = this
    if (!menu.open) return
    const box = menu.getBoundingClientRect(), echo = document.createElement('div'), veil = document.createElement('div'), scrolled = items.scrollTop
    echo.className = 'picker echo'
    veil.className = 'veil'
    echo.append(...[...menu.childNodes].map(node => node.cloneNode(true)))
    Object.assign(echo.style, { inset: 'auto', left: `${box.left}px`, top: `${box.top}px`, width: `${box.width}px`, height: `${box.height}px`, maxHeight: 'none' })
    menu.close()
    menu.remove()
    document.querySelector('.stage').append(veil, echo)
    echo.querySelector('.items').scrollTop = scrolled
    leave(veil, [{ opacity: 1 }, { opacity: 0 }], SMOOTH_35)
    if (narrow.matches) leave(echo, [{ translate: '0 0' }, { translate: `0 ${box.height + 24}px` }], SMOOTH_35)
    else leave(echo, [{ opacity: 1, scale: 1, translate: '0 0' }, { opacity: 0, scale: .96, translate: '0 -8px' }], SNAPPY_20)
    button.setAttribute('aria-expanded', 'false')
    button.focus({ preventScroll: true })
    this.closed()
  }

  #key(event) {
    if (event.key === 'Escape') return event.stopPropagation()
    const rows = [...this.items.querySelectorAll('button:enabled')].filter(node => !node.inert)
    if (event.key === 'Enter' && event.target === this.input) { event.preventDefault(); return rows[0]?.click() }
    if (!rows.length || !['ArrowDown', 'ArrowUp'].includes(event.key)) return
    event.preventDefault()
    const at = rows.indexOf(document.activeElement), down = event.key === 'ArrowDown'
    if (!down && at === 0) this.input.focus()
    else rows[at < 0 ? (down ? 0 : rows.length - 1) : (at + (down ? 1 : -1) + rows.length) % rows.length].focus()
  }

  /** As a sheet it follows the finger by its top: let go far or fast, it closes. */
  #drag(head) {
    let pull = null
    head.onpointerdown = event => {
      if (!narrow.matches || event.target.closest('input,button')) return
      pull = { y: event.clientY, t: event.timeStamp, distance: 0, speed: 0 }
      head.setPointerCapture(event.pointerId)
    }
    head.onpointermove = event => {
      if (!pull) return
      const distance = Math.max(0, event.clientY - pull.y)
      Object.assign(pull, { speed: (distance - pull.distance) / Math.max(1, event.timeStamp - pull.t), distance, t: event.timeStamp })
      this.menu.style.translate = `0 ${distance}px`
    }
    head.onpointerup = head.onpointercancel = event => {
      if (!pull) return
      const { distance, speed } = pull
      pull = null
      if (event.type === 'pointerup' && (distance > 110 || speed > .6)) return this.close()
      this.menu.style.translate = ''
      if (distance) animate(this.menu, [{ translate: `0 ${distance}px` }, { translate: '0 0' }], SMOOTH_35)
    }
  }
}
