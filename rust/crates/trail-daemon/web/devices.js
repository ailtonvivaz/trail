// What a device's published state means on the page. Pure: the daemon decides the state, this only reads it.

export const isPhysical = device => device.environment === 'physical' || /^(ios|android)-device:/.test(device.deviceId)
export const isAndroid = device => device.platform === 'android'

/** Trail is on it: running or in use. */
const LIT = new Set(['on', 'inUse', 'opening', 'reconnecting', 'failed'])
export const isLit = device => LIT.has(device.displayState)
export const isMissing = device => device.displayState === 'disconnected' || (!isPhysical(device) && device.observedState === 'unavailable')
export const hasScreen = device => device.displayState === 'on' || device.displayState === 'inUse'
export const isBusy = device => ['starting', 'stopping', 'opening', 'reconnecting'].includes(device.displayState)

/** The list's order: what is on, what can be used, what is off, what is not here. */
export function tier(device) {
  if (isMissing(device)) return 3
  if (isLit(device)) return 0
  return ['connected', 'inUseByOtherTrail', 'needsAttention'].includes(device.displayState) ? 1 : 2
}

export const transport = device => device.physicalConnection?.activeTransport === 'network' ? 'wifi' : device.physicalConnection ? 'usb' : ''

/** The artwork's name in the icon set. */
export function artwork(device) {
  const model = `${device.hardwareModel ?? ''} ${device.physicalConnection?.hardwareModel ?? ''} ${device.modelName ?? ''}`.toLowerCase()
  if (!isAndroid(device)) return /duo/.test(model) ? 'duo-closed' : /ipad/.test(model) ? 'tablet' : 'iphone'
  return /fold/.test(model) ? 'fold-closed' : /tablet|\btab\b/.test(model) ? 'tablet' : 'android-phone'
}

const plain = text => text.toLowerCase().replaceAll('-', '')
export function matches(device, search) {
  const via = { wifi: 'Wi-Fi', usb: 'USB', '': '' }[transport(device)]
  return plain([device.name, device.runtime, device.modelName ?? '', via].join(' ')).includes(plain(search.trim()))
}

export const firstToShow = devices => [...devices].sort((a, b) => tier(a) - tier(b))[0]

/** The agent that holds the device, as the page names and paints it; null when a person or nobody does. */
export function agentOf(drivers) {
  const author = drivers?.controller?.client
  if (!author || (author.kind !== 'cli' && author.kind !== 'mcp')) return null
  const name = author.name?.toLowerCase() ?? '', id = author.instanceId.toLowerCase()
  const brand = /claude/.test(name) || id.includes('-claude-') ? 'claude'
    : /codex|openai/.test(name) || id.includes('-codex-') ? 'codex'
      : /cursor|grok/.test(name) || id.includes('-cursor-') ? 'cursor'
        : author.kind === 'cli' ? 'cli' : 'other'
  return { id: author.instanceId, name: author.name || (author.kind === 'cli' ? 'CLI' : 'MCP'), brand }
}
