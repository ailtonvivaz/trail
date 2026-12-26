package app.vivaz.trail.runner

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

/** What the device's microphone is doing now. [recordings] counts the recordings since the set. */
internal data class RunnerMicrophoneState(val active: Boolean, val recording: Boolean, val recordings: Int)

/** One policy can serve several selections. Only the current capture spans a change of audio. */
internal class RunnerMicrophoneRecordings {
  @Volatile private var current = RunnerMicrophoneState(true, false, 0)

  fun state(): RunnerMicrophoneState = current

  /** A used, idle loopback can still contain samples from the last capture. Reopen it
   * before selecting new audio. A recording in progress must keep its route. */
  @Synchronized
  fun reuseForReplacement(): Boolean {
    if (!current.recording && current.recordings > 0) return false
    current = current.copy(recordings = if (current.recording) 1 else 0)
    return true
  }

  @Synchronized
  fun update(recording: Boolean): Boolean {
    if (current.recording == recording) return false
    current = RunnerMicrophoneState(true, recording, current.recordings + if (recording) 1 else 0)
    return true
  }
}

/** What the device's microphone is doing after a set or clear. */
internal data class RunnerMicrophoneResult(
  /** True while the device's recordings read what the Runner plays. */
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
 * Makes the Runner the device's microphone, as a simulator's input is: a loop-back audio policy
 * (MODIFY_AUDIO_ROUTING, which the shell holds; the Runner adopts it through its UiAutomation) sends
 * what any process records from the usual capture sources to a track the Runner writes, instead of
 * the device's input. Whoever reads the microphone gets it: the app, or a speech recognition service
 * recording for it.
 *
 * The Runner writes silence until something starts recording, then the prepared audio from its start
 * at the playback rate: once (then silence) or in a loop. Each recording starts the audio again,
 * as on a simulator. Recording starts and stops are reported through [onRecordingChange]. The audio
 * is headerless mono signed 16-bit PCM at 48 kHz: [set] gives its length and [append] its bytes in
 * order, so playback starts with the first chunk; no length plays silence. A live set instead takes
 * audio as it arrives ([stream]) and plays it while something records, silence when none is
 * queued; the queue keeps only the latest [LIVE_BACKLOG_BYTES]. Audio content is never logged.
 */
internal class RunnerMicrophone(
  private val context: Context,
  private val permissions: RunnerShellPermissions,
) {
  private class Session(
    val policy: Any,
    val track: AudioTrack,
    val writer: Thread,
    val callback: AudioManager.AudioRecordingCallback,
    val recordings: RunnerMicrophoneRecordings,
  )

  private val audio = context.getSystemService(AudioManager::class.java)
  private val callbacks: Handler by lazy { Handler(HandlerThread("TrailRunnerMicrophone").apply { start() }.looper) }
  private var session: Session? = null
  @Volatile private var pcm = ByteArray(0)
  /** Bytes of [pcm] received so far; the writer never plays past them. */
  @Volatile private var received = 0
  @Volatile private var loop = false
  @Volatile private var live = false
  /** Live audio waiting for the writer; guarded by itself. */
  private val queue = ArrayDeque<ByteArray>()
  private var queuedBytes = 0
  /** Bumped on each recording start; the writer restarts the audio when it changes. */
  @Volatile private var generation = 0
  /** Called when recording starts or stops on the device, and when a clear ends a recording. */
  @Volatile var onRecordingChange: (() -> Unit)? = null

  @Synchronized
  fun state(): RunnerMicrophoneState = session?.recordings?.state() ?: RunnerMicrophoneState(false, false, 0)

  /** Replaces the audio of an earlier set. [packageName] is the app being tested; it must exist. */
  @Synchronized
  fun set(packageName: String, audioBytes: Int, loop: Boolean, live: Boolean = false): RunnerMicrophoneResult {
    try {
      context.packageManager.getPackageUid(packageName, 0)
    } catch (error: Exception) {
      Log.d(LOG_TAG, "Package uid unavailable", error)
      return RunnerMicrophoneResult(false, RunnerMicrophoneResult.REASON_APP_NOT_FOUND)
    }
    if (session?.recordings?.reuseForReplacement() == false) clear()
    received = 0
    pcm = ByteArray(audioBytes)
    this.loop = loop
    this.live = live
    dropLive()
    generation += 1
    if (session != null) return RunnerMicrophoneResult(active = true)
    // A route change can make AudioTrack recreate its tagged output during any write.
    session = try {
      permissions.startRouting(::start)
    } catch (error: SecurityException) {
      Log.d(LOG_TAG, "Microphone routing refused", error)
      null
    } ?: return RunnerMicrophoneResult(false, RunnerMicrophoneResult.REASON_ROUTING_REFUSED)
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

  /** Live audio for a live set; false without one. Old audio is dropped to keep the delay short. */
  fun stream(chunk: ByteArray): Boolean {
    if (!live || session == null) return false
    synchronized(queue) {
      queue.addLast(chunk)
      queuedBytes += chunk.size
      while (queuedBytes > LIVE_BACKLOG_BYTES && queue.size > 1) queuedBytes -= queue.removeFirst().size
    }
    return true
  }

  /** Up to [count] bytes of queued live audio, or null when none is queued. */
  private fun takeLive(count: Int): ByteArray? = synchronized(queue) {
    val first = queue.removeFirstOrNull() ?: return null
    if (first.size > count) {
      queue.addFirst(first.copyOfRange(count, first.size))
      queuedBytes -= count
      first.copyOfRange(0, count)
    } else {
      queuedBytes -= first.size
      first
    }
  }

  private fun dropLive() = synchronized(queue) {
    queue.clear()
    queuedBytes = 0
  }

  /** Idempotent: gives the device its real input back. */
  @Synchronized
  fun clear(): RunnerMicrophoneResult {
    val active = session ?: return RunnerMicrophoneResult(active = false)
    session = null
    try {
      audio.unregisterAudioRecordingCallback(active.callback)
      if (active.writer !== Thread.currentThread()) active.writer.interrupt()
      try {
        active.track.stop()
      } catch (error: IllegalStateException) {
        Log.d(LOG_TAG, "Microphone track already stopped", error)
      }
      active.track.release()
      unregister(active.policy)
    } finally {
      permissions.stopRouting()
    }
    if (active.recordings.state().recording) onRecordingChange?.invoke()
    return RunnerMicrophoneResult(active = false)
  }

  private fun start(): Session? {
    // The policy needs a Looper for its callbacks; registering on the Runner's own thread keeps them
    // off the request socket.
    val result = arrayOfNulls<Any>(1)
    val done = CountDownLatch(1)
    callbacks.post {
      result[0] = try {
        register()
      } catch (error: Exception) {
        Log.d(LOG_TAG, "Microphone policy registration failed", error)
        null
      }
      done.countDown()
    }
    if (!done.await(REGISTER_TIMEOUT_SECONDS, TimeUnit.SECONDS)) return null
    val (policy, mix) = result[0] as? Pair<*, *> ?: return null
    val track = try {
      policyClass().getMethod("createAudioTrackSource", mixClass()).invoke(policy, mix) as? AudioTrack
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
    val recordings = RunnerMicrophoneRecordings()
    val callback = recordingCallback(recordings)
    try {
      audio.registerAudioRecordingCallback(callback, callbacks)
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Microphone recording callback unavailable", error)
      track.release()
      unregister(policy!!)
      return null
    }
    val writer = Thread({ write(track, recordings) }, "TrailRunnerMicrophoneWriter").apply { start() }
    return Session(policy!!, track, writer, callback, recordings)
  }

  private fun register(): Pair<Any, Any>? {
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
    val rule = ruleBuilder.getMethod("build").invoke(rules)
    val mixes = mixBuilder.getConstructor(ruleClass).newInstance(rule)
    mixBuilder.getMethod("setFormat", AudioFormat::class.java).invoke(mixes, FORMAT)
    mixBuilder.getMethod("setRouteFlags", Int::class.javaPrimitiveType)
      .invoke(mixes, mixClass().getField("ROUTE_FLAG_LOOP_BACK").getInt(null))
    val mix = mixBuilder.getMethod("build").invoke(mixes)
    val builder = policyBuilder.getConstructor(Context::class.java).newInstance(context)
    policyBuilder.getMethod("addMix", mixClass()).invoke(builder, mix)
    val policy = policyBuilder.getMethod("build").invoke(builder)
    val status = AudioManager::class.java.getMethod("registerAudioPolicy", policyClass()).invoke(audio, policy) as Int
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

  private fun recordingCallback(recordings: RunnerMicrophoneRecordings) = object : AudioManager.AudioRecordingCallback() {
    override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
      val now = configs.isNotEmpty()
      if (!recordings.update(now)) return
      if (now) generation += 1
      onRecordingChange?.invoke()
    }
  }

  /** Runs on its own thread; [AudioTrack.write] blocks at the playback rate. */
  private fun write(track: AudioTrack, recordings: RunnerMicrophoneRecordings) {
    val silence = ByteArray(CHUNK_BYTES)
    var played = generation
    var position = 0
    try {
      while (!Thread.currentThread().isInterrupted) {
        val recording = recordings.state().recording
        if (generation != played) {
          played = generation
          position = 0
        }
        if (live) {
          // Audio captured while nothing records is stale by the time a recording starts.
          val chunk = if (recording) takeLive(CHUNK_BYTES) else null.also { dropLive() }
          val written = if (chunk != null) track.write(chunk, 0, chunk.size) else track.write(silence, 0, silence.size)
          if (written < 0) {
            Log.d(LOG_TAG, "Microphone track write failed: $written")
            return
          }
          continue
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
    } finally {
      // A failed writer must not leave an active policy or a routing grant behind.
      synchronized(this) {
        if (session?.track === track) clear()
      }
    }
  }

  private fun policyClass(): Class<*> = Class.forName("android.media.audiopolicy.AudioPolicy")
  private fun mixClass(): Class<*> = Class.forName("android.media.audiopolicy.AudioMix")

  companion object {
    private const val LOG_TAG = "TrailRunnerMicrophone"
    private const val REGISTER_TIMEOUT_SECONDS = 10L
    /** 20 ms of 48 kHz mono 16-bit. */
    private const val CHUNK_BYTES = 1_920
    /** 300 ms of live audio: older audio is dropped rather than delaying what the device hears. */
    private const val LIVE_BACKLOG_BYTES = 48_000 * 2 * 3 / 10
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
