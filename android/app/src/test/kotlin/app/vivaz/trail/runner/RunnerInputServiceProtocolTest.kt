package app.vivaz.trail.runner

import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerInputServiceProtocolTest {
  @Test
  fun `pointer phases use dedicated acknowledgements on the warm connection and close input once`() {
    val input = RecordingInputService()
    val harness = startService(input)
    Socket("127.0.0.1", harness.port).use { socket ->
      socket.soTimeout = 5_000
      accept(socket)
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.POINTER_PERFORM,
          requestID = "pointer-request-1",
          payload = JSONObject()
            .put("gestureID", "gesture-stream-1")
            .put("sequence", 1L)
            .put("phase", "began")
            .put("point", JSONObject().put("x", 0.25).put("y", 0.75)),
        ),
      )

      val response = readJson(socket)
      val payload = response.getJSONObject("payload")
      assertEquals(RunnerProtocol.POINTER_PERFORMED, response.getString("type"))
      assertEquals("pointer-request-1", response.getString("requestID"))
      assertEquals("runner-input-1", payload.getString("runnerInstanceID"))
      assertEquals("gesture-stream-1", payload.getString("gestureID"))
      assertEquals(1L, payload.getLong("sequence"))
      assertEquals("began", payload.getString("phase"))
      assertEquals(1, input.pointerRequests.size)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-after-pointer"),
      )
      assertEquals(RunnerProtocol.PONG, readJson(socket).getString("type"))
      shutdown(socket)
    }
    harness.joinCleanly()
    assertEquals(1, input.closeCount)
  }

  @Test
  fun `request and action IDs correlate independently and the warm connection remains usable`() {
    val input = RecordingInputService()
    val harness = startService(input)
    Socket("127.0.0.1", harness.port).use { socket ->
      socket.soTimeout = 5_000
      accept(socket)
      val actionID = "00000000-0000-0000-0000-000000000021"
      val requestID = "request-home-21"
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.ACTION_PERFORM,
          requestID = requestID,
          payload = JSONObject()
            .put("actionID", actionID)
            .put("scope", "physical")
            .put("kind", "home"),
        ),
      )

      val response = readJson(socket)
      assertEquals(RunnerProtocol.ACTION_PERFORMED, response.getString("type"))
      assertEquals(requestID, response.getString("requestID"))
      assertEquals(actionID, response.getJSONObject("payload").getString("actionID"))
      assertEquals(1, input.requestCount)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-after-input"),
      )
      assertEquals(RunnerProtocol.PONG, readJson(socket).getString("type"))
      shutdown(socket)
    }
    harness.joinCleanly()
  }

  @Test
  fun `semantic rejection returns an error without poisoning the warm connection`() {
    val input = ThrowingInputService(
      RunnerCommandError.targetNotFound("fixture target is absent"),
    )
    val harness = startService(input)
    Socket("127.0.0.1", harness.port).use { socket ->
      socket.soTimeout = 5_000
      accept(socket)
      val actionID = "00000000-0000-0000-0000-000000000022"
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.ACTION_PERFORM,
          requestID = actionID,
          payload = JSONObject()
            .put("actionID", actionID)
            .put("scope", "element")
            .put("kind", "tap")
            .put("applicationID", "app.vivaz.sample")
            .put("target", JSONObject().put("accessibilityIdentifier", "missing")),
        ),
      )

      val response = readJson(socket)
      assertEquals(RunnerProtocol.ERROR, response.getString("type"))
      assertEquals("target_not_found", response.getJSONObject("payload").getString("code"))
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-after-rejection"),
      )
      assertEquals(RunnerProtocol.PONG, readJson(socket).getString("type"))
      shutdown(socket)
    }
    harness.joinCleanly()
  }

  @Test
  fun `unknown outcome closes the channel without a terminal acknowledgement`() {
    val unknown = RunnerInputOutcomeUnknownException("first primitive may have executed")
    val harness = startService(ThrowingInputService(unknown))
    Socket("127.0.0.1", harness.port).use { socket ->
      socket.soTimeout = 5_000
      accept(socket)
      val actionID = "00000000-0000-0000-0000-000000000023"
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.ACTION_PERFORM,
          requestID = actionID,
          payload = JSONObject()
            .put("actionID", actionID)
            .put("scope", "physical")
            .put("kind", "tap")
            .put("point", JSONObject().put("x", 0.5).put("y", 0.5)),
        ),
      )

      assertThrows(RunnerProtocolException::class.java) {
        RunnerFrameCodec.read(socket.getInputStream())
      }
    }
    harness.thread.join(5_000)
    assertTrue(!harness.thread.isAlive)
    assertTrue(harness.failure.get() === unknown)
  }

  private fun startService(inputService: RunnerInputService): ServiceHarness {
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val thread = Thread {
      try {
        RunnerService(
          configuration = configuration(),
          runnerInstanceID = "runner-input-1",
          listenerFactory = { ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")) },
          inputService = inputService,
        ).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    thread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))
    return ServiceHarness(readyPort.get(), thread, failure)
  }

  private fun accept(socket: Socket) {
    val handshake = readJson(socket)
    RunnerFrameCodec.write(
      socket.getOutputStream(),
      RunnerTestHandshake.accepted(handshake, nonce = "nonce-input"),
    )
  }

  private fun shutdown(socket: Socket) {
    RunnerFrameCodec.write(
      socket.getOutputStream(),
      incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-input"),
    )
    assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
  }

  private fun incoming(
    type: String,
    requestID: String? = null,
    payload: JSONObject = JSONObject(),
  ): JSONObject = JSONObject()
    .put("version", RunnerProtocol.versionJson())
    .put("type", type)
    .apply { if (requestID != null) put("requestID", requestID) }
    .put("payload", payload)

  private fun readJson(socket: Socket): JSONObject = JSONObject(
    RunnerFrameCodec.read(socket.getInputStream()).toString(Charsets.UTF_8),
  )

  private fun configuration(): RunnerConfiguration = RunnerConfiguration(
    requestedPort = 1,
    secret = ByteArray(32) { it.toByte() },
    nonce = "nonce-input",
    daemonBootID = "daemon-input",
    deviceID = "android-emulator:Pixel_Input",
    bootIdentity = "boot-input",
    sessionID = "session-input",
    generationOrdinal = 1,
    artifactGeneration = BuildConfig.RUNNER_ARTIFACT_GENERATION,
    buildIdentity = BuildConfig.RUNNER_BUILD_IDENTITY,
  )

  private data class ServiceHarness(
    val port: Int,
    val thread: Thread,
    val failure: AtomicReference<Throwable?>,
  ) {
    fun joinCleanly() {
      thread.join(5_000)
      assertTrue(!thread.isAlive)
      assertNull(failure.get())
    }
  }

  private class RecordingInputService : RunnerInputService {
    var requestCount = 0
    val pointerRequests = mutableListOf<RunnerPointerRequestPayload>()
    var closeCount = 0

    override fun perform(request: RunnerActionRequestPayload): RunnerActionPerformedPayload {
      requestCount += 1
      return RunnerActionPerformedPayload(
        actionID = request.actionID,
        scope = request.scope,
        kind = request.kind,
        resolution = null,
        resolutionNanoseconds = 10,
        dispatchNanoseconds = 20,
      )
    }

    override fun performInteractivePointer(
      request: RunnerPointerRequestPayload,
    ): RunnerPointerPerformedPayload {
      pointerRequests += request
      return RunnerPointerPerformedPayload(
        gestureID = request.gestureID,
        sequence = request.sequence,
        phase = request.phase,
      )
    }

    override fun close() {
      closeCount += 1
    }
  }

  private class ThrowingInputService(private val error: Throwable) : RunnerInputService {
    override fun perform(request: RunnerActionRequestPayload): RunnerActionPerformedPayload =
      throw error
  }
}
