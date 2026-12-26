package app.vivaz.trail.runner

/**
 * TalkBack supplies a speech rate with every request (100 = normal). The forwarded voice
 * drives the queue. Only a device with no working voice needs a synthetic duration.
 */
internal object TrailSpeechPacing {
  const val NORMAL_RATE = 100
  const val MS_PER_CHARACTER_AT_NORMAL_RATE = 65
  const val MIN_DURATION_MS = 100
  const val MAX_DURATION_MS = 8_000

  // TalkBack's own slider stays inside 10%..600%; a value outside it is clamped, never trusted
  // as a divisor (a request without a rate reports 0).
  private const val MIN_RATE = 10
  private const val MAX_RATE = 600

  /** The request's rate made safe: 0 or a missing rate means normal. */
  fun effectiveRate(requestRate: Int): Int =
    if (requestRate <= 0) NORMAL_RATE else requestRate.coerceIn(MIN_RATE, MAX_RATE)

  /** The multiplier `TextToSpeech.setSpeechRate` takes (1.0 = normal). */
  fun forwardedRate(requestRate: Int): Float = effectiveRate(requestRate) / NORMAL_RATE.toFloat()

  fun forwardedVolume(requestVolume: Float): Float? =
    requestVolume.takeIf { it.isFinite() }?.coerceIn(0f, 1f)

  /** A missing engine callback must not hold TalkBack's queue indefinitely. */
  fun watchdogMs(characters: Int, requestRate: Int): Int =
    (durationMs(characters, requestRate) * 3 + 2_000).coerceIn(5_000, 26_000)

  /**
   * Whether a phrase whose stream ended without a callback from the device voice played to its end.
   * Without a voice the paced stream is the speech, so reaching its length completes it; with a voice
   * only the voice's own callback completes it, and a stop, an error while it plays or the watchdog
   * interrupts it.
   */
  fun pacedStreamCompleted(forwarded: Boolean, stopped: Boolean, elapsedMs: Long, limitMs: Int): Boolean =
    !forwarded && !stopped && elapsedMs >= limitMs

  /** How long the queue holds a phrase of [characters] at [requestRate]. */
  fun durationMs(characters: Int, requestRate: Int): Int {
    val atNormal = characters.toLong() * MS_PER_CHARACTER_AT_NORMAL_RATE
    val scaled = atNormal * NORMAL_RATE / effectiveRate(requestRate)
    return scaled.coerceIn(MIN_DURATION_MS.toLong(), MAX_DURATION_MS.toLong()).toInt()
  }
}

/** Callbacks for a flushed request may arrive while the next request is playing. */
internal class TrailSpeechPlayback(val mark: Long) {
  val id = "trail-$mark"
  @Volatile var finished = false
    private set
  /** The device voice gave up before it began: nothing plays, so the paced stream is the speech. */
  @Volatile var voiceUnavailable = false
    private set
  private var began = false

  @Synchronized
  fun started(requestID: String?) {
    if (finished || id != requestID) return
    began = true
    RunnerScreenReaderJournal.markStarted(mark)
  }

  /** An error after the voice began cuts the phrase; before that, the phrase is still to be paced. */
  @Synchronized
  fun failed(requestID: String?) {
    if (finished || id != requestID) return
    if (began) finish(requestID, interrupted = true) else voiceUnavailable = true
  }

  @Synchronized
  fun finish(requestID: String?, interrupted: Boolean) {
    if (finished || id != requestID) return
    if (interrupted) RunnerScreenReaderJournal.markInterrupted(mark)
    else RunnerScreenReaderJournal.markCompleted(mark)
    finished = true
  }
}
