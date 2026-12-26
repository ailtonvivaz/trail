package app.vivaz.trail.runner

import android.media.AudioAttributes
import android.media.AudioFormat
import android.os.Bundle
import android.speech.tts.SynthesisCallback
import android.speech.tts.SynthesisRequest
import android.speech.tts.TextToSpeech
import android.speech.tts.TextToSpeechService
import android.speech.tts.UtteranceProgressListener
import android.util.Log

/**
 * TalkBack sends each phrase to this engine while Trail drives the reader. The device's own
 * voice plays it. Its progress callbacks pace TalkBack's queue and settle the journal entry.
 * Without a voice, or with one that fails, the phrase lasts as long as it would take to say.
 * Keep the synthesis channel healthy even then: TalkBack switches engines after three
 * synthesis failures.
 */
class TrailSpeechService : TextToSpeechService() {
  @Volatile private var stopped = false
  @Volatile private var voice: TextToSpeech? = null
  @Volatile private var voiceReady = false
  @Volatile private var current: TrailSpeechPlayback? = null

  private val progress = object : UtteranceProgressListener() {
    override fun onStart(utteranceId: String?) {
      current?.started(utteranceId)
    }

    override fun onDone(utteranceId: String?) {
      current?.finish(utteranceId, interrupted = false)
    }

    @Deprecated("Required by UtteranceProgressListener")
    override fun onError(utteranceId: String?) {
      current?.failed(utteranceId)
    }

    override fun onError(utteranceId: String?, errorCode: Int) {
      Log.d(TAG, "device voice failed code=$errorCode")
      current?.failed(utteranceId)
    }

    override fun onStop(utteranceId: String?, interrupted: Boolean) {
      current?.finish(utteranceId, interrupted = true)
    }
  }

  override fun onCreate() {
    super.onCreate()
    val engine = DeviceVoice.engine(packageManager)
    if (engine != null) {
      voice = TextToSpeech(this, { status -> voiceReady = status == TextToSpeech.SUCCESS }, engine).also {
        it.setOnUtteranceProgressListener(progress)
      }
    } else {
      Log.d(TAG, "no device voice engine to forward speech to")
    }
  }

  override fun onDestroy() {
    voiceReady = false
    onStop()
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
    current?.let { it.finish(it.id, interrupted = true) }
    stopVoice()
  }

  private fun stopVoice() {
    try {
      voice?.stop()
    } catch (error: RuntimeException) {
      Log.d(TAG, "device voice stop failed", error)
    }
  }

  private fun forward(request: SynthesisRequest, text: String, playback: TrailSpeechPlayback): Boolean {
    val engine = voice ?: return false
    if (!voiceReady || stopped || text.isBlank()) return false
    return try {
      val params = Bundle()
      val key = TextToSpeech.Engine.KEY_PARAM_VOLUME
      request.params?.getFloat(key, Float.NaN)?.let(TrailSpeechPacing::forwardedVolume)?.let {
        params.putFloat(key, it)
      }
      engine.setAudioAttributes(SPEECH_ATTRIBUTES)
      engine.setSpeechRate(TrailSpeechPacing.forwardedRate(request.speechRate))
      !stopped && engine.speak(text, TextToSpeech.QUEUE_FLUSH, params, playback.id) == TextToSpeech.SUCCESS
    } catch (error: RuntimeException) {
      Log.d(TAG, "device voice speak failed", error)
      false
    }
  }

  override fun onSynthesizeText(request: SynthesisRequest, callback: SynthesisCallback) {
    stopped = false
    val text = request.charSequenceText?.toString().orEmpty()
    val group = request.params?.getString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID)
    val playback = TrailSpeechPlayback(RunnerScreenReaderJournal.recordUtterance(text, group))
    current = playback
    var forwarded = false
    try {
      if (callback.start(SAMPLE_RATE, AudioFormat.ENCODING_PCM_16BIT, 1) != TextToSpeech.SUCCESS) return
      forwarded = forward(request, text, playback)
      var limit = if (forwarded) TrailSpeechPacing.watchdogMs(text.length, request.speechRate)
      else TrailSpeechPacing.durationMs(text.length, request.speechRate)
      if (!forwarded && !stopped) playback.started(playback.id)
      // TalkBack consumes a silent synthesis stream while the real voice is playing.
      val chunk = ByteArray(minOf(SAMPLE_RATE / 1000 * CHUNK_MS * 2, callback.maxBufferSize))
      var started = System.nanoTime()
      var elapsedMs = 0L
      while (!stopped && !playback.finished && elapsedMs < limit) {
        if (forwarded && playback.voiceUnavailable) {
          forwarded = false
          limit = TrailSpeechPacing.durationMs(text.length, request.speechRate)
          started = System.nanoTime()
          playback.started(playback.id)
        }
        if (callback.audioAvailable(chunk, 0, chunk.size) != TextToSpeech.SUCCESS) break
        Thread.sleep(CHUNK_MS.toLong())
        elapsedMs = (System.nanoTime() - started) / 1_000_000
      }
      if (forwarded && !playback.finished && elapsedMs >= limit) {
        Log.d(TAG, "device voice timed out mark=${playback.mark}")
      } else if (TrailSpeechPacing.pacedStreamCompleted(forwarded, stopped, elapsedMs, limit)) {
        playback.finish(playback.id, interrupted = false)
      }
    } catch (error: Exception) {
      Log.d(TAG, "speech pacing ended early", error)
    } finally {
      if (!playback.finished || stopped) {
        playback.finish(playback.id, interrupted = true)
        if (forwarded) stopVoice()
      }
      current = null
      if (!stopped) {
        try {
          callback.done()
        } catch (error: RuntimeException) {
          Log.d(TAG, "speech callback closed", error)
        }
      }
    }
  }

  private companion object {
    const val TAG = "TrailSpeechService"
    const val SAMPLE_RATE = 16000
    const val CHUNK_MS = 20
    val SPEECH_ATTRIBUTES: AudioAttributes = AudioAttributes.Builder()
      .setUsage(AudioAttributes.USAGE_ASSISTANCE_ACCESSIBILITY)
      .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
      .build()
  }
}
