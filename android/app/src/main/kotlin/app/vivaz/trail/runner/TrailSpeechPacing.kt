package app.vivaz.trail.runner

/**
 * How fast [TrailSpeechService] speaks a phrase. TalkBack sends its speech rate with every
 * request (`SynthesisRequest.speechRate`, 100 = normal), so the phrase forwarded to the device's
 * own voice and the paced queue both follow the rate the person picked in the screen reader;
 * otherwise the sound and TalkBack's cuts would stay at the normal rate.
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

  /** How long the queue holds a phrase of [characters] at [requestRate]. */
  fun durationMs(characters: Int, requestRate: Int): Int {
    val atNormal = characters.toLong() * MS_PER_CHARACTER_AT_NORMAL_RATE
    val scaled = atNormal * NORMAL_RATE / effectiveRate(requestRate)
    return scaled.coerceIn(MIN_DURATION_MS.toLong(), MAX_DURATION_MS.toLong()).toInt()
  }
}
