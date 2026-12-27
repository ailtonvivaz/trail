// The apps' curves (SwiftUI springs) as CSS `linear()`. Whoever asks for less motion gets the change at once.
export const calm = matchMedia('(prefers-reduced-motion: reduce)')

/** `seconds` is the spring's duration; `bounce` 0 is `.smooth`, 0.15 `.snappy`. */
function spring(seconds, bounce = 0) {
  const speed = 2 * Math.PI / seconds, damping = 1 - bounce, wave = speed * Math.sqrt(1 - damping * damping)
  const at = t => bounce
    ? 1 - Math.exp(-damping * speed * t) * (Math.cos(wave * t) + damping * speed / wave * Math.sin(wave * t))
    : 1 - (1 + speed * t) * Math.exp(-speed * t)
  const end = seconds * 1.5, steps = 36
  const points = Array.from({ length: steps + 1 }, (_, i) => i === steps ? 1 : at(end * i / steps).toFixed(4))
  return { duration: Math.round(end * 1000), easing: `linear(${points})` }
}

export const SMOOTH = spring(.5), SMOOTH_35 = spring(.35), SMOOTH_45 = spring(.45), SNAPPY_20 = spring(.2, .15), SNAPPY_30 = spring(.3, .15), SNAPPY_50 = spring(.5, .15), GLOW = spring(.4), SETTLE = spring(.18, .3)
export const transition = (property, curve) => calm.matches ? 'none' : `${property} ${curve.duration}ms ${curve.easing}`
export const BLURRED = { opacity: 0, filter: 'blur(8px)' }, SHARP = { opacity: 1, filter: 'blur(0)' }

export const animate = (node, frames, curve) => calm.matches ? null : node.animate(frames, { ...curve, fill: 'backwards' })

/** Animates out and only then leaves the page; meanwhile it takes no touch and no screen reader. */
export function leave(node, frames, curve) {
  node.inert = true
  node.setAttribute('aria-hidden', 'true')
  const animation = calm.matches ? null : node.animate(frames, { ...curve, fill: 'forwards' })
  if (animation) animation.onfinish = () => node.remove()
  else node.remove()
}

/** Changes the inside of a part that stays: its width goes to the new one while one content becomes the other. */
export function morph(node, markup, dress) {
  const before = node.getBoundingClientRect().width, old = document.createElement('span')
  node.querySelectorAll(':scope>.leaving').forEach(part => part.remove())
  node.getAnimations().forEach(animation => animation.id === 'width' && animation.cancel())
  old.className = 'leaving'
  old.append(...node.childNodes)
  node.innerHTML = markup
  dress?.()
  if (!before || !old.childNodes.length || calm.matches) return
  const after = node.getBoundingClientRect().width
  for (const part of node.children) animate(part, [BLURRED, {}], SMOOTH)
  node.append(old)
  leave(old, [SHARP, BLURRED], SMOOTH)
  animate(node, [{ width: `${before}px` }, { width: `${after}px` }], SMOOTH).id = 'width'
}
