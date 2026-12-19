package app.vivaz.trail.runner

import android.os.SystemClock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerScreenReaderJournalTest {
  private fun entry(mark: Long) =
    RunnerScreenReaderJournal.json(mark - 1, "test").getJSONArray("entries").getJSONObject(0)

  @Test
  fun `an utterance said to its end carries when the voice stopped`() {
    val before = SystemClock.elapsedRealtime()
    val mark = RunnerScreenReaderJournal.recordUtterance("Save, button", "talkback_1")
    assertFalse(entry(mark).has("startTimeMs"))
    RunnerScreenReaderJournal.markStarted(mark)
    assertFalse(entry(mark).has("endTimeMs"))
    RunnerScreenReaderJournal.markCompleted(mark)
    val batch = RunnerScreenReaderJournal.json(mark - 1, "test")
    val json = batch.getJSONArray("entries").getJSONObject(0)
    assertEquals(false, json.getBoolean("interrupted"))
    assertTrue(json.getLong("timeMs") >= before)
    assertTrue(json.getLong("startTimeMs") >= json.getLong("timeMs"))
    assertTrue(json.getLong("endTimeMs") >= json.getLong("startTimeMs"))
    assertTrue(batch.getLong("elapsedRealtimeMs") >= json.getLong("endTimeMs"))
    assertTrue(batch.getLong("elapsedRealtimeMs") <= SystemClock.elapsedRealtime())
  }

  @Test
  fun `an utterance cut short keeps the time it was cut, not a later completion`() {
    val mark = RunnerScreenReaderJournal.recordUtterance("Settings", "talkback_2")
    RunnerScreenReaderJournal.markStarted(mark)
    RunnerScreenReaderJournal.markInterrupted(mark)
    val cutAt = entry(mark).getLong("endTimeMs")
    RunnerScreenReaderJournal.markCompleted(mark)
    val json = entry(mark)
    assertEquals(true, json.getBoolean("interrupted"))
    assertEquals(cutAt, json.getLong("endTimeMs"))
  }

  @Test
  fun `stale voice callbacks cannot settle the next playback or revive a dropped phrase`() {
    val first = TrailSpeechPlayback(RunnerScreenReaderJournal.recordUtterance("One", "talkback_1"))
    val second = TrailSpeechPlayback(RunnerScreenReaderJournal.recordUtterance("Two", "talkback_2"))
    first.finish(first.id, interrupted = true)
    first.started(first.id)
    second.started(first.id)
    second.finish(first.id, interrupted = false)
    assertTrue(first.finished)
    assertFalse(entry(first.mark).has("startTimeMs"))
    assertFalse(entry(first.mark).has("endTimeMs"))
    assertTrue(entry(first.mark).getBoolean("interrupted"))
    assertFalse(second.finished)
    assertFalse(entry(second.mark).has("startTimeMs"))
    second.started(second.id)
    second.finish(second.id, interrupted = false)
    second.finish(second.id, interrupted = true)
    assertTrue(second.finished)
    assertTrue(entry(second.mark).has("startTimeMs"))
    assertTrue(entry(second.mark).has("endTimeMs"))
    assertFalse(entry(second.mark).getBoolean("interrupted"))
  }

  @Test
  fun `a phrase settling signals its new state without adding a second phrase`() {
    val complete = RunnerScreenReaderJournal.recordUtterance("First", "talkback_1")
    val cut = RunnerScreenReaderJournal.recordUtterance("Second", "talkback_2")
    val signals = mutableListOf<Long>()
    RunnerScreenReaderJournal.setListener {
      signals.add(RunnerScreenReaderJournal.json(null, "test").getLong("next"))
    }
    try {
      RunnerScreenReaderJournal.markCompleted(complete)
      RunnerScreenReaderJournal.markInterrupted(cut)
      RunnerScreenReaderJournal.markCompleted(cut)
      RunnerScreenReaderJournal.markInterrupted(cut)
      assertEquals(listOf(cut, cut), signals)
    } finally {
      RunnerScreenReaderJournal.setListener(null)
    }
  }
}
