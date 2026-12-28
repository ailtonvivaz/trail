// One device's live screen: pictures in, touches and commands out, on `/v0/screen-streams`.
import { DaemonError, client, socketAddress } from './daemon.js'
import { readChunk } from './video.js'

const RETRY_DELAYS = [0, 100, 300, 800], RETRY_LIMIT = 3000
const RETRIED = new Set(['daemon_unavailable', 'host_transport_unavailable', 'timeout'])
/** Controls sent and not answered yet. More would only queue behind them, late. */
const IN_FLIGHT = 2
// A slow first response can leave a whole drag waiting. Keep its first steps and its latest
// position, at most three frames, so the device sees movement before the finger lifts.
const BUFFERED_MOVES = 3, MOVE_INTERVAL = 1000 / 60

export class ScreenStream {
  #socket = null
  #queue = []
  #waiting = new Map()
  #lostAt = 0
  #attempt = 0
  #timer = 0
  #moveTimer = 0
  #closed = false

  /** `on`: chunk(chunk), state('connecting' | 'live' | 'lost', error), touch(event), rejected(error). */
  constructor(deviceId, on) {
    this.deviceId = deviceId
    this.on = on
    this.state = 'connecting'
    this.#open()
  }

  close() {
    this.#closed = true
    clearTimeout(this.#timer)
    this.#drop()
    const socket = this.#socket
    if (socket?.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ type: 'stream.close', requestId: crypto.randomUUID() }))
    socket?.close()
  }

  requestKeyframe() { this.#write({ type: 'stream.requestKeyframe', requestId: crypto.randomUUID() }) }

  /** Resolves when the daemon took the command. */
  command(command, fields = {}) {
    return new Promise((resolve, reject) => {
      if (this.state !== 'live') return reject(new DaemonError({ code: 'daemon_unavailable', message: 'The screen stream is not open.' }))
      this.#queue.push({ message: { type: 'stream.command', command, ...fields }, resolve, reject })
      this.#pump()
    })
  }

  pointer(gesture, phase, point) {
    if (this.state !== 'live') return
    if (phase === 'moved' && this.#queue.length >= BUFFERED_MOVES
        && this.#queue.slice(-BUFFERED_MOVES).every(entry => entry.gesture === gesture && entry.phase === 'moved')) {
      this.#queue.at(-1).message.contacts[0].point = point
    } else this.#queue.push({ gesture, phase, message: { type: 'stream.pointer', gestureId: gesture.id, contacts: [{ id: 0, phase, point }] } })
    this.#pump()
  }

  #pump() {
    if (this.#moveTimer) return
    while (this.#queue.length && this.#waiting.size < IN_FLIGHT) {
      const entry = this.#queue.shift(), requestId = crypto.randomUUID()
      if (entry.gesture) entry.message.gestureSequence = entry.gesture.sequence = (entry.gesture.sequence ?? 0) + 1
      this.#waiting.set(requestId, entry)
      this.#write({ ...entry.message, requestId })
      // Only pace a backlog. Live moves, taps and commands normally leave immediately.
      if (entry.phase === 'moved' && this.#queue[0]?.gesture === entry.gesture) {
        this.#moveTimer = setTimeout(() => { this.#moveTimer = 0; this.#pump() }, MOVE_INTERVAL)
        return
      }
    }
  }

  #write(message) {
    if (this.#socket?.readyState === WebSocket.OPEN) this.#socket.send(JSON.stringify(message))
  }

  #drop() {
    clearTimeout(this.#moveTimer)
    this.#moveTimer = 0
    const failure = new DaemonError({ code: 'daemon_unavailable', message: 'The screen stream ended.' })
    for (const entry of [...this.#waiting.values(), ...this.#queue]) entry.reject?.(failure)
    this.#waiting.clear()
    this.#queue = []
  }

  #answer(event, failure) {
    const entry = this.#waiting.get(event.correlationId)
    if (!entry) return
    this.#waiting.delete(event.correlationId)
    if (failure) {
      if (entry.gesture) this.#queue = this.#queue.filter(other => other.gesture !== entry.gesture)
      this.on.rejected(failure)
      entry.reject?.(failure)
    } else entry.resolve?.()
    this.#pump()
  }

  #open() {
    const socket = this.#socket = new WebSocket(socketAddress('/v0/screen-streams'))
    socket.binaryType = 'arraybuffer'
    let failure = null
    socket.onopen = () => socket.send(JSON.stringify({ type: 'stream.open', requestId: crypto.randomUUID(), deviceId: this.deviceId, ...client }))
    socket.onmessage = message => {
      if (this.#closed) return
      if (typeof message.data !== 'string') {
        const chunk = readChunk(message.data)
        if (chunk) this.on.chunk(chunk)
        return
      }
      const event = JSON.parse(message.data)
      const refused = () => new DaemonError({ code: event.errorCode, message: event.errorMessage, details: event.errorDetails })
      switch (event.type) {
        case 'stream.opened':
          this.#attempt = this.#lostAt = 0
          this.#set('live')
          break
        case 'stream.touch': this.on.touch(event); break
        case 'stream.pointerAccepted': case 'stream.commandAccepted': this.#answer(event); break
        case 'stream.pointerRejected': case 'stream.commandRejected': this.#answer(event, refused()); break
        case 'stream.error': failure = refused(); break
        case 'stream.closed': failure ??= new DaemonError({ code: 'session_ended', message: event.reason }); break
      }
    }
    socket.onclose = () => {
      this.#drop()
      if (!this.#closed) this.#lose(failure ?? new DaemonError({ code: 'daemon_unavailable', message: 'The screen stream ended.' }))
    }
  }

  #lose(error) {
    this.#lostAt ||= performance.now()
    const wait = RETRY_DELAYS[Math.min(this.#attempt++, RETRY_DELAYS.length - 1)]
    if (!RETRIED.has(error.code) || performance.now() - this.#lostAt + wait > RETRY_LIMIT) return this.#set('lost', error)
    this.#set('connecting')
    this.#timer = setTimeout(() => this.#open(), wait)
  }

  #set(state, error) {
    this.state = state
    this.on.state(state, error)
  }
}
