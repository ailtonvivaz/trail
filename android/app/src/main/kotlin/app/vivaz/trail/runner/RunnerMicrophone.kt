package app.vivaz.trail.runner

import android.app.UiAutomation
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** What the app's microphone is doing now. [recordings] counts the recordings since the set. */
internal data class RunnerMicrophoneState(val active: Boolean, val recording: Boolean, val recordings: Int)

/** What the microphone of one app is doing after a set or clear. */
internal data class RunnerMicrophoneResult(
  /** True while the app's recordings read what the Runner plays. */
  val active: Boolean,
  /** Why it is not active: [REASON_APP_NOT_FOUND] or [REASON_ROUTING_REFUSED]. */
  val reason: String? = null,
) {
  companion object {
    const val REASON_APP_NOT_FOUND = "app_not_found"
    const val REASON_ROUTING_REFUSED = "routing_refused"
  }
}

/**
 * Makes the Runner the microphone of one app. A loop-back audio policy (MODIFY_AUDIO_ROUTING, which
 * the shell holds; the Runner adopts it through its UiAutomation only to register) sends what the
 * app records from the usual capture sources to a track the Runner writes, instead of the device's
 * input. A rule on the app's uid leaves every other app on the real input.
 *
 * The Runner writes silence until the app starts recording, then the prepared audio from its start
 * at the playback rate: once (then silence) or in a loop. Each recording starts the audio again,
 * as on a simulator. Recording starts and stops are reported through [onRecordingChange]. The audio
 * is headerless mono signed 16-bit PCM at 48 kHz: [set] gives its length and [append] its bytes in
 * order, so playback starts with the first chunk; no length plays silence. Audio content is never
 * logged.
 */
internal class RunnerMicrophone(
  private val context: Context,
  private val automation: UiAutomation,
) {
  private class Session(
    val uid: Int,
    val policy: Any,
    val track: AudioTrack,
    val writer: Thread,
    val callback: AudioManager.AudioRecordingCallback,
  )

  private val audio = context.getSystemService(AudioManager::class.java)
  private val callbacks: Handler by lazy { Handler(HandlerThread("TrailRunnerMicrophone").apply { start() }.looper) }
  private var session: Session? = null
  @Volatile private var pcm = ByteArray(0)
  /** Bytes of [pcm] received so far; the writer never plays past them. */
  @Volatile private var received = 0
  @Volatile private var loop = false
  /** Bumped on each recording start; the writer restarts the audio when it changes. */
  @Volatile private var generation = 0
  @Volatile private var recording = false
  @Volatile private var recordings = 0
  /** Called on a recording start or stop of the app, and when a clear ends a recording. */
  @Volatile var onRecordingChange: (() -> Unit)? = null

  @Synchronized
  fun state(): RunnerMicrophoneState = RunnerMicrophoneState(session != null, recording, recordings)

  /** Replaces the app and audio of an earlier set. */
  @Synchronized
  fun set(packageName: String, audioBytes: Int, loop: Boolean): RunnerMicrophoneResult {
    val uid = try {
      context.packageManager.getPackageUid(packageName, 0)
    } catch (error: Exception) {
      Log.d(LOG_TAG, "Package uid unavailable", error)
      return RunnerMicrophoneResult(false, RunnerMicrophoneResult.REASON_APP_NOT_FOUND)
    }
    received = 0
    pcm = ByteArray(audioBytes)
    this.loop = loop
    generation += 1
    if (session?.uid == uid) return RunnerMicrophoneResult(active = true)
    clear()
    recordings = 0
    val started = start(uid) ?: return RunnerMicrophoneResult(false, RunnerMicrophoneResult.REASON_ROUTING_REFUSED)
    session = started
    return RunnerMicrophoneResult(active = true)
  }

  /** The next chunk of the audio of the last [set]; false when it does not continue it. */
  @Synchronized
  fun append(offset: Int, chunk: ByteArray): Boolean {
    val buffer = pcm
    if (offset != received || offset + chunk.size > buffer.size) return false
    System.arraycopy(chunk, 0, buffer, offset, chunk.size)
    received = offset + chunk.size
    return true
  }

  /** Idempotent: gives the app its real input back. */
  @Synchronized
  fun clear(): RunnerMicrophoneResult {
    val active = session ?: return RunnerMicrophoneResult(active = false)
    session = null
    audio.unregisterAudioRecordingCallback(active.callback)
    active.writer.interrupt()
    try {
      active.track.stop()
      active.track.release()
    } catch (error: IllegalStateException) {
      Log.d(LOG_TAG, "Microphone track already released", error)
    }
    try {
      AudioManager::class.java.getMethod("unregisterAudioPolicy", policyClass()).invoke(audio, active.policy)
    } catch (error: ReflectiveOperationException) {
      Log.d(LOG_TAG, "Could not unregister the microphone policy", error)
    }
    if (recording) {
      recording = false
      onRecordingChange?.invoke()
    }
    return RunnerMicrophoneResult(active = false)
  }

  private fun start(uid: Int): Session? {
    // The policy needs a Looper for its callbacks; registering on the Runner's own thread keeps them
    // off the request socket.
    val result = arrayOfNulls<Any>(1)
    val done = CountDownLatch(1)
    callbacks.post {
      result[0] = try {
        register(uid)
      } catch (error: Exception) {
        Log.d(LOG_TAG, "Microphone policy registration failed", error)
        null
      }
      done.countDown()
    }
    if (!done.await(REGISTER_TIMEOUT_SECONDS, TimeUnit.SECONDS)) return null
    val (policy, mix) = result[0] as? Pair<*, *> ?: return null
    // The policy checks the routing permission again when it creates its track: keep it adopted.
    val track = try {
      adoptRouting {
        policyClass().getMethod("createAudioTrackSource", mixClass()).invoke(policy, mix) as? AudioTrack
      }
    } catch (error: ReflectiveOperationException) {
      Log.d(LOG_TAG, "Microphone track unavailable", error)
      null
    }
    if (track == null) {
      unregister(policy!!)
      return null
    }
    try {
      track.play()
    } catch (error: IllegalStateException) {
      Log.d(LOG_TAG, "Microphone track did not start", error)
      track.release()
      unregister(policy!!)
      return null
    }
    val callback = recordingCallback(uid)
    adoptRouting { audio.registerAudioRecordingCallback(callback, callbacks) }
    val writer = Thread({ write(track) }, "TrailRunnerMicrophoneWriter").apply { start() }
    return Session(uid, policy!!, track, writer, callback)
  }

  private fun register(uid: Int): Pair<Any, Any>? {
    val ruleClass = Class.forName("android.media.audiopolicy.AudioMixingRule")
    val ruleBuilder = Class.forName("android.media.audiopolicy.AudioMixingRule\$Builder")
    val mixBuilder = Class.forName("android.media.audiopolicy.AudioMix\$Builder")
    val policyBuilder = Class.forName("android.media.audiopolicy.AudioPolicy\$Builder")
    val rules = ruleBuilder.getConstructor().newInstance()
    val addRule = ruleBuilder.getMethod("addMixRule", Int::class.javaPrimitiveType, Any::class.java)
    val setCapturePreset = AudioAttributes.Builder::class.java.getMethod("setCapturePreset", Int::class.javaPrimitiveType)
    val presetRule = ruleClass.getField("RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET").getInt(null)
    for (source in CAPTURE_SOURCES) {
      val attributes = AudioAttributes.Builder()
      setCapturePreset.invoke(attributes, source)
      addRule.invoke(rules, presetRule, attributes.build())
    }
    addRule.invoke(rules, ruleClass.getField("RULE_MATCH_UID").getInt(null), uid)
    val rule = ruleBuilder.getMethod("build").invoke(rules)
    val mixes = mixBuilder.getConstructor(ruleClass).newInstance(rule)
    mixBuilder.getMethod("setFormat", AudioFormat::class.java).invoke(mixes, FORMAT)
    mixBuilder.getMethod("setRouteFlags", Int::class.javaPrimitiveType)
      .invoke(mixes, mixClass().getField("ROUTE_FLAG_LOOP_BACK").getInt(null))
    val mix = mixBuilder.getMethod("build").invoke(mixes)
    val builder = policyBuilder.getConstructor(Context::class.java).newInstance(context)
    policyBuilder.getMethod("addMix", mixClass()).invoke(builder, mix)
    val policy = policyBuilder.getMethod("build").invoke(builder)
    val status = adoptRouting {
      AudioManager::class.java.getMethod("registerAudioPolicy", policyClass()).invoke(audio, policy) as Int
    }
    if (status != 0) {
      Log.d(LOG_TAG, "registerAudioPolicy returned $status")
      return null
    }
    return Pair(policy, mix)
  }

  private fun unregister(policy: Any) {
    try {
      AudioManager::class.java.getMethod("unregisterAudioPolicy", policyClass()).invoke(audio, policy)
    } catch (error: ReflectiveOperationException) {
      Log.d(LOG_TAG, "Could not unregister the microphone policy", error)
    }
  }

  private fun recordingCallback(uid: Int) = object : AudioManager.AudioRecordingCallback() {
    override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
      val now = configs.any { clientUid(it) == uid }
      if (now == recording) return
      recording = now
      if (now) {
        generation += 1
        recordings += 1
      }
      onRecordingChange?.invoke()
    }
  }

  private fun clientUid(config: AudioRecordingConfiguration): Int = try {
    AudioRecordingConfiguration::class.java.getMethod("getClientUid").invoke(config) as Int
  } catch (error: ReflectiveOperationException) {
    Log.d(LOG_TAG, "Recording client uid unavailable", error)
    -1
  }

  /** Runs on its own thread; [AudioTrack.write] blocks at the playback rate. */
  private fun write(track: AudioTrack) {
    val silence = ByteArray(CHUNK_BYTES)
    var played = generation
    var position = 0
    try {
      while (!Thread.currentThread().isInterrupted) {
        if (generation != played) {
          played = generation
          position = 0
        }
        val audioBytes = pcm
        val available = minOf(received, audioBytes.size)
        val complete = available == audioBytes.size
        if (recording && loop && complete && audioBytes.isNotEmpty() && position >= audioBytes.size) position = 0
        val written = if (recording && position < available) {
          val count = minOf(CHUNK_BYTES, available - position)
          track.write(audioBytes, position, count).also { if (it > 0) position += it }
        } else {
          track.write(silence, 0, silence.size)
        }
        if (written < 0) {
          Log.d(LOG_TAG, "Microphone track write failed: $written")
          return
        }
      }
    } catch (error: IllegalStateException) {
      Log.d(LOG_TAG, "Microphone track closed", error)
    }
  }

  private fun <T> adoptRouting(operation: () -> T): T {
    automation.adoptShellPermissionIdentity(MODIFY_AUDIO_ROUTING)
    try {
      return operation()
    } finally {
      automation.dropShellPermissionIdentity()
    }
  }

  private fun policyClass(): Class<*> = Class.forName("android.media.audiopolicy.AudioPolicy")
  private fun mixClass(): Class<*> = Class.forName("android.media.audiopolicy.AudioMix")

  companion object {
    private const val LOG_TAG = "TrailRunnerMicrophone"
    private const val MODIFY_AUDIO_ROUTING = "android.permission.MODIFY_AUDIO_ROUTING"
    private const val REGISTER_TIMEOUT_SECONDS = 10L
    /** 20 ms of 48 kHz mono 16-bit. */
    private const val CHUNK_BYTES = 1_920
    /** Ten minutes of audio. */
    const val MAXIMUM_AUDIO_BYTES = 48_000 * 2 * 600
    private val CAPTURE_SOURCES = intArrayOf(
      MediaRecorder.AudioSource.MIC,
      MediaRecorder.AudioSource.VOICE_COMMUNICATION,
      MediaRecorder.AudioSource.VOICE_RECOGNITION,
      MediaRecorder.AudioSource.CAMCORDER,
      MediaRecorder.AudioSource.UNPROCESSED,
      MediaRecorder.AudioSource.DEFAULT,
    )
    private val FORMAT: AudioFormat = AudioFormat.Builder()
      .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
      .setSampleRate(48_000)
      .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
      .build()
  }
}
