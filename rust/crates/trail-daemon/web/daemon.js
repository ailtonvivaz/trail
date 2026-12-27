// The page's way to the daemon that serves it: requests, and live state on `/v0/observations`.

/** The channel writes a date as the seconds since 2001 began, in UTC; the page counts milliseconds since 1970. */
export const moment = seconds => Date.UTC(2001, 0, 1) + seconds * 1000

/** This tab, as the daemon tells its clients apart. */
export const instanceId = `trail-web-${crypto.randomUUID()}`
export const client = { clientKind: 'desktop', clientInstanceId: instanceId }

export class DaemonError extends Error {
  constructor({ code, message, details = [] }) {
    super(message)
    this.code = code
    this.details = details
  }
  get reason() { return this.details.find(detail => detail.key === 'reason')?.value }
}

const unreachable = () => new DaemonError({ code: 'daemon_unavailable', message: 'The daemon did not answer.' })

async function send(path, body, confirmed) {
  let response
  try {
    response = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...(confirmed && { 'Trail-Confirm': 'true' }) },
      body: JSON.stringify(body),
    })
  } catch (error) {
    console.debug('Trail request failed', path, error)
    throw unreachable()
  }
  if (response.ok) return response
  const failure = await response.json().catch(error => { console.debug('Trail answered without an error body', path, error) })
  throw failure?.error ? new DaemonError(failure.error) : unreachable()
}

export const post = async (path, body, { confirmed = false } = {}) => (await send(path, body, confirmed)).json()
export const postForBlob = async (path, body) => (await send(path, body, false)).blob()

export const socketAddress = path => `ws://${location.host}${path}`

/** One WebSocket for every topic. A subscription outlives the socket: it is asked again after each reconnection. */
export class Observations {
  #subscriptions = new Map()
  #socket = null
  #attempt = 0
  #next = 0

  /** `onConnection(true)` when the daemon answers, `false` when it stops answering. */
  constructor(onConnection) {
    this.onConnection = onConnection
    this.#connect()
    addEventListener('online', () => this.#connect())
  }

  observe(topic, deviceId, onValue) {
    const subscription = { topic, deviceId, onValue, id: '' }
    this.#subscribe(subscription)
    return () => {
      this.#subscriptions.delete(subscription.id)
      subscription.stopped = true
      this.#send({ type: 'observe.unsubscribe', id: subscription.id })
    }
  }

  #subscribe(subscription) {
    if (subscription.stopped) return
    this.#subscriptions.delete(subscription.id)
    subscription.id = `s${++this.#next}`
    this.#subscriptions.set(subscription.id, subscription)
    const { id, topic, deviceId } = subscription
    this.#send({ type: 'observe.subscribe', id, topic, ...(deviceId && { deviceId }) })
  }

  #send(message) {
    if (this.#socket?.readyState === WebSocket.OPEN) this.#socket.send(JSON.stringify(message))
  }

  #connect() {
    if (this.#socket && this.#socket.readyState <= WebSocket.OPEN) return
    const socket = this.#socket = new WebSocket(socketAddress('/v0/observations'))
    socket.onopen = () => {
      for (const subscription of [...this.#subscriptions.values()]) this.#subscribe(subscription)
    }
    socket.onmessage = event => {
      const message = JSON.parse(event.data)
      const subscription = this.#subscriptions.get(message.id)
      if (message.type === 'observe.welcome') {
        this.#attempt = 0
        this.onConnection(true)
      } else if (message.type === 'observe.state' || message.type === 'observe.subscribed' && 'value' in message) {
        // The answer to a subscription already carries what is known.
        subscription?.onValue(message.value)
      }
      else if (message.type === 'observe.unsubscribed' && subscription && message.reason !== 'client') {
        console.debug('Trail topic ended', subscription.topic, message.reason, message.error?.code)
        setTimeout(() => this.#subscriptions.has(subscription.id) && this.#subscribe(subscription), 1000)
      } else if (message.type === 'observe.error') console.debug('Trail observation refused', message.error)
    }
    socket.onclose = () => {
      this.onConnection(false)
      setTimeout(() => this.#connect(), Math.min(3000, 250 * 2 ** this.#attempt++))
    }
  }
}
