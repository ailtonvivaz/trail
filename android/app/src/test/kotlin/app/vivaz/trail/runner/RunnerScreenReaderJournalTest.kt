package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerScreenReaderJournalTest {
  private fun entry(mark: Long) =
    RunnerScreenReaderJournal.json(mark - 1, "test").getJSONArray("entries").getJSONObject(0)

  @Test
  fun `an utterance said to its end carries when the voice stopped`() {
    val before = System.currentTimeMillis()
    val mark = RunnerScreenReaderJournal.recordUtterance("Save, button", "talkback_1")
    assertFalse(entry(mark).has("endTimeMs"))
    RunnerScreenReaderJournal.markCompleted(mark)
    val json = entry(mark)
    assertEquals(false, json.getBoolean("interrupted"))
    assertTrue(json.getLong("endTimeMs") >= before)
    assertTrue(json.getLong("endTimeMs") >= json.getLong("timeMs"))
  }

  @Test
  fun `an utterance cut short keeps the time it was cut, not a later completion`() {
    val mark = RunnerScreenReaderJournal.recordUtterance("Settings", "talkback_2")
    RunnerScreenReaderJournal.markInterrupted(mark)
    val cutAt = entry(mark).getLong("endTimeMs")
    RunnerScreenReaderJournal.markCompleted(mark)
    val json = entry(mark)
    assertEquals(true, json.getBoolean("interrupted"))
    assertEquals(cutAt, json.getLong("endTimeMs"))
  }
}
