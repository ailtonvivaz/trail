package app.vivaz.trail.runner

import android.media.AudioFormat
import android.speech.tts.SynthesisCallback
import android.speech.tts.SynthesisRequest
import android.speech.tts.TextToSpeech
import android.speech.tts.TextToSpeechService
import android.util.Log

/**
 * The speech engine Trail sets while it drives the screen reader (D3): TalkBack hands it every
 * phrase whole, so Trail reads the speech as text ([RunnerScreenReaderJournal]). The phrase is
 * also spoken by the device's own engine, so a person still hears it, and the queue is paced
 * like a voice (~65 ms a character at the normal rate) so TalkBack's cuts are real. Both follow
 * the speech rate TalkBack sends with the request ([TrailSpeechPacing]).
 *
 * It must never fail a request: after three failures TalkBack switches engines by itself.
 */
class TrailSpeechService : TextToSpeechService() {
  @Volatile private var stopped = false
  private var voice: TextToSpeech? = null
  @Volatile private var voiceReady = false

  override fun onCreate() {
    super.onCreate()
    val engine = FORWARD_ENGINES.firstOrNull { engine ->
      try {
        packageManager.getPackageInfo(engine, 0)
        true
      } catch (_: Exception) {
        false
      }
    }
    if (engine != null) {
      voice = TextToSpeech(this, { status -> voiceReady = status == TextToSpeech.SUCCESS }, engine)
    } else {
      Log.d(TAG, "no device voice engine to forward speech to")
    }
  }

  override fun onDestroy() {
    voice?.shutdown()
    voice = null
    super.onDestroy()
  }

  override fun onIsLanguageAvailable(lang: String?, country: String?, variant: String?): Int =
    TextToSpeech.LANG_COUNTRY_AVAILABLE

  override fun onGetLanguage(): Array<String> = arrayOf("eng", "USA", "")

  override fun onLoadLanguage(lang: String?, country: String?, variant: String?): Int =
    TextToSpeech.LANG_COUNTRY_AVAILABLE

  override fun onStop() {
    stopped = true
    try {
      voice?.stop()
    } catch (error: RuntimeException) {
      Log.d(TAG, "device voice stop failed", error)
    }
  }

  override fun onSynthesizeText(request: SynthesisRequest, callback: SynthesisCallback) {
    stopped = false
    val text = request.charSequenceText?.toString().orEmpty()
    // TalkBack sends every fragment of one piece of feedback with its id (`talkback_<n>`).
    val group = request.params?.getString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID)
    val mark = RunnerScreenReaderJournal.recordUtterance(text, group)
    val rate = request.speechRate
    Log.d(TAG, "speech mark=$mark group=$group length=${text.length} rate=$rate")
    if (voiceReady) {
      try {
        voice?.setSpeechRate(TrailSpeechPacing.forwardedRate(rate))
        voice?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "trail-$mark")
      } catch (error: RuntimeException) {
        Log.d(TAG, "device voice speak failed", error)
      }
    }
    try {
      callback.start(SAMPLE_RATE, AudioFormat.ENCODING_PCM_16BIT, 1)
      val totalMs = TrailSpeechPacing.durationMs(text.length, rate)
      val chunkMs = 20
      val chunk = ByteArray(SAMPLE_RATE / 1000 * chunkMs * 2)
      var playedMs = 0
      val started = System.nanoTime()
      while (playedMs < totalMs) {
        if (stopped) {
          RunnerScreenReaderJournal.markInterrupted(mark)
          return
        }
        callback.audioAvailable(chunk, 0, minOf(chunk.size, callback.maxBufferSize))
        playedMs += chunkMs
        val ahead = playedMs - (System.nanoTime() - started) / 1_000_000
        if (ahead > 0) Thread.sleep(ahead)
      }
      callback.done()
      RunnerScreenReaderJournal.markCompleted(mark)
    } catch (error: Exception) {
      // Never fail the request: TalkBack drops an engine after three failures.
      Log.d(TAG, "speech pacing ended early", error)
      try {
        callback.done()
      } catch (_: Exception) {
      }
    }
  }

  private companion object {
    const val TAG = "TrailSpeechService"
    const val SAMPLE_RATE = 16000
    // The device's own voice, in order: Samsung's (a Galaxy's default, heard with Samsung's
    // TalkBack), Google's, then AOSP Pico.
    val FORWARD_ENGINES = listOf("com.samsung.SMT", "com.google.android.tts", "com.svox.pico")
  }
}
