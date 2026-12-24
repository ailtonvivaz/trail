package app.vivaz.trail.runner

import android.content.Context
import android.content.pm.PackageManager
import android.os.Bundle
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import java.io.File
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** The engines that speak with the device's own voice, never Trail's [TrailSpeechService]. */
internal object DeviceVoice {
  private val ENGINES = listOf("com.samsung.SMT", "com.google.android.tts", "com.svox.pico")

  /** The first one installed, or null. */
  fun engine(packages: PackageManager): String? = ENGINES.firstOrNull { engine ->
    try {
      packages.getPackageInfo(engine, 0)
      true
    } catch (_: PackageManager.NameNotFoundException) {
      false
    }
  }
}

/** What to speak: [voice] is an installed voice's name, [language] a BCP 47 tag. */
internal data class RunnerSpeechRequest(val text: String, val voice: String?, val language: String?)

/** Where a speech is: still speaking, a WAV file's bytes, or why there is none. */
internal sealed interface RunnerSpeechState {
  data object Pending : RunnerSpeechState
  class Done(val wav: ByteArray) : RunnerSpeechState
  data class Failed(val reason: String) : RunnerSpeechState

  companion object {
    const val REASON_NO_VOICE = "no_voice"
    const val REASON_VOICE_UNAVAILABLE = "voice_unavailable"
    const val REASON_LANGUAGE_UNAVAILABLE = "language_unavailable"
    const val REASON_SPEECH_FAILED = "speech_failed"
    /** A later speech took its place. */
    const val REASON_REPLACED = "replaced"
  }
}

/** The last speech asked for. An earlier one neither answers nor delivers its audio. */
internal class RunnerSpeechSlot {
  private var id = 0
  private var state: RunnerSpeechState = RunnerSpeechState.Failed(RunnerSpeechState.REASON_REPLACED)

  @Synchronized
  fun begin(): Int {
    id += 1
    state = RunnerSpeechState.Pending
    return id
  }

  @Synchronized
  fun finish(id: Int, state: RunnerSpeechState) {
    if (id == this.id) this.state = state
  }

  /** The state of speech [id]. A finished one is handed over once, so its audio is not kept. */
  @Synchronized
  fun take(id: Int): RunnerSpeechState {
    val replaced = RunnerSpeechState.Failed(RunnerSpeechState.REASON_REPLACED)
    if (id != this.id) return replaced
    return state.also { if (it != RunnerSpeechState.Pending) state = replaced }
  }
}

/**
 * Speaks text with the device's own voice into a file, heard by nobody, for the host to play as the
 * device's microphone. It runs on its own thread: the host asks for the result, so a slow voice never
 * holds the connection. The text is never logged.
 */
internal class RunnerSpeech(private val context: Context) {
  private val slot = RunnerSpeechSlot()

  fun start(request: RunnerSpeechRequest): Int {
    val id = slot.begin()
    Thread({
      val state = try {
        speak(id, request)
      } catch (error: Exception) {
        Log.d(LOG_TAG, "Speech failed", error)
        RunnerSpeechState.Failed(RunnerSpeechState.REASON_SPEECH_FAILED)
      }
      slot.finish(id, state)
    }, "TrailRunnerSpeech").start()
    return id
  }

  fun take(id: Int): RunnerSpeechState = slot.take(id)

  private fun speak(id: Int, request: RunnerSpeechRequest): RunnerSpeechState {
    val engine = DeviceVoice.engine(context.packageManager)
      ?: return RunnerSpeechState.Failed(RunnerSpeechState.REASON_NO_VOICE)
    val ready = CountDownLatch(1)
    var status = TextToSpeech.ERROR
    val speech = TextToSpeech(context, {
      status = it
      ready.countDown()
    }, engine)
    val file = File(context.cacheDir, "speech-$id.wav")
    try {
      if (!ready.await(START_SECONDS, TimeUnit.SECONDS) || status != TextToSpeech.SUCCESS) {
        Log.d(LOG_TAG, "The device's voice did not start: $status")
        return RunnerSpeechState.Failed(RunnerSpeechState.REASON_NO_VOICE)
      }
      choose(speech, request)?.let { return RunnerSpeechState.Failed(it) }
      if (!write(speech, request.text, file)) {
        return RunnerSpeechState.Failed(RunnerSpeechState.REASON_SPEECH_FAILED)
      }
      if (file.length() !in 1..MAXIMUM_WAV_BYTES) {
        Log.d(LOG_TAG, "Speech of ${file.length()} bytes is out of range")
        return RunnerSpeechState.Failed(RunnerSpeechState.REASON_SPEECH_FAILED)
      }
      return RunnerSpeechState.Done(file.readBytes())
    } finally {
      speech.shutdown()
      if (file.exists() && !file.delete()) Log.d(LOG_TAG, "Could not delete a speech file")
    }
  }

  /** Selects the voice or language; why it could not, or null. */
  private fun choose(speech: TextToSpeech, request: RunnerSpeechRequest): String? {
    if (request.voice != null) {
      val voice = speech.voices.orEmpty().firstOrNull { it.name.equals(request.voice, ignoreCase = true) }
      if (voice == null || speech.setVoice(voice) != TextToSpeech.SUCCESS) {
        return RunnerSpeechState.REASON_VOICE_UNAVAILABLE
      }
    } else if (request.language != null) {
      val available = speech.setLanguage(Locale.forLanguageTag(request.language))
      if (available < TextToSpeech.LANG_AVAILABLE) return RunnerSpeechState.REASON_LANGUAGE_UNAVAILABLE
    }
    return null
  }

  private fun write(speech: TextToSpeech, text: String, file: File): Boolean {
    val finished = CountDownLatch(1)
    var succeeded = false
    val finish = { success: Boolean ->
      succeeded = success
      finished.countDown()
    }
    speech.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
      override fun onStart(utteranceId: String?) = Unit

      override fun onDone(utteranceId: String?) = finish(true)

      @Deprecated("Required by UtteranceProgressListener")
      override fun onError(utteranceId: String?) = finish(false)

      override fun onError(utteranceId: String?, errorCode: Int) {
        Log.d(LOG_TAG, "The device's voice failed code=$errorCode")
        finish(false)
      }

      override fun onStop(utteranceId: String?, interrupted: Boolean) = finish(false)
    })
    if (speech.synthesizeToFile(text, Bundle(), file, file.name) != TextToSpeech.SUCCESS) return false
    if (!finished.await(SPEAK_SECONDS, TimeUnit.SECONDS)) {
      Log.d(LOG_TAG, "The device's voice did not finish")
      return false
    }
    return succeeded
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerSpeech"
    private const val START_SECONDS = 15L
    private const val SPEAK_SECONDS = 30L
    /** In base64 it stays under the tool response limit. */
    const val MAXIMUM_WAV_BYTES = 6_000_000L
    const val MAXIMUM_TEXT_BYTES = 16_384
    const val MAXIMUM_NAME_BYTES = 255
  }
}
