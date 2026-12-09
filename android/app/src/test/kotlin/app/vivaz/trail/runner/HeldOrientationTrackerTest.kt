package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HeldOrientationTrackerTest {
  private val ms = 1_000_000L

  @Test
  fun firstStableReadingIsWhereTheDeviceIsNotATurn() {
    val tracker = HeldOrientationTracker()
    assertFalse(tracker.observe("portrait", 0))
    assertFalse(tracker.observe("portrait", 300 * ms))
    assertEquals("portrait", tracker.held)
  }

  @Test
  fun aTurnThatHoldsIsReportedOnce() {
    val tracker = HeldOrientationTracker()
    tracker.observe("portrait", 0)
    tracker.observe("portrait", 300 * ms)
    assertFalse(tracker.observe("landscapeLeft", 400 * ms))
    assertTrue(tracker.observe("landscapeLeft", 650 * ms))
    assertFalse(tracker.observe("landscapeLeft", 900 * ms))
    assertEquals("landscapeLeft", tracker.held)
  }

  @Test
  fun aFlickerShorterThanTheHoldIsNotATurn() {
    val tracker = HeldOrientationTracker()
    tracker.observe("portrait", 0)
    tracker.observe("portrait", 300 * ms)
    tracker.observe("landscapeLeft", 400 * ms)
    assertFalse(tracker.observe("portrait", 500 * ms))
    assertFalse(tracker.observe("landscapeLeft", 600 * ms))
    assertEquals("portrait", tracker.held)
  }

  @Test
  fun lyingFlatKeepsTheLastHeldOrientation() {
    val tracker = HeldOrientationTracker()
    tracker.observe("landscapeRight", 0)
    tracker.observe("landscapeRight", 300 * ms)
    assertFalse(tracker.observe("faceUp", 400 * ms))
    assertFalse(tracker.observe("faceUp", 900 * ms))
    assertEquals("landscapeRight", tracker.held)
  }

  @Test
  fun flatSinceTheStartHoldsNothing() {
    val tracker = HeldOrientationTracker()
    assertFalse(tracker.observe("faceUp", 0))
    assertFalse(tracker.observe("faceUp", 900 * ms))
    assertNull(tracker.held)
  }
}
