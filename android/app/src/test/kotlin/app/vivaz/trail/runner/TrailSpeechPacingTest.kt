package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TrailSpeechPacingTest {
  @Test
  fun `forwarding preserves mute and the requested volume without forcing absent values`() {
    assertNull(TrailSpeechPacing.forwardedVolume(Float.NaN))
    assertNull(TrailSpeechPacing.forwardedVolume(Float.POSITIVE_INFINITY))
    assertEquals(0f, TrailSpeechPacing.forwardedVolume(-1f))
    assertEquals(0f, TrailSpeechPacing.forwardedVolume(0f))
    assertEquals(0.75f, TrailSpeechPacing.forwardedVolume(0.75f))
    assertEquals(1f, TrailSpeechPacing.forwardedVolume(1.1f))
  }

  @Test
  fun `voice watchdog leaves room for playback and bounds a missing callback`() {
    assertTrue(TrailSpeechPacing.watchdogMs(11, 100) > TrailSpeechPacing.durationMs(11, 100))
    assertEquals(26_000, TrailSpeechPacing.watchdogMs(Int.MAX_VALUE, 1))
  }

  @Test
  fun `a paced stream without a device voice completes at its length and only a stop or early end interrupts it`() {
    assertTrue(TrailSpeechPacing.pacedStreamCompleted(forwarded = false, stopped = false, elapsedMs = 650, limitMs = 650))
    assertFalse(TrailSpeechPacing.pacedStreamCompleted(forwarded = false, stopped = true, elapsedMs = 650, limitMs = 650))
    assertFalse(TrailSpeechPacing.pacedStreamCompleted(forwarded = false, stopped = false, elapsedMs = 120, limitMs = 650))
    assertFalse(TrailSpeechPacing.pacedStreamCompleted(forwarded = true, stopped = false, elapsedMs = 9_000, limitMs = 5_000))
  }

  @Test
  fun `paces a phrase at 65 ms a character at the normal rate`() {
    assertEquals(650, TrailSpeechPacing.durationMs(characters = 10, requestRate = 100))
    assertEquals(1f, TrailSpeechPacing.forwardedRate(100))
  }

  @Test
  fun `a faster rate shortens the phrase and a slower one stretches it`() {
    assertEquals(325, TrailSpeechPacing.durationMs(characters = 10, requestRate = 200))
    assertEquals(1300, TrailSpeechPacing.durationMs(characters = 10, requestRate = 50))
    assertEquals(2f, TrailSpeechPacing.forwardedRate(200))
    assertEquals(0.5f, TrailSpeechPacing.forwardedRate(50))
  }

  @Test
  fun `a request without a rate speaks at the normal rate`() {
    assertEquals(100, TrailSpeechPacing.effectiveRate(0))
    assertEquals(100, TrailSpeechPacing.effectiveRate(-5))
    assertEquals(650, TrailSpeechPacing.durationMs(characters = 10, requestRate = 0))
  }

  @Test
  fun `an out of range rate is clamped to TalkBack's slider`() {
    assertEquals(10, TrailSpeechPacing.effectiveRate(1))
    assertEquals(600, TrailSpeechPacing.effectiveRate(10_000))
    assertEquals(6f, TrailSpeechPacing.forwardedRate(10_000))
  }

  @Test
  fun `the queue keeps its floor and ceiling at any rate`() {
    assertEquals(100, TrailSpeechPacing.durationMs(characters = 1, requestRate = 600))
    assertEquals(8_000, TrailSpeechPacing.durationMs(characters = 400, requestRate = 10))
    assertEquals(100, TrailSpeechPacing.durationMs(characters = 0, requestRate = 100))
  }
}
