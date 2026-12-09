package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Test

class TrailSpeechPacingTest {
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
