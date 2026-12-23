package app.vivaz.trail.runner

import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject

internal object RunnerProtocol {
  const val PRODUCT = "app.vivaz.trail.runner"
  const val PLATFORM = "android-emulator"
  const val MAJOR = 0
  const val MINOR = 2
  const val MAXIMUM_CONTROL_BYTES = 1_048_576
  const val MAXIMUM_PERCEPTION_BYTES = 8_388_608
  const val MAXIMUM_TOOL_BYTES = 8_388_608
  const val MAXIMUM_IDENTITY_FIELD_BYTES = 512
  const val MAXIMUM_REQUEST_ID_BYTES = 128
  const val MAXIMUM_GESTURE_ID_BYTES = 256
  const val MAXIMUM_APPLICATION_ID_BYTES = 255
  const val MAXIMUM_PLATFORM_ROLE_BYTES = 255
  const val MAXIMUM_PERCEPTION_NODES = 10_000
  const val MAXIMUM_PERCEPTION_TEXT_BYTES_PER_FIELD = 16_384
  const val MAXIMUM_PERCEPTION_TEXT_BYTES = 2_097_152
  const val MAXIMUM_ACCESSIBILITY_NODES = 3_000
  const val MAXIMUM_ACCESSIBILITY_DEPTH = 60
  const val MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD = 16_384
  const val MAXIMUM_ACCESSIBILITY_TEXT_BYTES = 2_097_152
  const val MAXIMUM_CLIPBOARD_TEXT_BYTES = 4 * 1_024 * 1_024
  const val MAXIMUM_SELECTOR_BYTES = 16_384
  const val MAXIMUM_INPUT_TEXT_BYTES = 16_384
  const val MAXIMUM_DURATION_MILLISECONDS = 10_000L
  const val MINIMUM_SECRET_BYTES = 32

  const val HANDSHAKE = "runner.handshake"
  const val ACCEPTED = "runner.accepted"
  /** Domain separator of the host's proof in [ACCEPTED]; never reused for another HMAC. */
  const val ACCEPTED_PROOF_DOMAIN = "trail.android-runner.accepted.v1"
  /** Random bytes of the per-connection challenge in the handshake. */
  const val CHALLENGE_BYTES = 32
  const val PING = "runner.ping"
  const val PONG = "runner.pong"
  const val SHUTDOWN = "runner.shutdown"
  const val CLOSING = "runner.closing"
  const val SCREEN_GET = "runner.screen.get"
  const val SCREEN = "runner.screen"
  const val PERCEPTION_SNAPSHOT = "runner.perception.snapshot"
  const val PERCEPTION_SNAPSHOT_RESULT = "runner.perception.snapshot-result"
  const val ACTION_PERFORM = "runner.action.perform"
  const val ACTION_PERFORMED = "runner.action.performed"
  const val POINTER_PERFORM = "runner.pointer.perform"
  const val POINTER_PERFORMED = "runner.pointer.performed"
  const val ACCESSIBILITY_TREE = "runner.accessibility.tree"
  const val ACCESSIBILITY_TREE_RESULT = "runner.accessibility.tree-result"
  const val ACCESSIBILITY_HIT_TEST = "runner.accessibility.hit-test"
  const val ACCESSIBILITY_HIT_TEST_RESULT = "runner.accessibility.hit-test-result"
  const val SCREEN_READER_EVENTS = "runner.screen-reader.events"
  const val SCREEN_READER_EVENTS_RESULT = "runner.screen-reader.events-result"
  const val SCREEN_READER_FOCUS = "runner.screen-reader.focus"
  const val SCREEN_READER_FOCUS_RESULT = "runner.screen-reader.focus-result"
  const val CLIPBOARD_SUPPORT = "runner.clipboard.support"
  const val CLIPBOARD_SUPPORT_RESULT = "runner.clipboard.support-result"
  const val CLIPBOARD_READ = "runner.clipboard.read"
  const val CLIPBOARD_READ_RESULT = "runner.clipboard.read-result"
  const val CLIPBOARD_WRITE = "runner.clipboard.write"
  const val CLIPBOARD_WRITE_RESULT = "runner.clipboard.write-result"
  /** System locale list, read and written through the shell bridge. */
  const val REGIONAL_LOCALES_READ = "runner.regional.locales.read"
  const val REGIONAL_LOCALES_READ_RESULT = "runner.regional.locales.read-result"
  const val REGIONAL_LOCALES_WRITE = "runner.regional.locales.write"
  const val REGIONAL_LOCALES_WRITE_RESULT = "runner.regional.locales.write-result"

  /** Languages and time zones the device itself offers in Settings. */
  const val REGIONAL_SUPPORTED_READ = "runner.regional.supported.read"
  const val REGIONAL_SUPPORTED_READ_RESULT = "runner.regional.supported.read-result"
  /** Play Services fused provider in mock mode at a place, fed by the Runner. */
  const val LOCATION_FUSED_MOCK_SET = "runner.location.fused-mock.set"
  const val LOCATION_FUSED_MOCK_SET_RESULT = "runner.location.fused-mock.set-result"
  const val LOCATION_FUSED_MOCK_CLEAR = "runner.location.fused-mock.clear"
  const val LOCATION_FUSED_MOCK_CLEAR_RESULT = "runner.location.fused-mock.clear-result"
  /** The Runner becomes the device's microphone (loop-back audio policy). */
  const val MICROPHONE_SET = "runner.microphone.set"
  const val MICROPHONE_SET_RESULT = "runner.microphone.set-result"
  /** The next chunk of the audio of the last [MICROPHONE_SET]. */
  const val MICROPHONE_AUDIO = "runner.microphone.audio"
  const val MICROPHONE_AUDIO_RESULT = "runner.microphone.audio-result"
  /** Live audio for a live [MICROPHONE_SET], played as it arrives. */
  const val MICROPHONE_STREAM = "runner.microphone.stream"
  const val MICROPHONE_STREAM_RESULT = "runner.microphone.stream-result"
  const val MICROPHONE_CLEAR = "runner.microphone.clear"
  const val MICROPHONE_CLEAR_RESULT = "runner.microphone.clear-result"
  /** What the device's microphone is doing: active, recording and the number of recordings so far. */
  const val MICROPHONE_STATE = "runner.microphone.state"
  const val MICROPHONE_STATE_RESULT = "runner.microphone.state-result"
  /** Asks the Runner to push [MICROPHONE_CHANGED] from now on. */
  const val MICROPHONE_SUBSCRIBE = "runner.microphone.subscribe"
  const val MICROPHONE_SUBSCRIBED = "runner.microphone.subscribed"
  /** Unsolicited (no requestID): the app started or stopped recording. Carries no value. */
  const val MICROPHONE_CHANGED = "runner.microphone.changed"
  /** Speaks text with the device's own voice into audio nobody hears; [SPEECH_READ] brings it. */
  const val SPEECH_START = "runner.speech.start"
  const val SPEECH_STARTED = "runner.speech.started"
  const val SPEECH_READ = "runner.speech.read"
  const val SPEECH_READ_RESULT = "runner.speech.read-result"
  /** Asks the Runner to push [UI_CHANGED] from now on. */
  const val UI_SUBSCRIBE = "runner.ui.subscribe"
  const val UI_SUBSCRIBED = "runner.ui.subscribed"
  /** Unsolicited (no requestID): what is on screen may have changed. Carries no content. */
  const val UI_CHANGED = "runner.ui.changed"
  /** Asks the Runner to push [PERMISSIONS_CHANGED] from now on. */
  const val PERMISSIONS_SUBSCRIBE = "runner.permissions.subscribe"
  const val PERMISSIONS_SUBSCRIBED = "runner.permissions.subscribed"
  /** Unsolicited (no requestID): a runtime permission of some app changed (coalesced per 100 ms). */
  const val PERMISSIONS_CHANGED = "runner.permissions.changed"
  /** Asks the Runner to push [PACKAGES_CHANGED] from now on. */
  const val PACKAGES_SUBSCRIBE = "runner.packages.subscribe"
  const val PACKAGES_SUBSCRIBED = "runner.packages.subscribed"
  /** Unsolicited (no requestID): an application was installed, updated or removed. */
  const val PACKAGES_CHANGED = "runner.packages.changed"
  /** Asks the Runner to push [REGIONAL_CHANGED] from now on. */
  const val REGIONAL_SUBSCRIBE = "runner.regional.subscribe"
  const val REGIONAL_SUBSCRIBED = "runner.regional.subscribed"
  /** Unsolicited (no requestID): language, region, time zone or time changed. Carries no value. */
  const val REGIONAL_CHANGED = "runner.regional.changed"
  /** Asks the Runner to push [SETTINGS_CHANGED] from now on. */
  const val SETTINGS_SUBSCRIBE = "runner.settings.subscribe"
  const val SETTINGS_SUBSCRIBED = "runner.settings.subscribed"
  /** Unsolicited (no requestID): an accessibility, display or screen reader setting changed. Carries no value. */
  const val SETTINGS_CHANGED = "runner.settings.changed"
  /** Asks the Runner to push [HINGE_CHANGED] from now on. */
  const val HINGE_SUBSCRIBE = "runner.hinge.subscribe"
  const val HINGE_SUBSCRIBED = "runner.hinge.subscribed"
  /** Unsolicited (no requestID): the hinge sensor moved by at least one degree. Carries no value. */
  const val HINGE_CHANGED = "runner.hinge.changed"
  /** Asks the Runner to push [LOCATION_CHANGED] from now on. */
  const val LOCATION_SUBSCRIBE = "runner.location.subscribe"
  const val LOCATION_SUBSCRIBED = "runner.location.subscribed"
  /** Unsolicited (no requestID): the GPS fix moved or the provider turned on or off. Carries no value. */
  const val LOCATION_CHANGED = "runner.location.changed"
  /** Asks the Runner to push [SCREEN_READER_CHANGED] from now on. */
  const val SCREEN_READER_SUBSCRIBE = "runner.screen-reader.subscribe"
  const val SCREEN_READER_SUBSCRIBED = "runner.screen-reader.subscribed"
  /** Unsolicited (no requestID): the screen reader journal has a new entry or focus. Carries no value. */
  const val SCREEN_READER_CHANGED = "runner.screen-reader.changed"
  const val ERROR = "runner.error"

  fun versionJson(): JSONObject = JSONObject()
    .put("major", MAJOR)
    .put("minor", MINOR)
}

internal data class RunnerMicrophoneSetRequest(
  val packageName: String,
  /** Length of the audio the chunks bring; 0 for silence. */
  val audioBytes: Int,
  val loop: Boolean,
  /** The audio arrives live through runner.microphone.stream; audioBytes is 0 and loop false. */
  val live: Boolean,
)

internal data class RunnerElementTargetPayload(
  val accessibilityIdentifier: String?,
  val label: String?,
  val title: String?,
  val text: String?,
  val role: String?,
  val ordinal: Int?,
) {
  fun json(): JSONObject = JSONObject().apply {
    putOptional("accessibilityIdentifier", accessibilityIdentifier)
    putOptional("label", label)
    putOptional("title", title)
    putOptional("text", text)
    putOptional("role", role)
    putOptional("ordinal", ordinal)
  }
}

internal data class RunnerNormalizedPointPayload(
  val x: Double,
  val y: Double,
) {
  init {
    require(x.isFinite() && y.isFinite() && x in 0.0..1.0 && y in 0.0..1.0) {
      "normalized points must be finite and inside 0...1"
    }
  }

  fun json(): JSONObject = JSONObject().put("x", x).put("y", y)
}

internal data class RunnerActionRequestPayload(
  val actionID: String,
  val scope: String,
  val kind: String,
  val applicationID: String?,
  val target: RunnerElementTargetPayload?,
  val point: RunnerNormalizedPointPayload?,
  val endPoint: RunnerNormalizedPointPayload?,
  val durationMilliseconds: Long?,
  val holdDurationMilliseconds: Long?,
  val key: String?,
  val text: String?,
)

internal data class RunnerActionResolutionPayload(
  val method: String,
  val target: RunnerElementTargetPayload? = null,
  val point: RunnerNormalizedPointPayload? = null,
  val endPoint: RunnerNormalizedPointPayload? = null,
  val frameInScreenPoints: RunnerScreenRectPayload? = null,
  val geometry: RunnerScreenGeometryPayload? = null,
) {
  fun json(): JSONObject = JSONObject().apply {
    put("method", method)
    putOptional("target", target?.json())
    putOptional("point", point?.json())
    putOptional("endPoint", endPoint?.json())
    putOptional("frameInScreenPoints", frameInScreenPoints?.json())
    putOptional("geometry", geometry?.json())
  }
}

internal data class RunnerActionPerformedPayload(
  val actionID: String,
  val scope: String,
  val kind: String,
  val resolution: RunnerActionResolutionPayload?,
  val resolutionNanoseconds: Long,
  val dispatchNanoseconds: Long,
  val touches: List<RunnerPerformedTouchPayload> = emptyList(),
) {
  init {
    require(resolutionNanoseconds >= 0) { "resolution timing must not be negative" }
    require(dispatchNanoseconds >= 0) { "dispatch timing must not be negative" }
  }
}

internal data class RunnerPerformedTouchPointPayload(
  val point: RunnerNormalizedPointPayload,
  val milliseconds: Long,
) {
  fun json(): JSONObject = JSONObject()
    .put("x", point.x)
    .put("y", point.y)
    .put("ms", milliseconds)
}

/** A finger the Runner put on the screen, normalized; see the host's `PerformedTouch`. */
internal data class RunnerPerformedTouchPayload(
  val kind: String,
  val points: List<RunnerPerformedTouchPointPayload>,
  val durationMilliseconds: Long,
  val startMilliseconds: Long,
) {
  fun json(): JSONObject = JSONObject()
    .put("kind", kind)
    .put("points", JSONArray().apply { points.forEach { put(it.json()) } })
    .put("durationMilliseconds", durationMilliseconds)
    .put("startMilliseconds", startMilliseconds)
}

internal enum class RunnerPointerPhase(val wireValue: String) {
  BEGAN("began"),
  MOVED("moved"),
  ENDED("ended"),
  CANCELLED("cancelled"),
  ;

  companion object {
    fun decode(value: String): RunnerPointerPhase = entries.firstOrNull { it.wireValue == value }
      ?: throw RunnerProtocolException("pointer phase is unsupported")
  }
}

internal data class RunnerPointerRequestPayload(
  val gestureID: String,
  val sequence: Long,
  val phase: RunnerPointerPhase,
  val point: RunnerNormalizedPointPayload,
)

internal data class RunnerPointerPerformedPayload(
  val gestureID: String,
  val sequence: Long,
  val phase: RunnerPointerPhase,
)

internal data class RunnerHandshakeClaims(
  val buildIdentity: String,
  val artifactGeneration: String,
  val daemonBootID: String,
  val deviceID: String,
  val bootIdentity: String,
  val sessionID: String,
  val generationOrdinal: Long,
  val runnerInstanceID: String,
  val nonce: String,
  /** Fresh per accepted connection (base64): the host must answer it in `runner.accepted`. */
  val runnerChallenge: String,
) {
  fun json(): JSONObject = JSONObject()
    .put("product", RunnerProtocol.PRODUCT)
    .put("platform", RunnerProtocol.PLATFORM)
    .put("protocolVersion", RunnerProtocol.versionJson())
    .put("buildIdentity", buildIdentity)
    .put("artifactGeneration", artifactGeneration)
    .put("daemonBootID", daemonBootID)
    .put("deviceID", deviceID)
    .put("bootIdentity", bootIdentity)
    .put("sessionID", sessionID)
    .put("generationOrdinal", generationOrdinal)
    .put("runnerInstanceID", runnerInstanceID)
    .put("nonce", nonce)
    .put("runnerChallenge", runnerChallenge)

  fun canonicalBytes(): ByteArray = CanonicalJson.encode(json()).toByteArray(Charsets.UTF_8)
}

internal object RunnerMessages {
  fun handshake(
    configuration: RunnerConfiguration,
    runnerInstanceID: String,
    runnerChallenge: String,
  ): JSONObject {
    val claims = RunnerHandshakeClaims(
      buildIdentity = configuration.buildIdentity,
      artifactGeneration = configuration.artifactGeneration,
      daemonBootID = configuration.daemonBootID,
      deviceID = configuration.deviceID,
      bootIdentity = configuration.bootIdentity,
      sessionID = configuration.sessionID,
      generationOrdinal = configuration.generationOrdinal,
      runnerInstanceID = runnerInstanceID,
      nonce = configuration.nonce,
      runnerChallenge = runnerChallenge,
    )
    val authentication = hmacSHA256(configuration.secret, claims.canonicalBytes())
    return envelope(
      type = RunnerProtocol.HANDSHAKE,
      payload = JSONObject()
        .put("claims", claims.json())
        .put("authentication", authentication),
    )
  }

  fun pong(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.PONG,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun uiSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.UI_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun uiChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.UI_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun permissionsSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.PERMISSIONS_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun permissionsChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.PERMISSIONS_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun packagesSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.PACKAGES_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun packagesChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.PACKAGES_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun regionalSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.REGIONAL_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun regionalChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.REGIONAL_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun settingsSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.SETTINGS_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun settingsChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.SETTINGS_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun hingeSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.HINGE_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun hingeChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.HINGE_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun locationSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.LOCATION_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun locationChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.LOCATION_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun screenReaderSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.SCREEN_READER_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun screenReaderChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.SCREEN_READER_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun closing(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.CLOSING,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun screen(
    requestID: String,
    runnerInstanceID: String,
    geometry: RunnerScreenGeometryPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.SCREEN,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("geometry", geometry.json()),
  )

  fun perceptionSnapshotResult(
    requestID: String,
    runnerInstanceID: String,
    snapshot: RunnerPerceptionSnapshotPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.PERCEPTION_SNAPSHOT_RESULT,
    requestID = requestID,
    payload = snapshot.json(runnerInstanceID),
  )

  fun actionPerformed(
    requestID: String,
    runnerInstanceID: String,
    performed: RunnerActionPerformedPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.ACTION_PERFORMED,
    requestID = requestID,
    payload = JSONObject().apply {
      put("runnerInstanceID", runnerInstanceID)
      put("actionID", performed.actionID)
      put("scope", performed.scope)
      put("kind", performed.kind)
      putOptional("resolution", performed.resolution?.json())
      put("resolutionNanoseconds", performed.resolutionNanoseconds)
      put("dispatchNanoseconds", performed.dispatchNanoseconds)
      put("touches", JSONArray().apply { performed.touches.forEach { put(it.json()) } })
    },
  )

  fun pointerPerformed(
    requestID: String,
    runnerInstanceID: String,
    performed: RunnerPointerPerformedPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.POINTER_PERFORMED,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("gestureID", performed.gestureID)
      .put("sequence", performed.sequence)
      .put("phase", performed.phase.wireValue),
  )

  fun accessibilityTreeResult(
    requestID: String,
    runnerInstanceID: String,
    tree: RunnerAccessibilityTreePayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.ACCESSIBILITY_TREE_RESULT,
    requestID = requestID,
    payload = tree.json(runnerInstanceID),
  )

  fun accessibilityHitTestResult(
    requestID: String,
    runnerInstanceID: String,
    hitTest: RunnerAccessibilityHitTestPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.ACCESSIBILITY_HIT_TEST_RESULT,
    requestID = requestID,
    payload = hitTest.json(runnerInstanceID),
  )

  fun screenReaderEventsResult(
    requestID: String,
    runnerInstanceID: String,
    since: Long?,
  ): JSONObject = envelope(
    type = RunnerProtocol.SCREEN_READER_EVENTS_RESULT,
    requestID = requestID,
    payload = RunnerScreenReaderJournal.json(since, runnerInstanceID),
  )

  fun screenReaderFocusResult(
    requestID: String,
    runnerInstanceID: String,
    focused: Boolean,
  ): JSONObject = envelope(
    type = RunnerProtocol.SCREEN_READER_FOCUS_RESULT,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("focused", focused),
  )

  fun clipboardReadResult(
    requestID: String,
    runnerInstanceID: String,
    text: String,
  ): JSONObject = envelope(
    type = RunnerProtocol.CLIPBOARD_READ_RESULT,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("textBase64", RunnerClipboardCodec.encode(text)),
  )

  fun clipboardSupportResult(
    requestID: String,
    runnerInstanceID: String,
    support: RunnerClipboardSupportPayload,
  ): JSONObject = envelope(
    type = RunnerProtocol.CLIPBOARD_SUPPORT_RESULT,
    requestID = requestID,
    payload = support.json(runnerInstanceID),
  )

  fun clipboardWriteResult(
    requestID: String,
    runnerInstanceID: String,
    byteCount: Int,
  ): JSONObject = envelope(
    type = RunnerProtocol.CLIPBOARD_WRITE_RESULT,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("byteCount", byteCount),
  )

  fun regionalLocalesReadResult(
    requestID: String,
    runnerInstanceID: String,
    languages: List<String>,
  ): JSONObject = envelope(
    type = RunnerProtocol.REGIONAL_LOCALES_READ_RESULT,
    requestID = requestID,
    payload = RunnerLocaleCodec.resultPayload(runnerInstanceID, languages),
  )

  fun regionalLocalesWriteResult(
    requestID: String,
    runnerInstanceID: String,
    languages: List<String>,
  ): JSONObject = envelope(
    type = RunnerProtocol.REGIONAL_LOCALES_WRITE_RESULT,
    requestID = requestID,
    payload = RunnerLocaleCodec.resultPayload(runnerInstanceID, languages),
  )

  fun regionalSupportedReadResult(
    requestID: String,
    runnerInstanceID: String,
    supported: RunnerRegionalSupported,
  ): JSONObject = envelope(
    type = RunnerProtocol.REGIONAL_SUPPORTED_READ_RESULT,
    requestID = requestID,
    payload = RunnerRegionalSupportCodec.resultPayload(runnerInstanceID, supported),
  )

  fun locationFusedMockResult(
    type: String,
    requestID: String,
    runnerInstanceID: String,
    result: RunnerFusedMockResult,
  ): JSONObject = envelope(
    type = type,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("active", result.active)
      .apply { result.reason?.let { put("reason", it) } },
  )

  fun microphoneResult(
    type: String,
    requestID: String,
    runnerInstanceID: String,
    result: RunnerMicrophoneResult,
  ): JSONObject = envelope(
    type = type,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("active", result.active)
      .apply { result.reason?.let { put("reason", it) } },
  )

  fun microphoneState(requestID: String, runnerInstanceID: String, state: RunnerMicrophoneState): JSONObject =
    envelope(
      type = RunnerProtocol.MICROPHONE_STATE_RESULT,
      requestID = requestID,
      payload = JSONObject()
        .put("runnerInstanceID", runnerInstanceID)
        .put("active", state.active)
        .put("recording", state.recording)
        .put("recordings", state.recordings),
    )

  fun microphoneAudioResult(
    requestID: String,
    runnerInstanceID: String,
    accepted: Boolean,
    type: String = RunnerProtocol.MICROPHONE_AUDIO_RESULT,
  ): JSONObject =
    envelope(
      type = type,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID).put("accepted", accepted),
    )

  fun speechStarted(requestID: String, runnerInstanceID: String, id: Int): JSONObject =
    envelope(
      type = RunnerProtocol.SPEECH_STARTED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID).put("id", id),
    )

  fun speechState(requestID: String, runnerInstanceID: String, state: RunnerSpeechState): JSONObject {
    val payload = JSONObject().put("runnerInstanceID", runnerInstanceID)
    when (state) {
      RunnerSpeechState.Pending -> payload.put("state", "pending")
      is RunnerSpeechState.Done ->
        payload.put("state", "done").put("wavBase64", java.util.Base64.getEncoder().encodeToString(state.wav))
      is RunnerSpeechState.Failed -> payload.put("state", "failed").put("reason", state.reason)
    }
    return envelope(type = RunnerProtocol.SPEECH_READ_RESULT, requestID = requestID, payload = payload)
  }

  fun microphoneSubscribed(requestID: String, runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.MICROPHONE_SUBSCRIBED,
      requestID = requestID,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun microphoneChanged(runnerInstanceID: String): JSONObject =
    envelope(
      type = RunnerProtocol.MICROPHONE_CHANGED,
      payload = JSONObject().put("runnerInstanceID", runnerInstanceID),
    )

  fun error(
    requestID: String,
    runnerInstanceID: String,
    error: RunnerCommandError,
  ): JSONObject = envelope(
    type = RunnerProtocol.ERROR,
    requestID = requestID,
    payload = JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("code", error.code)
      .put("message", error.message ?: error.code)
      .apply { if (error.retryable) put("retryable", true) },
  )

  private fun envelope(
    type: String,
    requestID: String? = null,
    payload: JSONObject,
  ): JSONObject = JSONObject()
    .put("version", RunnerProtocol.versionJson())
    .put("type", type)
    .apply { if (requestID != null) put("requestID", requestID) }
    .put("payload", payload)

  /**
   * `HMAC-SHA256(secret, domain || 0x00 || runnerChallenge || 0x00 || runnerInstanceID || 0x00 || nonce)`,
   * each field as its UTF-8 bytes. What the host must put in `runner.accepted` (S-1).
   */
  fun acceptedProof(
    secret: ByteArray,
    runnerChallenge: String,
    runnerInstanceID: String,
    nonce: String,
  ): ByteArray {
    val separator = byteArrayOf(0)
    val message = listOf(
      RunnerProtocol.ACCEPTED_PROOF_DOMAIN,
      runnerChallenge,
      runnerInstanceID,
      nonce,
    ).map { it.toByteArray(Charsets.UTF_8) }
      .reduce { accumulated, field -> accumulated + separator + field }
    return hmacSHA256Bytes(secret, message)
  }

  /** Constant-time check of the proof carried by `runner.accepted`; false when absent or malformed. */
  fun isValidAcceptedProof(
    message: IncomingRunnerMessage,
    secret: ByteArray,
    runnerChallenge: String,
    runnerInstanceID: String,
    nonce: String,
  ): Boolean {
    val supplied = message.payload.opt("proof") as? String ?: return false
    val decoded = try {
      Base64.getDecoder().decode(supplied)
    } catch (error: IllegalArgumentException) {
      android.util.Log.d("TrailRunnerProtocol", "The accepted proof is not valid base64.", error)
      return false
    }
    val expected = acceptedProof(secret, runnerChallenge, runnerInstanceID, nonce)
    return MessageDigest.isEqual(expected, decoded)
  }

  private fun hmacSHA256(secret: ByteArray, message: ByteArray): String =
    Base64.getEncoder().encodeToString(hmacSHA256Bytes(secret, message))

  private fun hmacSHA256Bytes(secret: ByteArray, message: ByteArray): ByteArray {
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(secret, "HmacSHA256"))
    return mac.doFinal(message)
  }
}

internal data class IncomingRunnerMessage(
  val type: String,
  val requestID: String?,
  val payload: JSONObject,
) {
  val applicationID: String?
    get() = payload.opt("applicationID") as? String

  fun actionRequest(): RunnerActionRequestPayload {
    if (type != RunnerProtocol.ACTION_PERFORM) {
      throw RunnerProtocolException("message is not an action request")
    }
    return decodeActionRequest(payload)
  }

  fun pointerRequest(): RunnerPointerRequestPayload {
    if (type != RunnerProtocol.POINTER_PERFORM) {
      throw RunnerProtocolException("message is not a pointer request")
    }
    requireOnlyKeys(
      payload,
      setOf("gestureID", "sequence", "phase", "point"),
      "pointer payload",
    )
    val gestureID = requiredString(payload, "gestureID")
    val gestureIDBytes = gestureID.toByteArray(Charsets.UTF_8).size
    if (gestureIDBytes !in 1..RunnerProtocol.MAXIMUM_GESTURE_ID_BYTES) {
      throw RunnerProtocolException("gestureID is empty or exceeds the protocol limit")
    }
    return RunnerPointerRequestPayload(
      gestureID = gestureID,
      sequence = requiredPositiveLong(payload, "sequence"),
      phase = RunnerPointerPhase.decode(requiredString(payload, "phase")),
      point = optionalObject(payload, "point")?.let(::decodePoint)
        ?: throw RunnerProtocolException("point is missing or not an object"),
    )
  }

  fun accessibilityTreeRequest(): RunnerAccessibilityLimitsPayload {
    if (type != RunnerProtocol.ACCESSIBILITY_TREE) {
      throw RunnerProtocolException("message is not an accessibility tree request")
    }
    return decodeAccessibilityLimits(payload)
  }

  fun accessibilityHitTestRequest(): RunnerAccessibilityHitTestRequestPayload {
    if (type != RunnerProtocol.ACCESSIBILITY_HIT_TEST) {
      throw RunnerProtocolException("message is not an accessibility hit-test request")
    }
    requireOnlyKeys(
      payload,
      setOf("x", "y", "maximumNodeCount", "maximumDepth"),
      "accessibility hit-test payload",
    )
    val point = try {
      RunnerNormalizedPointPayload(
        requiredDouble(payload, "x"),
        requiredDouble(payload, "y"),
      )
    } catch (error: IllegalArgumentException) {
      throw RunnerProtocolException("accessibility hit-test point is invalid", error)
    }
    val limits = decodeAccessibilityLimits(payload, additionalKeys = setOf("x", "y"))
    return RunnerAccessibilityHitTestRequestPayload(point, limits)
  }

  fun requireEmptyPayload(expectedType: String) {
    if (type != expectedType) {
      throw RunnerProtocolException("message is not a $expectedType request")
    }
    requireOnlyKeys(payload, emptySet(), "$expectedType payload")
  }

  /** The mark to read after; absent reads everything kept. */
  fun screenReaderEventsRequest(): Long? {
    if (type != RunnerProtocol.SCREEN_READER_EVENTS) {
      throw RunnerProtocolException("message is not a screen reader events request")
    }
    requireOnlyKeys(payload, setOf("since"), "screen reader events payload")
    return if (payload.has("since")) payload.getLong("since") else null
  }

  /** The normalized point where a finger would rest for the screen reader's cursor. */
  fun screenReaderFocusRequest(): RunnerNormalizedPointPayload {
    if (type != RunnerProtocol.SCREEN_READER_FOCUS) {
      throw RunnerProtocolException("message is not a screen reader focus request")
    }
    requireOnlyKeys(payload, setOf("x", "y"), "screen reader focus payload")
    return try {
      RunnerNormalizedPointPayload(requiredDouble(payload, "x"), requiredDouble(payload, "y"))
    } catch (error: IllegalArgumentException) {
      throw RunnerProtocolException("screen reader focus point is invalid", error)
    }
  }

  fun clipboardWriteRequest(): String {
    if (type != RunnerProtocol.CLIPBOARD_WRITE) {
      throw RunnerProtocolException("message is not a clipboard write request")
    }
    requireOnlyKeys(payload, setOf("textBase64"), "clipboard write payload")
    return RunnerClipboardCodec.decode(requiredString(payload, "textBase64"))
  }

  /** Latitude and longitude of a fused mock set, validated as degrees. */
  fun locationFusedMockSetRequest(): Pair<Double, Double> {
    if (type != RunnerProtocol.LOCATION_FUSED_MOCK_SET) {
      throw RunnerProtocolException("message is not a fused mock location set request")
    }
    requireOnlyKeys(payload, setOf("latitude", "longitude"), "fused mock location set payload")
    val latitude = requiredDouble(payload, "latitude")
    val longitude = requiredDouble(payload, "longitude")
    if (latitude !in -90.0..90.0 || longitude !in -180.0..180.0) {
      throw RunnerProtocolException("latitude or longitude is out of range")
    }
    return latitude to longitude
  }

  /** Package, audio length and loop flag of a microphone set. */
  fun microphoneSetRequest(): RunnerMicrophoneSetRequest {
    if (type != RunnerProtocol.MICROPHONE_SET) {
      throw RunnerProtocolException("message is not a microphone set request")
    }
    requireOnlyKeys(payload, setOf("packageName", "audioBytes", "loop", "live"), "microphone set payload")
    val packageName = requiredString(payload, "packageName")
    if (packageName.length > 255 || !PACKAGE_NAME.matches(packageName)) {
      throw RunnerProtocolException("packageName is not a package name")
    }
    val audioBytes = payload.opt("audioBytes") as? Int
      ?: throw RunnerProtocolException("audioBytes is missing or not an integer")
    if (audioBytes < 0 || audioBytes > RunnerMicrophone.MAXIMUM_AUDIO_BYTES || audioBytes % 2 != 0) {
      throw RunnerProtocolException("audioBytes is out of range")
    }
    val loop = payload.opt("loop") as? Boolean ?: throw RunnerProtocolException("loop is missing or not a boolean")
    val live = payload.opt("live") as? Boolean ?: throw RunnerProtocolException("live is missing or not a boolean")
    if (live && (audioBytes != 0 || loop)) throw RunnerProtocolException("live audio has no length and no loop")
    return RunnerMicrophoneSetRequest(packageName, audioBytes, loop, live)
  }

  /** Offset and bytes of a microphone audio chunk. */
  fun microphoneAudioRequest(): Pair<Int, ByteArray> {
    if (type != RunnerProtocol.MICROPHONE_AUDIO) {
      throw RunnerProtocolException("message is not a microphone audio request")
    }
    requireOnlyKeys(payload, setOf("offset", "audioBase64"), "microphone audio payload")
    val offset = payload.opt("offset") as? Int ?: throw RunnerProtocolException("offset is missing or not an integer")
    val chunk = try {
      java.util.Base64.getDecoder().decode(requiredString(payload, "audioBase64"))
    } catch (error: IllegalArgumentException) {
      throw RunnerProtocolException("audioBase64 is not base64")
    }
    if (offset < 0 || chunk.isEmpty() || chunk.size > MAXIMUM_MICROPHONE_CHUNK_BYTES || chunk.size % 2 != 0) {
      throw RunnerProtocolException("microphone audio chunk is out of range")
    }
    return offset to chunk
  }

  /** The text to speak, and the voice or language that speaks it. */
  fun speechStartRequest(): RunnerSpeechRequest {
    if (type != RunnerProtocol.SPEECH_START) throw RunnerProtocolException("message is not a speech start request")
    requireOnlyKeys(payload, setOf("text", "voice", "language"), "speech start payload")
    val text = requiredString(payload, "text")
    if (text.isBlank() || text.toByteArray().size > RunnerSpeech.MAXIMUM_TEXT_BYTES) {
      throw RunnerProtocolException("text is out of range")
    }
    val name = { key: String ->
      if (payload.has(key)) {
        requiredString(payload, key).also {
          if (it.isBlank() || it.toByteArray().size > RunnerSpeech.MAXIMUM_NAME_BYTES) {
            throw RunnerProtocolException("$key is out of range")
          }
        }
      } else {
        null
      }
    }
    return RunnerSpeechRequest(text, name("voice"), name("language"))
  }

  /** The speech whose audio the host wants. */
  fun speechReadRequest(): Int {
    if (type != RunnerProtocol.SPEECH_READ) throw RunnerProtocolException("message is not a speech read request")
    requireOnlyKeys(payload, setOf("id"), "speech read payload")
    return payload.opt("id") as? Int ?: throw RunnerProtocolException("id is missing or not an integer")
  }

  /** The bytes of a live microphone chunk. */
  fun microphoneStreamRequest(): ByteArray {
    if (type != RunnerProtocol.MICROPHONE_STREAM) {
      throw RunnerProtocolException("message is not a microphone stream request")
    }
    requireOnlyKeys(payload, setOf("audioBase64"), "microphone stream payload")
    val chunk = try {
      java.util.Base64.getDecoder().decode(requiredString(payload, "audioBase64"))
    } catch (error: IllegalArgumentException) {
      throw RunnerProtocolException("audioBase64 is not base64")
    }
    if (chunk.isEmpty() || chunk.size > MAXIMUM_MICROPHONE_CHUNK_BYTES || chunk.size % 2 != 0) {
      throw RunnerProtocolException("microphone stream chunk is out of range")
    }
    return chunk
  }

  fun regionalLocalesWriteRequest(): List<String> {
    if (type != RunnerProtocol.REGIONAL_LOCALES_WRITE) {
      throw RunnerProtocolException("message is not a regional locales write request")
    }
    requireOnlyKeys(payload, setOf("languages"), "regional locales write payload")
    val array = payload.optJSONArray("languages")
      ?: throw RunnerProtocolException("languages is missing or not an array")
    val languages = (0 until array.length()).map { index ->
      array.opt(index) as? String
        ?: throw RunnerProtocolException("languages[$index] is not a string")
    }
    return RunnerLocaleCodec.validate(languages)
  }

  companion object {
    private val PACKAGE_NAME = Regex("^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$")
    /** Raw bytes of one microphone chunk; base64 keeps the frame under the control limit. */
    const val MAXIMUM_MICROPHONE_CHUNK_BYTES = 524_288
    private val actionKinds = setOf(
      "tap", "doubleTap", "longPress", "swipe", "drag", "type", "fill", "pressKey", "home",
      "back", "appSwitcher",
    )
    private val inputKeys = setOf(
      "return", "deleteBackward", "tab", "escape", "space",
      "arrowUp", "arrowDown", "arrowLeft", "arrowRight",
    )
    private val perceptionRoles = setOf(
      "application", "window", "button", "text", "textField", "secureTextField", "textArea",
      "switch", "slider", "link", "image", "list", "listItem", "scrollView",
      "navigationBar", "tabBar", "tab", "searchField", "picker", "progressIndicator",
      "keyboard", "key", "menu", "menuItem", "other",
    )

    fun decode(data: ByteArray): IncomingRunnerMessage {
      val objectValue = try {
        JSONObject(data.toString(Charsets.UTF_8))
      } catch (error: RuntimeException) {
        throw RunnerProtocolException("control frame is not valid JSON", error)
      }
      val version = objectValue.optJSONObject("version")
        ?: throw RunnerProtocolException("control frame is missing version")
      if (version.optInt("major", -1) != RunnerProtocol.MAJOR ||
        version.optInt("minor", -1) != RunnerProtocol.MINOR
      ) {
        throw RunnerProtocolException("control frame has an unsupported protocol version")
      }
      val type = objectValue.optString("type", "").takeIf(String::isNotEmpty)
        ?: throw RunnerProtocolException("control frame is missing type")
      val payload = objectValue.optJSONObject("payload")
        ?: throw RunnerProtocolException("control frame is missing object payload")
      val requestID = if (objectValue.has("requestID") && !objectValue.isNull("requestID")) {
        objectValue.optString("requestID", "").also(::validateRequestID)
      } else {
        null
      }
      return IncomingRunnerMessage(type = type, requestID = requestID, payload = payload)
    }

    private fun validateRequestID(requestID: String) {
      val byteCount = requestID.toByteArray(Charsets.UTF_8).size
      if (byteCount !in 1..RunnerProtocol.MAXIMUM_REQUEST_ID_BYTES) {
        throw RunnerProtocolException("requestID is empty or exceeds the protocol limit")
      }
    }

    private fun decodeActionRequest(payload: JSONObject): RunnerActionRequestPayload {
      requireOnlyKeys(
        payload,
        setOf(
          "actionID", "scope", "kind", "applicationID", "target", "point", "endPoint",
          "durationMilliseconds", "holdDurationMilliseconds", "key", "text",
        ),
        "action payload",
      )
      val actionID = requiredString(payload, "actionID")
      val canonicalActionID = try {
        UUID.fromString(actionID).toString()
      } catch (error: IllegalArgumentException) {
        throw RunnerProtocolException("actionID is not a UUID", error)
      }
      if (canonicalActionID != actionID) {
        throw RunnerProtocolException("actionID is not a canonical lowercase UUID")
      }

      val scope = requiredString(payload, "scope")
      val kind = requiredString(payload, "kind")
      if (scope !in setOf("physical", "element") || kind !in actionKinds) {
        throw RunnerProtocolException("action scope or kind is unsupported")
      }

      val action = RunnerActionRequestPayload(
        actionID = actionID,
        scope = scope,
        kind = kind,
        applicationID = optionalString(payload, "applicationID"),
        target = optionalObject(payload, "target")?.let(::decodeTarget),
        point = optionalObject(payload, "point")?.let(::decodePoint),
        endPoint = optionalObject(payload, "endPoint")?.let(::decodePoint),
        durationMilliseconds = optionalLong(payload, "durationMilliseconds"),
        holdDurationMilliseconds = optionalLong(payload, "holdDurationMilliseconds"),
        key = optionalString(payload, "key"),
        text = optionalString(payload, "text"),
      )
      validateActionUnion(action)
      return action
    }

    private fun decodeAccessibilityLimits(
      payload: JSONObject,
      additionalKeys: Set<String> = emptySet(),
    ): RunnerAccessibilityLimitsPayload {
      requireOnlyKeys(
        payload,
        setOf("maximumNodeCount", "maximumDepth") + additionalKeys,
        "accessibility limits payload",
      )
      val maximumNodeCount = optionalInt(payload, "maximumNodeCount")
        ?: throw RunnerProtocolException("maximumNodeCount is missing or not an integer")
      val maximumDepth = optionalInt(payload, "maximumDepth")
        ?: throw RunnerProtocolException("maximumDepth is missing or not an integer")
      if (maximumNodeCount != RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES ||
        maximumDepth != RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH
      ) {
        throw RunnerProtocolException("accessibility limits do not match the Runner contract")
      }
      return RunnerAccessibilityLimitsPayload(maximumNodeCount, maximumDepth)
    }

    private fun decodeTarget(value: JSONObject): RunnerElementTargetPayload {
      requireOnlyKeys(
        value,
        setOf("accessibilityIdentifier", "label", "title", "text", "role", "ordinal"),
        "action target",
      )
      val target = RunnerElementTargetPayload(
        accessibilityIdentifier = optionalString(value, "accessibilityIdentifier"),
        label = optionalString(value, "label"),
        title = optionalString(value, "title"),
        text = optionalString(value, "text"),
        role = optionalString(value, "role"),
        ordinal = optionalInt(value, "ordinal"),
      )
      val selectors = listOf(
        target.accessibilityIdentifier,
        target.label,
        target.title,
        target.text,
      )
      if (selectors.all { it == null } && target.role == null) {
        throw RunnerProtocolException("element target has no semantic selector")
      }
      selectors.filterNotNull().forEach { selector ->
        val bytes = selector.toByteArray(Charsets.UTF_8).size
        if (bytes !in 1..RunnerProtocol.MAXIMUM_SELECTOR_BYTES || selector.any(Char::isISOControl)) {
          throw RunnerProtocolException("element selector is invalid or exceeds its limit")
        }
      }
      target.role?.let { role ->
        if (role !in perceptionRoles) {
          throw RunnerProtocolException("element role is unsupported")
        }
      }
      if (target.ordinal != null && target.ordinal < 0) {
        throw RunnerProtocolException("element target ordinal is negative")
      }
      return target
    }

    private fun decodePoint(value: JSONObject): RunnerNormalizedPointPayload {
      requireOnlyKeys(value, setOf("x", "y"), "normalized point")
      return try {
        RunnerNormalizedPointPayload(requiredDouble(value, "x"), requiredDouble(value, "y"))
      } catch (error: IllegalArgumentException) {
        throw RunnerProtocolException("normalized point is invalid", error)
      }
    }

    private fun validateActionUnion(action: RunnerActionRequestPayload) {
      fun shape(
        applicationID: Boolean = false,
        target: Boolean = false,
        point: Boolean = false,
        endPoint: Boolean = false,
        duration: Boolean = false,
        holdDuration: Boolean = false,
        key: Boolean = false,
        text: Boolean = false,
      ) {
        if ((action.applicationID != null) != applicationID ||
          (action.target != null) != target ||
          (action.point != null) != point ||
          (action.endPoint != null) != endPoint ||
          (action.durationMilliseconds != null) != duration ||
          (action.holdDurationMilliseconds != null) != holdDuration ||
          (action.key != null) != key ||
          (action.text != null) != text
        ) {
          throw RunnerProtocolException("action payload does not match its scope and kind")
        }
      }

      when (action.scope to action.kind) {
        "physical" to "tap", "physical" to "doubleTap" -> shape(point = true)
        "physical" to "longPress" -> shape(point = true, duration = true)
        "physical" to "swipe" -> shape(point = true, endPoint = true, duration = true)
        "physical" to "drag" -> shape(
          point = true,
          endPoint = true,
          duration = true,
          holdDuration = true,
        )
        "physical" to "type" -> shape(text = true)
        "physical" to "pressKey" -> shape(key = true)
        "physical" to "home", "physical" to "back", "physical" to "appSwitcher" -> shape()
        "element" to "tap", "element" to "doubleTap" -> shape(
          applicationID = true,
          target = true,
        )
        "element" to "longPress" -> shape(
          applicationID = true,
          target = true,
          duration = true,
        )
        "element" to "type", "element" to "fill" -> shape(
          applicationID = true,
          target = true,
          text = true,
        )
        else -> throw RunnerProtocolException("action scope and kind combination is unsupported")
      }

      action.applicationID?.let(::validateApplicationID)
      // A fill's empty text is the clear; every other text action needs at least one byte.
      action.text?.let { validateInputText(it, allowsEmpty = action.kind == "fill") }
      action.key?.let { if (it !in inputKeys) throw RunnerProtocolException("input key is unsupported") }
      action.durationMilliseconds?.let { duration ->
        val minimum = if (action.kind == "longPress") 250L else 50L
        if (duration !in minimum..RunnerProtocol.MAXIMUM_DURATION_MILLISECONDS) {
          throw RunnerProtocolException("action duration is outside its limit")
        }
      }
      action.holdDurationMilliseconds?.let { duration ->
        if (duration !in 0..RunnerProtocol.MAXIMUM_DURATION_MILLISECONDS) {
          throw RunnerProtocolException("action hold duration is outside its limit")
        }
      }
      if (action.point != null && action.endPoint != null && action.point == action.endPoint) {
        throw RunnerProtocolException("swipe and drag points must differ")
      }
    }

    private fun validateApplicationID(value: String) {
      val byteCount = value.toByteArray(Charsets.UTF_8).size
      if (byteCount !in 1..RunnerProtocol.MAXIMUM_APPLICATION_ID_BYTES ||
        value.any { it.isWhitespace() || it.isISOControl() }
      ) {
        throw RunnerProtocolException("applicationID is invalid or exceeds its limit")
      }
    }

    private fun validateInputText(value: String, allowsEmpty: Boolean) {
      val byteCount = value.toByteArray(Charsets.UTF_8).size
      val minimum = if (allowsEmpty) 0 else 1
      if (byteCount !in minimum..RunnerProtocol.MAXIMUM_INPUT_TEXT_BYTES) {
        throw RunnerProtocolException("input text is empty or exceeds its limit")
      }
    }

    private fun requiredString(value: JSONObject, name: String): String =
      optionalString(value, name) ?: throw RunnerProtocolException("$name is missing or not a string")

    private fun optionalString(value: JSONObject, name: String): String? {
      if (!value.has(name)) return null
      if (value.isNull(name)) throw RunnerProtocolException("$name must be absent instead of null")
      return value.opt(name) as? String
        ?: throw RunnerProtocolException("$name is not a string")
    }

    private fun optionalObject(value: JSONObject, name: String): JSONObject? {
      if (!value.has(name)) return null
      if (value.isNull(name)) throw RunnerProtocolException("$name must be absent instead of null")
      return value.opt(name) as? JSONObject
        ?: throw RunnerProtocolException("$name is not an object")
    }

    private fun optionalLong(value: JSONObject, name: String): Long? {
      if (!value.has(name)) return null
      if (value.isNull(name)) throw RunnerProtocolException("$name must be absent instead of null")
      val number = value.opt(name) as? Number
        ?: throw RunnerProtocolException("$name is not an integer")
      val result = number.toLong()
      if (number.toDouble() != result.toDouble()) throw RunnerProtocolException("$name is not an integer")
      return result
    }

    private fun requiredPositiveLong(value: JSONObject, name: String): Long {
      if (!value.has(name) || value.isNull(name)) {
        throw RunnerProtocolException("$name is missing or not an integer")
      }
      val result = when (val raw = value.opt(name)) {
        is Byte -> raw.toLong()
        is Short -> raw.toLong()
        is Int -> raw.toLong()
        is Long -> raw
        else -> throw RunnerProtocolException("$name is not an integer")
      }
      if (result <= 0) throw RunnerProtocolException("$name must be positive")
      return result
    }

    private fun optionalInt(value: JSONObject, name: String): Int? {
      val result = optionalLong(value, name) ?: return null
      if (result !in Int.MIN_VALUE..Int.MAX_VALUE) throw RunnerProtocolException("$name is outside Int")
      return result.toInt()
    }

    private fun requiredDouble(value: JSONObject, name: String): Double {
      val number = value.opt(name) as? Number
        ?: throw RunnerProtocolException("$name is missing or not numeric")
      return number.toDouble()
    }

    private fun requireOnlyKeys(value: JSONObject, allowed: Set<String>, field: String) {
      if (value.keys().asSequence().any { it !in allowed }) {
        throw RunnerProtocolException("$field contains an unknown field")
      }
    }
  }
}

internal class RunnerProtocolException(
  message: String,
  cause: Throwable? = null,
) : Exception(message, cause)

private object CanonicalJson {
  fun encode(value: Any?): String = when (value) {
    null, JSONObject.NULL -> "null"
    is JSONObject -> value.keys().asSequence().toList().sorted().joinToString(
      separator = ",",
      prefix = "{",
      postfix = "}",
    ) { key -> "${quote(key)}:${encode(value.get(key))}" }
    is String -> quote(value)
    is Boolean, is Number -> value.toString()
    else -> throw IllegalArgumentException("unsupported canonical JSON value")
  }

  /** Matches JSONEncoder's sorted compact JSON with `.withoutEscapingSlashes`. */
  private fun quote(value: String): String = buildString(value.length + 2) {
    append('"')
    value.forEach { character ->
      when (character) {
        '"' -> append("\\\"")
        '\\' -> append("\\\\")
        '\b' -> append("\\b")
        '\u000C' -> append("\\f")
        '\n' -> append("\\n")
        '\r' -> append("\\r")
        '\t' -> append("\\t")
        else -> {
          if (character.code < 0x20) {
            append("\\u")
            append(character.code.toString(16).padStart(4, '0'))
          } else {
            // '/' is intentionally emitted literally to match Swift's
            // JSONEncoder.OutputFormatting.withoutEscapingSlashes.
            append(character)
          }
        }
      }
    }
    append('"')
  }
}

private fun JSONObject.putOptional(name: String, value: Any?): JSONObject = apply {
  if (value != null) put(name, value)
}
