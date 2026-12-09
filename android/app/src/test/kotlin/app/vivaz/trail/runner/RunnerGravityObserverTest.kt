package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Test

class RunnerGravityObserverTest {
  @Test
  fun `classifies the emulator's held orientations by the dominant axis`() {
    // The emulator's resting reading is slightly tilted toward the user.
    assertEquals("portrait", classifyGravity(0f, 9.77631f, 0.812349f))
    assertEquals("landscapeLeft", classifyGravity(9.81f, 0f, 0f))
    assertEquals("landscapeRight", classifyGravity(-9.81f, 0f, 0f))
    assertEquals("portraitUpsideDown", classifyGravity(0f, -9.81f, 0f))
    assertEquals("faceUp", classifyGravity(0f, 0f, 9.81f))
    assertEquals("faceDown", classifyGravity(0.5f, 0.5f, -9.81f))
  }
}
