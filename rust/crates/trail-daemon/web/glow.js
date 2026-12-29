// The ring of light around a device an agent uses: the apps' `PresenceGlow`, painted once per size and turned by opacity alone.
import { calm } from './motion.js'

/** Each agent's color: its mark's, and the light's in the dark and in the light. */
export const BRANDS = {
  claude: { color: '#f09748', dark: [255, 146, 48], light: [255, 141, 40] },
  codex: { color: '#707cf7', dark: [109, 124, 255], light: [97, 85, 245] },
  cursor: { color: '#5fcfdd', dark: [0, 210, 224], light: [0, 195, 208] },
  cli: { color: '#ca43ea', dark: [219, 52, 242], light: [203, 48, 224] },
  other: { color: '#ca43ea', dark: [219, 52, 242], light: [203, 48, 224] },
}

/** The person's own color. */
export const ACCENT = { dark: '76,155,255', light: '0,104,217' }

const REACH = 34
const ramp = (from, to, value) => { const t = Math.max(0, Math.min(1, (value - from) / (to - from))); return t * t * (3 - 2 * t) }

function arc([red, green, blue], halfWidth, halfHeight, radius, degrees, light, still) {
  const width = Math.ceil(2 * (halfWidth + REACH)), height = Math.ceil(2 * (halfHeight + REACH)), canvas = document.createElement('canvas')
  Object.assign(canvas, { width, height })
  const context = canvas.getContext('2d'), image = context.createImageData(width, height), data = image.data, turn = degrees * Math.PI / 180
  const nearWidth = light ? 3.2 : 2.5, farWidth = light ? 11.5 : 9.5, nearGain = light ? .82 : .5, farGain = light ? .72 : .52
  for (let row = 0, at = 0; row < height; row++) for (let column = 0; column < width; column++, at += 4) {
    const x = column + .5 - width / 2, y = row + .5 - height / 2, cornerX = Math.abs(x) - (halfWidth - radius), cornerY = Math.abs(y) - (halfHeight - radius)
    const distance = Math.max(0, Math.hypot(Math.max(cornerX, 0), Math.max(cornerY, 0)) + Math.min(Math.max(cornerX, cornerY), 0) - radius)
    if (distance >= REACH - 1) continue
    const near = Math.exp(-distance * distance / (2 * nearWidth * nearWidth)), far = Math.exp(-distance * distance / (2 * farWidth * farWidth))
    const lobe = Math.max(0, Math.cos(2 * (Math.atan2(y / halfHeight, x / halfWidth) - turn))), strength = lobe ** 2.2
    const core = still ? 0 : lobe ** 7 * (near * .65 + far * .4), blend = core * (light ? .35 : .5)
    const tint = channel => light ? channel * (1 - .18 * blend) : channel + (255 - channel) * blend
    data[at] = tint(red)
    data[at + 1] = tint(green)
    data[at + 2] = tint(blue)
    data[at + 3] = 255 * Math.min(1, (near * nearGain * (still ? .68 : .16 + .84 * strength) + far * farGain * (still ? .58 : .08 + .92 * strength)) * (1 - ramp(REACH * .65, REACH - 1, distance)))
  }
  context.putImageData(image, 0, 0)
  return canvas
}

/** `box`: the case's outline inside the device, in pixels: `{ x, y, width, height, radius }`. */
export function glow(brand, box, light) {
  const node = document.createElement('div'), breath = document.createElement('div'), color = BRANDS[brand][light ? 'light' : 'dark']
  const layers = (calm.matches ? [45] : [45, 135]).map(degrees => arc(color, box.width / 2, box.height / 2, box.radius, degrees, light, calm.matches))
  node.className = 'glow'
  const { width, height } = layers[0]
  Object.assign(node.style, { left: `${box.x + (box.width - width) / 2}px`, top: `${box.y + (box.height - height) / 2}px`, width: `${width}px`, height: `${height}px` })
  breath.append(...layers)
  node.append(breath)
  return node
}
