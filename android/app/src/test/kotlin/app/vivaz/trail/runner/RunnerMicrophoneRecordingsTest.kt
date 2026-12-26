package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerMicrophoneRecordingsTest {
  @Test
  fun replacementBeforeAnyRecordingCanKeepTheRoute() {
    val recordings = RunnerMicrophoneRecordings()
    assertTrue(recordings.reuseForReplacement())
    assertEquals(RunnerMicrophoneState(true, false, 0), recordings.state())
  }

  @Test
  fun replacementAfterCaptureRequiresAFreshLoopback() {
    val recordings = RunnerMicrophoneRecordings()
    repeat(2) {
      recordings.update(true)
      recordings.update(false)
    }
    assertEquals(RunnerMicrophoneState(true, false, 2), recordings.state())

    assertFalse(recordings.reuseForReplacement())
    assertEquals(RunnerMicrophoneState(true, false, 2), recordings.state())
  }

  @Test
  fun replacementDuringCaptureCountsOnlyTheCurrentRecording() {
    val recordings = RunnerMicrophoneRecordings()
    recordings.update(true)
    recordings.update(false)
    recordings.update(true)

    assertTrue(recordings.reuseForReplacement())
    recordings.update(true)
    assertEquals(RunnerMicrophoneState(true, true, 1), recordings.state())
    recordings.update(false)
    assertEquals(RunnerMicrophoneState(true, false, 1), recordings.state())
    assertFalse(recordings.reuseForReplacement())
  }
}
