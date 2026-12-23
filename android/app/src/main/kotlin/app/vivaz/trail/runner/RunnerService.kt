package app.vivaz.trail.runner

import android.os.Build
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID

/** One authenticated, persistent, single-in-flight connection for one Runtime generation. */
internal class RunnerService(
  private val configuration: RunnerConfiguration,
  private val runnerInstanceID: String = UUID.randomUUID().toString(),
  private val listenerFactory: (Int) -> ServerSocket = ::loopbackListener,
  private val outputService: RunnerOutputService = UnavailableRunnerOutputService,
  private val inputService: RunnerInputService = UnavailableRunnerInputService,
  private val toolService: RunnerToolService = UnavailableRunnerToolService,
  private val uiChanges: RunnerUiChangeSource? = null,
  private val permissionChanges: RunnerPermissionChangeSource? = null,
  private val packageChanges: RunnerPackageChangeSource? = null,
  private val regionalChanges: RunnerRegionalChangeSource? = null,
  private val settingsChanges: RunnerSettingsChangeSource? = null,
  private val hingeChanges: RunnerHingeChangeSource? = null,
  private val locationChanges: RunnerLocationChangeSource? = null,
  private val microphone: RunnerMicrophone? = null,
  private val speech: RunnerSpeech? = null,
  private val screenReaderChanges: RunnerScreenReaderChangeSource? = null,
  /** A turn of the device re-reads the screen through the `ui` push, though the interface may not move. */
  private val gravity: RunnerGravityObserver? = null,
  private val androidSDKInt: Int = Build.VERSION.SDK_INT,
  /** How long an unauthenticated peer may take to answer the handshake before it is dropped. */
  private val authenticationTimeoutMilliseconds: Int = AUTHENTICATION_TIMEOUT_MILLISECONDS,
  private val maximumRefusedConnections: Int = MAXIMUM_REFUSED_CONNECTIONS,
  private val random: SecureRandom = SecureRandom(),
) {
  /** Responses and the pushed `runner.ui.changed` come from two threads: one frame at a time. */
  private val writeLock = Any()

  fun run(onReady: (port: Int) -> Unit) {
    listenerFactory(configuration.requestedPort).use { server ->
      server.reuseAddress = true
      onReady(server.localPort)
      // The port is loopback-reachable by every app on the device: a peer that cannot prove it holds
      // the one-shot secret is dropped and the legitimate host keeps its place in the backlog (S-1).
      var refused = 0
      while (true) {
        val socket = server.accept()
        val authenticated = try {
          authenticate(socket)
        } catch (error: java.io.IOException) {
          android.util.Log.w(LOG_TAG, "Refused a connection that did not complete the handshake.", error)
          false
        } catch (error: RunnerProtocolException) {
          android.util.Log.w(LOG_TAG, "Refused a connection with a malformed handshake answer.", error)
          false
        }
        if (authenticated) {
          socket.use(::serveConnection)
          return
        }
        closeRefused(socket)
        refused += 1
        if (refused >= maximumRefusedConnections) {
          throw RunnerProtocolException("too many refused connections ($refused)")
        }
      }
    }
  }

  /**
   * Sends the handshake carrying a fresh per-connection challenge, then requires the first frame to
   * be `runner.accepted` with the host's proof of the secret. False means "refuse this peer";
   * a peer that stays mute is cut by [authenticationTimeoutMilliseconds].
   */
  private fun authenticate(socket: Socket): Boolean {
    socket.tcpNoDelay = true
    socket.soTimeout = authenticationTimeoutMilliseconds
    val challenge = ByteArray(RunnerProtocol.CHALLENGE_BYTES).also(random::nextBytes)
    val runnerChallenge = Base64.getEncoder().encodeToString(challenge)
    writeControl(socket, RunnerMessages.handshake(configuration, runnerInstanceID, runnerChallenge))
    val accepted = IncomingRunnerMessage.decode(
      RunnerFrameCodec.read(socket.getInputStream(), MAXIMUM_PRE_AUTHENTICATION_BYTES),
    )
    if (accepted.type != RunnerProtocol.ACCEPTED || accepted.requestID != null) {
      android.util.Log.w(LOG_TAG, "Refused a connection whose first frame is ${accepted.type}.")
      return false
    }
    val valid = RunnerMessages.isValidAcceptedProof(
      message = accepted,
      secret = configuration.secret,
      runnerChallenge = runnerChallenge,
      runnerInstanceID = runnerInstanceID,
      nonce = configuration.nonce,
    )
    if (!valid) {
      android.util.Log.w(LOG_TAG, "Refused a connection whose accepted frame carries no valid proof.")
      return false
    }
    socket.soTimeout = 0
    return true
  }

  private fun closeRefused(socket: Socket) {
    try {
      socket.close()
    } catch (error: java.io.IOException) {
      android.util.Log.d(LOG_TAG, "Closing a refused connection failed.", error)
    }
  }

  private fun serveConnection(socket: Socket) {
    var inputClosed = false

    try {
      while (true) {
        val message = readMessage(socket)
        when (message.type) {
        RunnerProtocol.PING -> writeControl(
          socket,
          RunnerMessages.pong(requireRequestID(message), runnerInstanceID),
        )
        RunnerProtocol.UI_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.UI_SUBSCRIBE)
          val source = uiChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe screen changes.",
          )
          source.start { pushUiChanged(socket) }
          gravity?.onHeldChange = { pushUiChanged(socket) }
          OutboundRunnerMessage.control(RunnerMessages.uiSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.PERMISSIONS_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.PERMISSIONS_SUBSCRIBE)
          val source = permissionChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe permission changes.",
          )
          try {
            source.start { pushFrame(socket, RunnerMessages.permissionsChanged(runnerInstanceID)) }
          } catch (error: ReflectiveOperationException) {
            throw RunnerCommandError.capabilityUnavailable("The permission change listener is not available.", error)
          } catch (error: SecurityException) {
            throw RunnerCommandError.capabilityUnavailable("The permission change listener was refused.", error)
          }
          OutboundRunnerMessage.control(RunnerMessages.permissionsSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.PACKAGES_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.PACKAGES_SUBSCRIBE)
          val source = packageChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe package changes.",
          )
          source.start { pushFrame(socket, RunnerMessages.packagesChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.packagesSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.REGIONAL_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.REGIONAL_SUBSCRIBE)
          val source = regionalChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe regional changes.",
          )
          source.start { pushFrame(socket, RunnerMessages.regionalChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.regionalSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.SETTINGS_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.SETTINGS_SUBSCRIBE)
          val source = settingsChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe settings changes.",
          )
          source.start { pushFrame(socket, RunnerMessages.settingsChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.settingsSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.HINGE_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.HINGE_SUBSCRIBE)
          val source = hingeChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe the hinge.",
          )
          source.start { pushFrame(socket, RunnerMessages.hingeChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.hingeSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.LOCATION_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.LOCATION_SUBSCRIBE)
          val source = locationChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe the location.",
          )
          source.start { pushFrame(socket, RunnerMessages.locationChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.locationSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.SCREEN_READER_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.SCREEN_READER_SUBSCRIBE)
          val source = screenReaderChanges ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot observe the screen reader.",
          )
          source.start { pushFrame(socket, RunnerMessages.screenReaderChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.screenReaderSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.SHUTDOWN -> {
          inputService.close()
          inputClosed = true
          writeControl(socket, RunnerMessages.closing(requireRequestID(message), runnerInstanceID))
          return
        }
        RunnerProtocol.SCREEN_GET -> performSemanticRequest(socket, message) { requestID ->
          OutboundRunnerMessage.control(
            RunnerMessages.screen(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              geometry = outputService.screenGeometry(),
            ),
          )
        }
        RunnerProtocol.PERCEPTION_SNAPSHOT -> performSemanticRequest(socket, message) { requestID ->
          val applicationID = message.applicationID
            ?: throw RunnerCommandError.invalidArgument(
              "Perception requires an applicationID request payload.",
            )
          OutboundRunnerMessage.perception(
            RunnerMessages.perceptionSnapshotResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              snapshot = outputService.perception(applicationID),
            ),
          )
        }
        RunnerProtocol.ACTION_PERFORM -> performSemanticRequest(socket, message) { requestID ->
          val action = message.actionRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.actionPerformed(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              performed = inputService.perform(action),
            ),
          )
        }
        RunnerProtocol.POINTER_PERFORM -> performSemanticRequest(socket, message) { requestID ->
          OutboundRunnerMessage.control(
            RunnerMessages.pointerPerformed(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              performed = inputService.performInteractivePointer(message.pointerRequest()),
            ),
          )
        }
        RunnerProtocol.ACCESSIBILITY_TREE -> performSemanticRequest(socket, message) { requestID ->
          val limits = message.accessibilityTreeRequest()
          OutboundRunnerMessage.tool(
            RunnerMessages.accessibilityTreeResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              tree = toolService.accessibilityTree(limits).payload,
            ),
          )
        }
        RunnerProtocol.ACCESSIBILITY_HIT_TEST -> performSemanticRequest(
          socket,
          message,
        ) { requestID ->
          val request = message.accessibilityHitTestRequest()
          val tree = toolService.accessibilityTree(request.limits)
          OutboundRunnerMessage.tool(
            RunnerMessages.accessibilityHitTestResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              hitTest = tree.hitTest(request.point),
            ),
          )
        }
        RunnerProtocol.SCREEN_READER_EVENTS -> performSemanticRequest(socket, message) { requestID ->
          val since = message.screenReaderEventsRequest()
          OutboundRunnerMessage.tool(
            RunnerMessages.screenReaderEventsResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              since = since,
            ),
          )
        }
        RunnerProtocol.SCREEN_READER_FOCUS -> performSemanticRequest(socket, message) { requestID ->
          val point = message.screenReaderFocusRequest()
          OutboundRunnerMessage.tool(
            RunnerMessages.screenReaderFocusResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              focused = toolService.focusScreenReader(point),
            ),
          )
        }
        RunnerProtocol.CLIPBOARD_SUPPORT -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.CLIPBOARD_SUPPORT)
          OutboundRunnerMessage.control(
            RunnerMessages.clipboardSupportResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              support = toolService.clipboardSupport(androidSDKInt),
            ),
          )
        }
        RunnerProtocol.CLIPBOARD_READ -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.CLIPBOARD_READ)
          OutboundRunnerMessage.tool(
            RunnerMessages.clipboardReadResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              text = toolService.readClipboard(),
            ),
          )
        }
        RunnerProtocol.CLIPBOARD_WRITE -> performSemanticRequest(socket, message) { requestID ->
          RunnerClipboardCommandLine.requireStreamingWrite(androidSDKInt)
          val text = message.clipboardWriteRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.clipboardWriteResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              byteCount = toolService.writeClipboard(text),
            ),
          )
        }
        RunnerProtocol.REGIONAL_LOCALES_READ -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.REGIONAL_LOCALES_READ)
          OutboundRunnerMessage.control(
            RunnerMessages.regionalLocalesReadResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              languages = toolService.readLocales(),
            ),
          )
        }
        RunnerProtocol.REGIONAL_SUPPORTED_READ -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.REGIONAL_SUPPORTED_READ)
          OutboundRunnerMessage.control(
            RunnerMessages.regionalSupportedReadResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              supported = toolService.readSupportedRegional(),
            ),
          )
        }
        RunnerProtocol.REGIONAL_LOCALES_WRITE -> performSemanticRequest(socket, message) { requestID ->
          val languages = message.regionalLocalesWriteRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.regionalLocalesWriteResult(
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              languages = toolService.writeLocales(languages),
            ),
          )
        }
        RunnerProtocol.LOCATION_FUSED_MOCK_SET -> performSemanticRequest(socket, message) { requestID ->
          val (latitude, longitude) = message.locationFusedMockSetRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.locationFusedMockResult(
              type = RunnerProtocol.LOCATION_FUSED_MOCK_SET_RESULT,
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              result = toolService.setFusedMockLocation(latitude, longitude),
            ),
          )
        }
        RunnerProtocol.LOCATION_FUSED_MOCK_CLEAR -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.LOCATION_FUSED_MOCK_CLEAR)
          OutboundRunnerMessage.control(
            RunnerMessages.locationFusedMockResult(
              type = RunnerProtocol.LOCATION_FUSED_MOCK_CLEAR_RESULT,
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              result = toolService.clearFusedMockLocation(),
            ),
          )
        }
        RunnerProtocol.MICROPHONE_SET -> performSemanticRequest(socket, message) { requestID ->
          val request = message.microphoneSetRequest()
          val target = microphone ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot be the microphone.",
          )
          OutboundRunnerMessage.control(
            RunnerMessages.microphoneResult(
              type = RunnerProtocol.MICROPHONE_SET_RESULT,
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              result = target.set(request.packageName, request.audioBytes, request.loop, request.live),
            ),
          )
        }
        RunnerProtocol.MICROPHONE_AUDIO -> performSemanticRequest(socket, message) { requestID ->
          val (offset, chunk) = message.microphoneAudioRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.microphoneAudioResult(
              requestID,
              runnerInstanceID,
              microphone?.append(offset, chunk) ?: false,
            ),
          )
        }
        RunnerProtocol.MICROPHONE_STREAM -> performSemanticRequest(socket, message) { requestID ->
          val chunk = message.microphoneStreamRequest()
          OutboundRunnerMessage.control(
            RunnerMessages.microphoneAudioResult(
              requestID,
              runnerInstanceID,
              microphone?.stream(chunk) ?: false,
              type = RunnerProtocol.MICROPHONE_STREAM_RESULT,
            ),
          )
        }
        RunnerProtocol.SPEECH_START -> performSemanticRequest(socket, message) { requestID ->
          val request = message.speechStartRequest()
          val target = speech ?: throw RunnerCommandError.capabilityUnavailable("This Runner cannot speak.")
          OutboundRunnerMessage.control(
            RunnerMessages.speechStarted(requestID, runnerInstanceID, target.start(request)),
          )
        }
        RunnerProtocol.SPEECH_READ -> performSemanticRequest(socket, message) { requestID ->
          val id = message.speechReadRequest()
          val target = speech ?: throw RunnerCommandError.capabilityUnavailable("This Runner cannot speak.")
          OutboundRunnerMessage.tool(RunnerMessages.speechState(requestID, runnerInstanceID, target.take(id)))
        }
        RunnerProtocol.MICROPHONE_STATE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.MICROPHONE_STATE)
          OutboundRunnerMessage.control(
            RunnerMessages.microphoneState(
              requestID,
              runnerInstanceID,
              microphone?.state() ?: RunnerMicrophoneState(active = false, recording = false, recordings = 0),
            ),
          )
        }
        RunnerProtocol.MICROPHONE_SUBSCRIBE -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.MICROPHONE_SUBSCRIBE)
          val target = microphone ?: throw RunnerCommandError.capabilityUnavailable(
            "This Runner cannot be the microphone.",
          )
          target.onRecordingChange = { pushFrame(socket, RunnerMessages.microphoneChanged(runnerInstanceID)) }
          OutboundRunnerMessage.control(RunnerMessages.microphoneSubscribed(requestID, runnerInstanceID))
        }
        RunnerProtocol.MICROPHONE_CLEAR -> performSemanticRequest(socket, message) { requestID ->
          message.requireEmptyPayload(RunnerProtocol.MICROPHONE_CLEAR)
          OutboundRunnerMessage.control(
            RunnerMessages.microphoneResult(
              type = RunnerProtocol.MICROPHONE_CLEAR_RESULT,
              requestID = requestID,
              runnerInstanceID = runnerInstanceID,
              result = microphone?.clear() ?: RunnerMicrophoneResult(active = false),
            ),
          )
        }
        else -> throw RunnerProtocolException("unsupported adapter message: ${message.type}")
        }
      }
    } finally {
      stopPushSources()
      // A host that went away must not leave the fused provider on a simulated place.
      toolService.clearFusedMockLocation()
      // Nor an app recording what the Runner played.
      microphone?.onRecordingChange = null
      microphone?.clear()
      if (!inputClosed) inputService.close()
    }
  }

  private fun pushUiChanged(socket: Socket) {
    pushFrame(socket, RunnerMessages.uiChanged(runnerInstanceID))
  }

  /** A push: a closed or broken socket ends the generation through the request loop. */
  private fun pushFrame(socket: Socket, message: org.json.JSONObject) {
    try {
      writeControl(socket, message)
    } catch (error: java.io.IOException) {
      android.util.Log.d(LOG_TAG, "Push failed; the connection is closing.", error)
      stopPushSources()
    } catch (error: RunnerProtocolException) {
      android.util.Log.d(LOG_TAG, "Push failed; the connection is closing.", error)
      stopPushSources()
    }
  }

  private fun stopPushSources() {
    uiChanges?.stop()
    permissionChanges?.stop()
    packageChanges?.stop()
    regionalChanges?.stop()
    settingsChanges?.stop()
    hingeChanges?.stop()
    gravity?.onHeldChange = null
    locationChanges?.stop()
    screenReaderChanges?.stop()
    microphone?.onRecordingChange = null
  }

  private fun performSemanticRequest(
    socket: Socket,
    message: IncomingRunnerMessage,
    operation: (requestID: String) -> OutboundRunnerMessage,
  ) {
    val requestID = requireRequestID(message)
    try {
      val response = operation(requestID)
      try {
        synchronized(writeLock) {
          RunnerFrameCodec.write(socket.getOutputStream(), response.payload, response.maximumBytes)
        }
      } catch (error: RunnerProtocolException) {
        if (response.maximumBytes == RunnerProtocol.MAXIMUM_CONTROL_BYTES) throw error
        writeControl(
          socket,
          RunnerMessages.error(
            requestID,
            runnerInstanceID,
            RunnerCommandError.capabilityUnavailable(
              "Semantic Runner response exceeded the private response limit.",
              error,
            ),
          ),
        )
      }
    } catch (error: RunnerCommandError) {
      writeControl(socket, RunnerMessages.error(requestID, runnerInstanceID, error))
    }
  }

  private fun writeControl(socket: Socket, message: org.json.JSONObject) {
    synchronized(writeLock) {
      RunnerFrameCodec.write(socket.getOutputStream(), message)
    }
  }

  private fun readMessage(socket: Socket): IncomingRunnerMessage =
    IncomingRunnerMessage.decode(RunnerFrameCodec.read(socket.getInputStream()))

  private fun requireRequestID(message: IncomingRunnerMessage): String =
    message.requestID ?: throw RunnerProtocolException("${message.type} requires requestID")

  private data class OutboundRunnerMessage(
    val payload: org.json.JSONObject,
    val maximumBytes: Int,
  ) {
    companion object {
      fun control(payload: org.json.JSONObject): OutboundRunnerMessage =
        OutboundRunnerMessage(payload, RunnerProtocol.MAXIMUM_CONTROL_BYTES)

      fun perception(payload: org.json.JSONObject): OutboundRunnerMessage =
        OutboundRunnerMessage(payload, RunnerProtocol.MAXIMUM_PERCEPTION_BYTES)

      fun tool(payload: org.json.JSONObject): OutboundRunnerMessage =
        OutboundRunnerMessage(payload, RunnerProtocol.MAXIMUM_TOOL_BYTES)
    }
  }

  companion object {
    private const val LOOPBACK_HOST = "127.0.0.1"
    private const val LOG_TAG = "TrailRunnerService"
    private const val AUTHENTICATION_TIMEOUT_MILLISECONDS = 5_000
    private const val MAXIMUM_REFUSED_CONNECTIONS = 32
    /** A genuine `runner.accepted` is a few hundred bytes. */
    private const val MAXIMUM_PRE_AUTHENTICATION_BYTES = 4_096
    /** Room for the host to wait in the queue while intruders are refused one by one. */
    private const val LISTEN_BACKLOG = 16

    private fun loopbackListener(port: Int): ServerSocket = ServerSocket(
      port,
      LISTEN_BACKLOG,
      InetAddress.getByName(LOOPBACK_HOST),
    )
  }
}

internal object UnavailableRunnerOutputService : RunnerOutputService {
  override fun screenGeometry(): RunnerScreenGeometryPayload = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android output capture.",
  )

  override fun perception(applicationID: String): RunnerPerceptionSnapshotPayload =
    throw RunnerCommandError.capabilityUnavailable(
      "This Runner was launched without Android perception capture.",
    )
}
