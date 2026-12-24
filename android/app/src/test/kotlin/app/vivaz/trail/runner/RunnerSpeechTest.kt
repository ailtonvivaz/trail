package app.vivaz.trail.runner

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class RunnerSpeechTest {
  private val replaced = RunnerSpeechState.Failed(RunnerSpeechState.REASON_REPLACED)

  @Test
  fun aFinishedSpeechIsHandedOverOnce() {
    val slot = RunnerSpeechSlot()
    val id = slot.begin()
    assertEquals(RunnerSpeechState.Pending, slot.take(id))
    val done = RunnerSpeechState.Done(byteArrayOf(1))
    slot.finish(id, done)
    assertSame(done, slot.take(id))
    assertEquals(replaced, slot.take(id))
  }

  @Test
  fun aLaterSpeechReplacesTheEarlierOne() {
    val slot = RunnerSpeechSlot()
    val first = slot.begin()
    val second = slot.begin()
    slot.finish(first, RunnerSpeechState.Done(byteArrayOf(1)))
    assertEquals(replaced, slot.take(first))
    assertEquals(RunnerSpeechState.Pending, slot.take(second))
  }

  private fun message(payload: JSONObject) = IncomingRunnerMessage.decode(
    JSONObject().put("version", RunnerProtocol.versionJson()).put("type", RunnerProtocol.SPEECH_START)
      .put("requestID", "speech").put("payload", payload).toString().toByteArray(Charsets.UTF_8),
  )

  @Test
  fun `speech request is strict about the text, voice and language`() {
    assertEquals(
      RunnerSpeechRequest("Good morning", null, "en-US"),
      message(JSONObject().put("text", "Good morning").put("language", "en-US")).speechStartRequest(),
    )
    listOf(
      JSONObject(),
      JSONObject().put("text", " "),
      JSONObject().put("text", "a".repeat(RunnerSpeech.MAXIMUM_TEXT_BYTES + 1)),
      JSONObject().put("text", "Hi").put("voice", ""),
      JSONObject().put("text", "Hi").put("path", "/x"),
    ).forEach { payload ->
      assertThrows(RunnerProtocolException::class.java) { message(payload).speechStartRequest() }
    }
  }
}
