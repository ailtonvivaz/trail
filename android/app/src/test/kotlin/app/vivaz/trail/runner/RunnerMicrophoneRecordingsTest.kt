package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Test

class RunnerMicrophoneRecordingsTest {
  @Test
  fun replacingAudioDoesNotReplayCompletedRecordings() {
    val recordings = RunnerMicrophoneRecordings()
    repeat(2) {
      recordings.update(true)
      recordings.update(false)
    }
    assertEquals(RunnerMicrophoneState(true, false, 2), recordings.state())

    recordings.replaceAudio()
    assertEquals(RunnerMicrophoneState(true, false, 0), recordings.state())
    recordings.update(true)
    assertEquals(RunnerMicrophoneState(true, true, 1), recordings.state())
  }

  @Test
  fun replacementDuringCaptureCountsOnlyTheCurrentRecording() {
    val recordings = RunnerMicrophoneRecordings()
    recordings.update(true)
    recordings.update(false)
    recordings.update(true)

    recordings.replaceAudio()
    recordings.update(true)
    assertEquals(RunnerMicrophoneState(true, true, 1), recordings.state())
    recordings.update(false)
    assertEquals(RunnerMicrophoneState(true, false, 1), recordings.state())
  }
}
