// The mirror's pictures: TRS1 chunks decoded with WebCodecs and drawn as they come.

const HEADER = 44, CONFIGURATION = 1, KEYFRAME = 2
const COMPANION_PANEL = 1, TURN_DECLARED = 2

/** One binary message of a screen stream; null for anything else. */
export function readChunk(buffer) {
  if (buffer.byteLength < HEADER) return null
  const view = new DataView(buffer)
  if (view.getUint32(0) !== 0x54525331) return null
  const flags = view.getUint8(7)
  return {
    kind: view.getUint8(4),
    codec: view.getUint8(5) === 2 ? 'hevc' : 'h264',
    companion: Boolean(flags & COMPANION_PANEL),
    turns: flags & TURN_DECLARED ? flags >> 2 & 3 : null,
    epoch: view.getBigUint64(8),
    timestamp: Number(view.getBigUint64(24) / 1000n),
    width: view.getUint32(32),
    height: view.getUint32(36),
    data: new Uint8Array(buffer, HEADER, view.getUint32(40)),
  }
}

const hex = byte => byte.toString(16).padStart(2, '0')

/** The codec's name in WebCodecs, read from its own configuration record. */
export function codecName(codec, record) {
  if (codec === 'h264') return `avc1.${[...record.subarray(1, 4)].map(hex).join('')}`
  const profile = record[1], view = new DataView(record.buffer, record.byteOffset, record.byteLength)
  let compatibility = view.getUint32(2), reversed = 0
  for (let bit = 0; bit < 32; bit++, compatibility >>>= 1) reversed = (reversed << 1 | compatibility & 1) >>> 0
  const constraints = [...record.subarray(6, 12)]
  while (constraints.length && !constraints.at(-1)) constraints.pop()
  const space = ['', 'A', 'B', 'C'][profile >> 6], level = `${profile & 32 ? 'H' : 'L'}${record[12]}`
  return ['hvc1', `${space}${profile & 31}`, reversed.toString(16), level, ...constraints.map(byte => byte.toString(16))].join('.')
}

export class VideoScreen {
  #decoder = null
  #configuration = null
  #waitsForKeyframe = true
  #askedAt = -Infinity
  #drawn = new Map()
  #context

  /** `onPicture({ width, height, turns, epoch })` when what is drawn changes shape or turn. */
  constructor(canvas, { onPicture, onFirst, requestKeyframe, onUnsupported }) {
    this.canvas = canvas
    this.#context = canvas.getContext('2d', { alpha: false, desynchronized: true })
    Object.assign(this, { onPicture, onFirst, requestKeyframe, onUnsupported, picture: null })
  }

  /** A new connection starts from its own configuration; the last picture stays until then. */
  restart() {
    this.#closeDecoder()
    this.#configuration = null
    this.hasPicture = false
  }

  close() { this.#closeDecoder() }

  push(chunk) {
    if (chunk.companion) return
    if (chunk.kind === CONFIGURATION) {
      this.#configuration = { codec: codecName(chunk.codec, chunk.data), description: chunk.data.slice() }
      this.#open()
      return
    }
    if (!this.#decoder) return
    const key = chunk.kind === KEYFRAME
    // A picture that waits is late: start again from the next whole one.
    if (!key && this.#decoder.decodeQueueSize > 8) this.#waitsForKeyframe = true
    if (this.#waitsForKeyframe && !key) return this.#askForKeyframe()
    this.#waitsForKeyframe = false
    this.#drawn.set(chunk.timestamp, chunk)
    try {
      this.#decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: chunk.timestamp, data: chunk.data }))
    } catch (error) {
      this.#recover(error)
    }
  }

  #askForKeyframe() {
    if (performance.now() - this.#askedAt < 500) return
    this.#askedAt = performance.now()
    this.requestKeyframe()
  }

  #closeDecoder() {
    if (this.#decoder && this.#decoder.state !== 'closed') this.#decoder.close()
    this.#decoder = null
    this.#drawn.clear()
    this.#waitsForKeyframe = true
  }

  #open() {
    this.#closeDecoder()
    if (!('VideoDecoder' in window)) return this.onUnsupported()
    const decoder = this.#decoder = new VideoDecoder({
      output: frame => this.#draw(frame),
      error: error => { if (decoder === this.#decoder) this.#recover(error) },
    })
    try {
      decoder.configure({ ...this.#configuration, optimizeForLatency: true })
    } catch (error) {
      console.error('The video configuration was refused', error)
      this.#closeDecoder()
      this.onUnsupported()
    }
  }

  #recover(error) {
    console.debug('The video decoder starts again', error)
    if (error.name === 'NotSupportedError') {
      this.#closeDecoder()
      return this.onUnsupported()
    }
    this.#open()
    this.#askForKeyframe()
  }

  #draw(frame) {
    const chunk = this.#drawn.get(frame.timestamp)
    for (const timestamp of this.#drawn.keys()) if (timestamp <= frame.timestamp) this.#drawn.delete(timestamp)
    const width = chunk?.width || frame.displayWidth, height = chunk?.height || frame.displayHeight
    if (this.canvas.width !== width || this.canvas.height !== height) Object.assign(this.canvas, { width, height })
    // Draw at native size so the canvas clips an iPhone's right and bottom padding.
    // WebKit ignores the source rectangle when drawing a VideoFrame.
    if (width <= frame.displayWidth && height <= frame.displayHeight) this.#context.drawImage(frame, 0, 0)
    else this.#context.drawImage(frame, 0, 0, width, height)
    frame.close()
    const turns = chunk?.turns ?? null, last = this.picture
    if (!last || last.width !== width || last.height !== height || last.turns !== turns) this.onPicture(this.picture = { width, height, turns })
    if (!this.hasPicture) {
      this.hasPicture = true
      this.onFirst()
    }
  }
}
