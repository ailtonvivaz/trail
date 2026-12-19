package app.vivaz.trail.runner

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.net.Socket
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerPrivateProtocolTest {
  private companion object {
    const val CHALLENGE = "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY="
  }

  @Test
  fun `frame round trip uses bounded big endian length prefix`() {
    val output = ByteArrayOutputStream()
    RunnerFrameCodec.write(
      output,
      JSONObject().put("version", RunnerProtocol.versionJson()).put("type", RunnerProtocol.PING),
    )

    val encoded = output.toByteArray()
    val announcedSize = ((encoded[0].toInt() and 0xff) shl 24) or
      ((encoded[1].toInt() and 0xff) shl 16) or
      ((encoded[2].toInt() and 0xff) shl 8) or
      (encoded[3].toInt() and 0xff)
    assertEquals(encoded.size - 4, announcedSize)
    assertEquals(
      RunnerProtocol.PING,
      JSONObject(RunnerFrameCodec.read(ByteArrayInputStream(encoded)).toString(Charsets.UTF_8))
        .getString("type"),
    )
  }

  @Test
  fun `frame rejects an announced allocation above the bounded tool limit`() {
    val output = ByteArrayOutputStream()
    DataOutputStream(output).writeInt(RunnerProtocol.MAXIMUM_TOOL_BYTES + 1)

    assertThrows(RunnerProtocolException::class.java) {
      RunnerFrameCodec.read(ByteArrayInputStream(output.toByteArray()))
    }
  }

  @Test
  fun `claims authentication uses sorted compact JSON and HMAC SHA256`() {
    val configuration = configuration()
    val runnerInstanceID = "runner-1"
    val handshake = RunnerMessages.handshake(configuration, runnerInstanceID, CHALLENGE)
    val payload = handshake.getJSONObject("payload")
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
      runnerChallenge = CHALLENGE,
    )
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(configuration.secret, "HmacSHA256"))
    val expected = Base64.getEncoder().encodeToString(mac.doFinal(claims.canonicalBytes()))

    assertEquals(RunnerProtocol.HANDSHAKE, handshake.getString("type"))
    assertEquals(RunnerProtocol.PRODUCT, payload.getJSONObject("claims").getString("product"))
    assertEquals(RunnerProtocol.MAJOR, BuildConfig.RUNNER_PROTOCOL_MAJOR)
    assertEquals(RunnerProtocol.MINOR, BuildConfig.RUNNER_PROTOCOL_MINOR)
    assertEquals(expected, payload.getString("authentication"))
  }

  @Test
  fun `claims with slash match the Swift cross language authentication vector`() {
    val standardClaims = RunnerHandshakeClaims(
      buildIdentity = "build-1",
      artifactGeneration = "generation-1",
      daemonBootID = "daemon-boot-1",
      deviceID = "android-emulator:Pixel_8_API_36",
      bootIdentity = "boot-1",
      sessionID = "session-1",
      generationOrdinal = 7,
      runnerInstanceID = "runner-1",
      nonce = "nonce-1",
      runnerChallenge = CHALLENGE,
    )
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(ByteArray(32) { it.toByte() }, "HmacSHA256"))
    val standardAuthentication = Base64.getEncoder().encodeToString(
      mac.doFinal(standardClaims.canonicalBytes()),
    )
    val slashClaims = standardClaims.copy(nonce = "nonce/with/slash=")
    val slashMac = Mac.getInstance("HmacSHA256")
    slashMac.init(SecretKeySpec(ByteArray(32) { it.toByte() }, "HmacSHA256"))
    val slashAuthentication = Base64.getEncoder().encodeToString(
      slashMac.doFinal(slashClaims.canonicalBytes()),
    )

    assertEquals("59uel/queqovo5E/c5ZKXXKXyLUKaThyLc5NFENg5A0=", standardAuthentication)
    assertTrue(slashClaims.canonicalBytes().toString(Charsets.UTF_8).contains("nonce/with/slash="))
    assertEquals("WzDLd3cvr7VlaTCKTqTd66qSZci2QgTV9GfMJ5jjfyc=", slashAuthentication)
  }

  @Test
  fun `configuration rejects secrets and identities outside protocol limits`() {
    assertThrows(IllegalArgumentException::class.java) {
      configuration(secret = ByteArray(RunnerProtocol.MINIMUM_SECRET_BYTES - 1))
    }
    assertThrows(IllegalArgumentException::class.java) {
      configuration(deviceID = "x".repeat(RunnerProtocol.MAXIMUM_IDENTITY_FIELD_BYTES + 1))
    }
    assertThrows(IllegalArgumentException::class.java) {
      configuration(buildIdentity = "another-build")
    }
    assertThrows(IllegalArgumentException::class.java) {
      configuration(generationOrdinal = 0)
    }
  }

  @Test
  fun `action protocol decodes the complete strict union`() {
    val actionID = "00000000-0000-0000-0000-000000000001"
    val point = JSONObject().put("x", 0.25).put("y", 0.4)
    val endPoint = JSONObject().put("x", 0.75).put("y", 0.8)
    val target = JSONObject()
      .put("accessibilityIdentifier", "input-field")
      .put("role", "textField")
    val variants = listOf(
      JSONObject().put("scope", "physical").put("kind", "tap").put("point", point),
      JSONObject().put("scope", "physical").put("kind", "doubleTap").put("point", point),
      JSONObject().put("scope", "physical").put("kind", "longPress")
        .put("point", point).put("durationMilliseconds", 300),
      JSONObject().put("scope", "physical").put("kind", "swipe")
        .put("point", point).put("endPoint", endPoint).put("durationMilliseconds", 100),
      JSONObject().put("scope", "physical").put("kind", "drag")
        .put("point", point).put("endPoint", endPoint)
        .put("durationMilliseconds", 300).put("holdDurationMilliseconds", 100),
      JSONObject().put("scope", "physical").put("kind", "type").put("text", "Olá 🌎"),
      JSONObject().put("scope", "physical").put("kind", "pressKey").put("key", "return"),
      JSONObject().put("scope", "physical").put("kind", "home"),
      JSONObject().put("scope", "physical").put("kind", "appSwitcher"),
      JSONObject().put("scope", "element").put("kind", "tap")
        .put("applicationID", "app.vivaz.sample").put("target", target),
      JSONObject().put("scope", "element").put("kind", "doubleTap")
        .put("applicationID", "app.vivaz.sample").put("target", target),
      JSONObject().put("scope", "element").put("kind", "longPress")
        .put("applicationID", "app.vivaz.sample").put("target", target)
        .put("durationMilliseconds", 300),
      JSONObject().put("scope", "element").put("kind", "type")
        .put("applicationID", "app.vivaz.sample").put("target", target).put("text", "segredo"),
      JSONObject().put("scope", "element").put("kind", "fill")
        .put("applicationID", "app.vivaz.sample").put("target", target).put("text", "novo valor"),
      // An empty fill is the clear.
      JSONObject().put("scope", "element").put("kind", "fill")
        .put("applicationID", "app.vivaz.sample").put("target", target).put("text", ""),
      JSONObject().put("scope", "physical").put("kind", "back"),
    )

    variants.forEach { variant ->
      variant.put("actionID", actionID)
      val decoded = IncomingRunnerMessage.decode(
        incoming(RunnerProtocol.ACTION_PERFORM, requestID = "request-1", payload = variant)
          .toString().toByteArray(Charsets.UTF_8),
      ).actionRequest()
      assertEquals(actionID, decoded.actionID)
      assertEquals(variant.getString("scope"), decoded.scope)
      assertEquals(variant.getString("kind"), decoded.kind)
    }
  }

  @Test
  fun `action protocol rejects malformed union before mutation`() {
    val base = JSONObject()
      .put("actionID", "00000000-0000-0000-0000-000000000002")
      .put("scope", "physical")
      .put("kind", "tap")
      .put("point", JSONObject().put("x", 0.5).put("y", 0.5))

    listOf(
      JSONObject(base.toString()).put("text", "forbidden"),
      JSONObject(base.toString()).put("unknown", true),
      JSONObject(base.toString()).put("text", JSONObject.NULL),
      JSONObject(base.toString()).put("actionID", "NOT-A-UUID"),
      JSONObject(base.toString()).put("point", JSONObject().put("x", 2.0).put("y", 0.5)),
      JSONObject().put("actionID", "00000000-0000-0000-0000-000000000002")
        .put("scope", "element").put("kind", "back")
        .put("applicationID", "app.vivaz.sample"),
      // A fill always says its text, even the empty one; only fill accepts it empty.
      JSONObject().put("actionID", "00000000-0000-0000-0000-000000000002")
        .put("scope", "element").put("kind", "fill")
        .put("applicationID", "app.vivaz.sample")
        .put("target", JSONObject().put("accessibilityIdentifier", "input-field")),
      JSONObject().put("actionID", "00000000-0000-0000-0000-000000000002")
        .put("scope", "element").put("kind", "type")
        .put("applicationID", "app.vivaz.sample")
        .put("target", JSONObject().put("accessibilityIdentifier", "input-field"))
        .put("text", ""),
      JSONObject().put("actionID", "00000000-0000-0000-0000-000000000002")
        .put("scope", "physical").put("kind", "fill").put("text", "x"),
    ).forEach { malformed ->
      val message = IncomingRunnerMessage.decode(
        incoming(RunnerProtocol.ACTION_PERFORM, requestID = "request-2", payload = malformed)
          .toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.actionRequest() }
    }
  }

  @Test
  fun `action acknowledgement correlates observed resolution without typed text`() {
    val actionID = "00000000-0000-0000-0000-000000000003"
    val target = RunnerElementTargetPayload("input-field", null, null, null, "textField", null)
    val response = RunnerMessages.actionPerformed(
      requestID = "request-3",
      runnerInstanceID = "runner-1",
      performed = RunnerActionPerformedPayload(
        actionID = actionID,
        scope = "element",
        kind = "type",
        resolution = RunnerActionResolutionPayload(
          method = "nativeElement",
          target = target,
          frameInScreenPoints = RunnerScreenRectPayload(10.0, 20.0, 100.0, 44.0),
        ),
        resolutionNanoseconds = 10,
        dispatchNanoseconds = 20,
      ),
    )

    assertEquals(RunnerProtocol.ACTION_PERFORMED, response.getString("type"))
    assertEquals(actionID, response.getJSONObject("payload").getString("actionID"))
    assertEquals(20L, response.getJSONObject("payload").getLong("dispatchNanoseconds"))
    assertTrue(!response.toString().contains("secret@example.com"))
  }

  @Test
  fun `action acknowledgement carries every touch the Runner made, normalized`() {
    val geometry = RunnerScreenGeometryPayload(
      viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 400.0, 800.0),
      pixelSize = RunnerScreenPixelSizePayload(401, 801),
      scale = 1.0,
      orientation = "portrait",
    )
    val log = RunnerTouchLog(startedAtMilliseconds = 1_000)
    log.record("tap", listOf(RunnerTouchPixelPoint(RunnerPixelPoint(200f, 400f), 0)), 0, downAtMilliseconds = 1_120)
    val response = RunnerMessages.actionPerformed(
      requestID = "request-4",
      runnerInstanceID = "runner-1",
      performed = RunnerActionPerformedPayload(
        actionID = "00000000-0000-0000-0000-000000000004",
        scope = "element",
        kind = "type",
        resolution = null,
        resolutionNanoseconds = 10,
        dispatchNanoseconds = 20,
        touches = log.touches.map { it.normalized(geometry) },
      ),
    )

    val touch = response.getJSONObject("payload").getJSONArray("touches").getJSONObject(0)
    assertEquals("tap", touch.getString("kind"))
    assertEquals(120L, touch.getLong("startMilliseconds"))
    val point = touch.getJSONArray("points").getJSONObject(0)
    assertEquals(0.5, point.getDouble("x"), 1e-9)
    assertEquals(0.5, point.getDouble("y"), 1e-9)
    assertEquals(0L, point.getLong("ms"))
  }

  @Test
  fun `pointer protocol decodes strict bounded phases and emits a dedicated exact acknowledgement`() {
    val gestureID = "gesto-🌎"
    val request = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.POINTER_PERFORM,
        requestID = "pointer-request-1",
        payload = JSONObject()
          .put("gestureID", gestureID)
          .put("sequence", 2L)
          .put("phase", "moved")
          .put("point", JSONObject().put("x", 0.25).put("y", 0.75)),
      ).toString().toByteArray(Charsets.UTF_8),
    ).pointerRequest()

    assertEquals(gestureID, request.gestureID)
    assertEquals(2L, request.sequence)
    assertEquals(RunnerPointerPhase.MOVED, request.phase)
    assertEquals(0.25, request.point.x, 0.0)
    assertEquals(0.75, request.point.y, 0.0)

    val response = RunnerMessages.pointerPerformed(
      requestID = "pointer-request-1",
      runnerInstanceID = "runner-1",
      performed = RunnerPointerPerformedPayload(
        gestureID = request.gestureID,
        sequence = request.sequence,
        phase = request.phase,
      ),
    )
    val payload = response.getJSONObject("payload")
    assertEquals(RunnerProtocol.POINTER_PERFORMED, response.getString("type"))
    assertEquals("pointer-request-1", response.getString("requestID"))
    assertEquals(4, payload.length())
    assertEquals("runner-1", payload.getString("runnerInstanceID"))
    assertEquals(gestureID, payload.getString("gestureID"))
    assertEquals(2L, payload.getLong("sequence"))
    assertEquals("moved", payload.getString("phase"))
  }

  @Test
  fun `pointer protocol rejects malformed identity sequence phase point and unknown fields`() {
    val valid = JSONObject()
      .put("gestureID", "gesture-1")
      .put("sequence", 1L)
      .put("phase", "began")
      .put("point", JSONObject().put("x", 0.5).put("y", 0.5))
    val malformed = listOf(
      JSONObject(valid.toString()).put("gestureID", ""),
      JSONObject(valid.toString()).put(
        "gestureID",
        "x".repeat(RunnerProtocol.MAXIMUM_GESTURE_ID_BYTES + 1),
      ),
      JSONObject(valid.toString()).put("sequence", 0),
      JSONObject(valid.toString()).put("sequence", 1.5),
      JSONObject(valid.toString()).put("phase", "hovered"),
      JSONObject(valid.toString()).put("point", JSONObject().put("x", -0.01).put("y", 0.5)),
      JSONObject(valid.toString()).put("unknown", true),
      JSONObject(valid.toString()).put("point", JSONObject.NULL),
    )

    malformed.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(
          RunnerProtocol.POINTER_PERFORM,
          requestID = "bad-pointer-$index",
          payload = payload,
        ).toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.pointerRequest() }
    }
  }

  @Test
  fun `tool protocol decodes strict accessibility and clipboard requests`() {
    val tree = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.ACCESSIBILITY_TREE,
        requestID = "tree-1",
        payload = accessibilityLimits(),
      ).toString().toByteArray(Charsets.UTF_8),
    ).accessibilityTreeRequest()
    assertEquals(RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES, tree.maximumNodeCount)
    assertEquals(RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH, tree.maximumDepth)

    val hit = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.ACCESSIBILITY_HIT_TEST,
        requestID = "hit-1",
        payload = accessibilityLimits().put("x", 0.25).put("y", 0.75),
      ).toString().toByteArray(Charsets.UTF_8),
    ).accessibilityHitTestRequest()
    assertEquals(0.25, hit.point.x, 0.0)
    assertEquals(0.75, hit.point.y, 0.0)

    val clipboardText = "Olá 🌎\u0000\n"
    val write = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.CLIPBOARD_WRITE,
        requestID = "clipboard-1",
        payload = JSONObject().put("textBase64", RunnerClipboardCodec.encode(clipboardText)),
      ).toString().toByteArray(Charsets.UTF_8),
    ).clipboardWriteRequest()
    assertEquals(clipboardText, write)

    IncomingRunnerMessage.decode(
      incoming(RunnerProtocol.CLIPBOARD_READ, requestID = "clipboard-2")
        .toString().toByteArray(Charsets.UTF_8),
    ).requireEmptyPayload(RunnerProtocol.CLIPBOARD_READ)

    IncomingRunnerMessage.decode(
      incoming(RunnerProtocol.CLIPBOARD_SUPPORT, requestID = "clipboard-support-1")
        .toString().toByteArray(Charsets.UTF_8),
    ).requireEmptyPayload(RunnerProtocol.CLIPBOARD_SUPPORT)

    val supportResult = RunnerMessages.clipboardSupportResult(
      requestID = "clipboard-support-1",
      runnerInstanceID = "runner-1",
      support = RunnerClipboardSupportPayload(read = true, write = false),
    )
    assertEquals(RunnerProtocol.CLIPBOARD_SUPPORT_RESULT, supportResult.getString("type"))
    assertEquals(RunnerProtocol.MINOR, supportResult.getJSONObject("version").getInt("minor"))
    val supportPayload = supportResult.getJSONObject("payload")
    assertEquals(3, supportPayload.length())
    assertEquals("runner-1", supportPayload.getString("runnerInstanceID"))
    assertTrue(supportPayload.getBoolean("read"))
    assertTrue(!supportPayload.getBoolean("write"))
  }

  @Test
  fun `regional subscribe takes an empty payload and the push has no request ID`() {
    IncomingRunnerMessage.decode(
      incoming(RunnerProtocol.REGIONAL_SUBSCRIBE, requestID = "regional-1")
        .toString().toByteArray(Charsets.UTF_8),
    ).requireEmptyPayload(RunnerProtocol.REGIONAL_SUBSCRIBE)

    val subscribed = RunnerMessages.regionalSubscribed("regional-1", "runner-1")
    assertEquals(RunnerProtocol.REGIONAL_SUBSCRIBED, subscribed.getString("type"))
    assertEquals("regional-1", subscribed.getString("requestID"))

    val changed = RunnerMessages.regionalChanged("runner-1")
    assertEquals(RunnerProtocol.REGIONAL_CHANGED, changed.getString("type"))
    assertTrue(!changed.has("requestID"))
    assertEquals("runner-1", changed.getJSONObject("payload").getString("runnerInstanceID"))
  }

  @Test
  fun `settings subscribe takes an empty payload and the push has no request ID`() {
    IncomingRunnerMessage.decode(
      incoming(RunnerProtocol.SETTINGS_SUBSCRIBE, requestID = "settings-1")
        .toString().toByteArray(Charsets.UTF_8),
    ).requireEmptyPayload(RunnerProtocol.SETTINGS_SUBSCRIBE)

    val subscribed = RunnerMessages.settingsSubscribed("settings-1", "runner-1")
    assertEquals(RunnerProtocol.SETTINGS_SUBSCRIBED, subscribed.getString("type"))
    assertEquals("settings-1", subscribed.getString("requestID"))

    val changed = RunnerMessages.settingsChanged("runner-1")
    assertEquals(RunnerProtocol.SETTINGS_CHANGED, changed.getString("type"))
    assertTrue(!changed.has("requestID"))
    assertEquals("runner-1", changed.getJSONObject("payload").getString("runnerInstanceID"))
  }

  @Test
  fun `settings source keeps the watched keys and any change without a key`() {
    assertTrue(RunnerSettingsChangeSource.isWatched("font_scale"))
    assertTrue(RunnerSettingsChangeSource.isWatched("enabled_accessibility_services"))
    assertTrue(RunnerSettingsChangeSource.isWatched("accelerometer_rotation"))
    assertTrue(RunnerSettingsChangeSource.isWatched("user_rotation"))
    assertTrue(RunnerSettingsChangeSource.isWatched("secure"))
    assertTrue(RunnerSettingsChangeSource.isWatched(null))
    assertTrue(!RunnerSettingsChangeSource.isWatched("screen_brightness"))
  }

  @Test
  fun `hinge location and screen reader subscribes take an empty payload and their pushes have no request ID`() {
    val cases = listOf(
      Triple(RunnerProtocol.HINGE_SUBSCRIBE, RunnerMessages.hingeSubscribed("r-1", "runner-1"), RunnerMessages.hingeChanged("runner-1")),
      Triple(RunnerProtocol.LOCATION_SUBSCRIBE, RunnerMessages.locationSubscribed("r-1", "runner-1"), RunnerMessages.locationChanged("runner-1")),
      Triple(
        RunnerProtocol.SCREEN_READER_SUBSCRIBE,
        RunnerMessages.screenReaderSubscribed("r-1", "runner-1"),
        RunnerMessages.screenReaderChanged("runner-1"),
      ),
    )
    for ((subscribe, subscribed, changed) in cases) {
      IncomingRunnerMessage.decode(
        incoming(subscribe, requestID = "r-1").toString().toByteArray(Charsets.UTF_8),
      ).requireEmptyPayload(subscribe)
      assertEquals(subscribe.removeSuffix(".subscribe") + ".subscribed", subscribed.getString("type"))
      assertEquals("r-1", subscribed.getString("requestID"))
      assertEquals(subscribe.removeSuffix(".subscribe") + ".changed", changed.getString("type"))
      assertTrue(!changed.has("requestID"))
      assertEquals("runner-1", changed.getJSONObject("payload").getString("runnerInstanceID"))
    }
  }

  @Test
  fun `hinge source signals a move of at least the minimum`() {
    assertTrue(!RunnerHingeChangeSource.isChange(90f, 90.5f, 1f))
    assertTrue(RunnerHingeChangeSource.isChange(90f, 91f, 1f))
    assertTrue(RunnerHingeChangeSource.isChange(91f, 90f, 1f))
  }

  @Test
  fun `screen reader journal tells its listener about new entries`() {
    var told = 0
    RunnerScreenReaderJournal.setListener { told += 1 }
    try {
      RunnerScreenReaderJournal.recordUtterance("Hello", null)
      assertEquals(1, told)
    } finally {
      RunnerScreenReaderJournal.setListener(null)
    }
    RunnerScreenReaderJournal.recordUtterance("Quiet", null)
    assertEquals(1, told)
  }

  @Test
  fun `tool protocol rejects relaxed limits unknown fields and malformed points`() {
    listOf(
      incoming(
        RunnerProtocol.ACCESSIBILITY_TREE,
        requestID = "bad-1",
        payload = accessibilityLimits().put("maximumNodeCount", 3_001),
      ) to RunnerProtocol.ACCESSIBILITY_TREE,
      incoming(
        RunnerProtocol.ACCESSIBILITY_TREE,
        requestID = "bad-2",
        payload = accessibilityLimits().put("unknown", true),
      ) to RunnerProtocol.ACCESSIBILITY_TREE,
    ).forEach { (frame, _) ->
      val message = IncomingRunnerMessage.decode(frame.toString().toByteArray(Charsets.UTF_8))
      assertThrows(RunnerProtocolException::class.java) { message.accessibilityTreeRequest() }
    }

    val invalidPoint = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.ACCESSIBILITY_HIT_TEST,
        requestID = "bad-hit",
        payload = accessibilityLimits().put("x", -0.01).put("y", 0.5),
      ).toString().toByteArray(Charsets.UTF_8),
    )
    assertThrows(RunnerProtocolException::class.java) {
      invalidPoint.accessibilityHitTestRequest()
    }

    val nonEmptyRead = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.CLIPBOARD_READ,
        requestID = "bad-read",
        payload = JSONObject().put("text", "forbidden"),
      ).toString().toByteArray(Charsets.UTF_8),
    )
    assertThrows(RunnerProtocolException::class.java) {
      nonEmptyRead.requireEmptyPayload(RunnerProtocol.CLIPBOARD_READ)
    }

    val nonEmptySupport = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.CLIPBOARD_SUPPORT,
        requestID = "bad-support",
        payload = JSONObject().put("sdkInt", 31),
      ).toString().toByteArray(Charsets.UTF_8),
    )
    assertThrows(RunnerProtocolException::class.java) {
      nonEmptySupport.requireEmptyPayload(RunnerProtocol.CLIPBOARD_SUPPORT)
    }
  }

  @Test
  fun `regional locales write request is strict and results carry the languages`() {
    val write = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.REGIONAL_LOCALES_WRITE,
        requestID = "locale-1",
        payload = JSONObject().put("languages", org.json.JSONArray(listOf("pt-BR", "en-US"))),
      ).toString().toByteArray(Charsets.UTF_8),
    ).regionalLocalesWriteRequest()
    assertEquals(listOf("pt-BR", "en-US"), write)

    val invalidPayloads = listOf(
      JSONObject().put("languages", org.json.JSONArray()),
      JSONObject().put("languages", org.json.JSONArray(listOf("pt BR"))),
      JSONObject().put("languages", org.json.JSONArray(List(17) { "en" })),
      JSONObject().put("languages", org.json.JSONArray(listOf("en"))).put("extra", 1),
      JSONObject(),
    )
    invalidPayloads.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(
          RunnerProtocol.REGIONAL_LOCALES_WRITE,
          requestID = "bad-locale-$index",
          payload = payload,
        ).toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.regionalLocalesWriteRequest() }
    }

    val nonEmptyRead = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.REGIONAL_LOCALES_READ,
        requestID = "bad-locale-read",
        payload = JSONObject().put("languages", "x"),
      ).toString().toByteArray(Charsets.UTF_8),
    )
    assertThrows(RunnerProtocolException::class.java) {
      nonEmptyRead.requireEmptyPayload(RunnerProtocol.REGIONAL_LOCALES_READ)
    }

    val result = RunnerMessages.regionalLocalesReadResult("locale-1", "runner-1", listOf("pt-BR"))
    assertEquals(RunnerProtocol.REGIONAL_LOCALES_READ_RESULT, result.getString("type"))
    assertEquals(
      "pt-BR",
      result.getJSONObject("payload").getJSONArray("languages").getString(0),
    )
  }

  @Test
  fun `supported regional lists drop extensions, private-use regions and bare duplicates and answer strictly`() {
    assertEquals(
      listOf("ar-AE", "en-US", "eu", "pt-BR", "sq-XK", "sr-Latn"),
      RunnerRegionalSupportCodec.filterLanguages(
        listOf(
          "pt-BR", "ar-AE-u-nu-arab", "en-XA", "ar-XB", "en-XM", "en-US", "", "ar-AE", "pt-BR", "pt", "en", "eu",
          "sq-XK", "sr", "sr-Latn",
        ),
      ),
    )
    val nonEmpty = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.REGIONAL_SUPPORTED_READ,
        requestID = "supported-bad",
        payload = JSONObject().put("x", 1),
      ).toString().toByteArray(Charsets.UTF_8),
    )
    assertThrows(RunnerProtocolException::class.java) {
      nonEmpty.requireEmptyPayload(RunnerProtocol.REGIONAL_SUPPORTED_READ)
    }
    val result = RunnerMessages.regionalSupportedReadResult(
      "supported-1",
      "runner-1",
      RunnerRegionalSupported(listOf("pt-BR"), listOf("America/Sao_Paulo")),
    )
    assertEquals(RunnerProtocol.REGIONAL_SUPPORTED_READ_RESULT, result.getString("type"))
    val payload = result.getJSONObject("payload")
    assertEquals("pt-BR", payload.getJSONArray("languages").getString(0))
    assertEquals("America/Sao_Paulo", payload.getJSONArray("timeZones").getString(0))
  }

  @Test
  fun `persistent service performs handshake ping and shutdown on one connection`() {
    val configuration = configuration()
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val serviceThread = Thread {
      try {
        service(configuration).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    serviceThread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))

    Socket("127.0.0.1", readyPort.get()).use { socket ->
      socket.soTimeout = 5_000
      val handshake = JSONObject(
        RunnerFrameCodec.read(socket.getInputStream()).toString(Charsets.UTF_8),
      )
      assertEquals(RunnerProtocol.HANDSHAKE, handshake.getString("type"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        RunnerTestHandshake.accepted(handshake, nonce = "nonce-1"),
      )
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-1"),
      )
      val pong = JSONObject(RunnerFrameCodec.read(socket.getInputStream()).toString(Charsets.UTF_8))
      assertEquals(RunnerProtocol.PONG, pong.getString("type"))
      assertEquals("ping-1", pong.getString("requestID"))
      assertEquals("runner-1", pong.getJSONObject("payload").getString("runnerInstanceID"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-1"),
      )
      val closing = JSONObject(
        RunnerFrameCodec.read(socket.getInputStream()).toString(Charsets.UTF_8),
      )
      assertEquals(RunnerProtocol.CLOSING, closing.getString("type"))
      assertEquals("shutdown-1", closing.getString("requestID"))
    }

    serviceThread.join(5_000)
    assertTrue(!serviceThread.isAlive)
    assertNull(failure.get())
  }

  @Test
  fun `a peer whose first frame is not accepted is refused and the host is still served`() {
    val harness = startService()
    Socket("127.0.0.1", harness.port).use { intruder ->
      intruder.soTimeout = 5_000
      readJson(intruder)
      RunnerFrameCodec.write(
        intruder.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "too-early"),
      )
      assertRefused(intruder)
    }
    serveHost(harness.port)
    harness.joinCleanly()
  }

  @Test
  fun `a peer with a wrong proof is refused and the host is still served`() {
    val harness = startService()
    Socket("127.0.0.1", harness.port).use { intruder ->
      intruder.soTimeout = 5_000
      val handshake = readJson(intruder)
      // Same shape, but computed from a secret the intruder guessed.
      RunnerFrameCodec.write(
        intruder.getOutputStream(),
        RunnerTestHandshake.accepted(handshake, secret = ByteArray(32) { 0x55 }, nonce = "nonce-1"),
      )
      assertRefused(intruder)
    }
    Socket("127.0.0.1", harness.port).use { intruder ->
      intruder.soTimeout = 5_000
      val handshake = readJson(intruder)
      // The right secret but another connection's nonce: a replayed proof is not enough.
      RunnerFrameCodec.write(
        intruder.getOutputStream(),
        RunnerTestHandshake.accepted(handshake, nonce = "another-nonce"),
      )
      assertRefused(intruder)
    }
    Socket("127.0.0.1", harness.port).use { intruder ->
      intruder.soTimeout = 5_000
      readJson(intruder)
      RunnerFrameCodec.write(
        intruder.getOutputStream(),
        incoming(RunnerProtocol.ACCEPTED, payload = JSONObject().put("proof", "not base64 !!")),
      )
      assertRefused(intruder)
    }
    Socket("127.0.0.1", harness.port).use { intruder ->
      intruder.soTimeout = 5_000
      readJson(intruder)
      RunnerFrameCodec.write(intruder.getOutputStream(), incoming(RunnerProtocol.ACCEPTED))
      assertRefused(intruder)
    }
    serveHost(harness.port)
    harness.joinCleanly()
  }

  @Test
  fun `every connection gets a fresh challenge and a proof for one cannot answer another`() {
    val harness = startService()
    val first = Socket("127.0.0.1", harness.port)
    val second = Socket("127.0.0.1", harness.port)
    first.use { firstSocket ->
      second.use { secondSocket ->
        firstSocket.soTimeout = 5_000
        secondSocket.soTimeout = 5_000
        val firstHandshake = readJson(firstSocket)
        val firstChallenge = challenge(firstHandshake)
        assertTrue(Base64.getDecoder().decode(firstChallenge).size >= 16)
        // The Runner serves one connection at a time: the proof of the first is refused on the second.
        RunnerFrameCodec.write(
          firstSocket.getOutputStream(),
          RunnerTestHandshake.accepted(firstHandshake, secret = ByteArray(32) { 0x01 }, nonce = "nonce-1"),
        )
        assertRefused(firstSocket)
        val secondHandshake = readJson(secondSocket)
        assertTrue(firstChallenge != challenge(secondHandshake))
        RunnerFrameCodec.write(
          secondSocket.getOutputStream(),
          RunnerTestHandshake.accepted(firstHandshake, nonce = "nonce-1"),
        )
        assertRefused(secondSocket)
      }
    }
    serveHost(harness.port)
    harness.joinCleanly()
  }

  @Test
  fun `a mute peer is dropped after the authentication timeout and the host is still served`() {
    val harness = startService(authenticationTimeoutMilliseconds = 200)
    Socket("127.0.0.1", harness.port).use { mute ->
      mute.soTimeout = 5_000
      readJson(mute)
      // Sends nothing: the Runner must give up on its own.
      assertRefused(mute)
    }
    serveHost(harness.port)
    harness.joinCleanly()
  }

  @Test
  fun `the service gives up after too many refused connections`() {
    val harness = startService(maximumRefusedConnections = 3)
    repeat(3) {
      Socket("127.0.0.1", harness.port).use { intruder ->
        intruder.soTimeout = 5_000
        readJson(intruder)
        RunnerFrameCodec.write(intruder.getOutputStream(), incoming(RunnerProtocol.ACCEPTED))
        assertRefused(intruder)
      }
    }
    harness.thread.join(5_000)
    assertTrue(!harness.thread.isAlive)
    assertTrue(harness.failure.get() is RunnerProtocolException)
  }

  @Test
  fun `output requests preserve the session after a semantic error`() {
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val serviceThread = Thread {
      try {
        service(configuration(), outputService = FakeOutputService).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    serviceThread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))

    Socket("127.0.0.1", readyPort.get()).use { socket ->
      socket.soTimeout = 5_000
      authenticate(socket)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.CLIPBOARD_SUPPORT, requestID = "support-1"),
      )
      val support = readJson(socket)
      assertEquals(RunnerProtocol.CLIPBOARD_SUPPORT_RESULT, support.getString("type"))
      assertEquals("support-1", support.getString("requestID"))
      assertEquals("runner-1", support.getJSONObject("payload").getString("runnerInstanceID"))
      assertTrue(!support.getJSONObject("payload").getBoolean("read"))
      assertTrue(!support.getJSONObject("payload").getBoolean("write"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SCREEN_GET, requestID = "screen-1"),
      )
      val screen = readJson(socket)
      assertEquals(RunnerProtocol.SCREEN, screen.getString("type"))
      assertEquals("screen-1", screen.getString("requestID"))
      assertEquals(2.0, screen.getJSONObject("payload").getJSONObject("geometry").getDouble("scale"), 0.0)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.PERCEPTION_SNAPSHOT,
          requestID = "perception-1",
          payload = JSONObject().put("applicationID", "com.example.target"),
        ),
      )
      val perception = readJson(socket)
      assertEquals(RunnerProtocol.PERCEPTION_SNAPSHOT_RESULT, perception.getString("type"))
      assertEquals("perception-1", perception.getString("requestID"))
      assertEquals(1, perception.getJSONObject("payload").getJSONArray("nodes").length())

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.PERCEPTION_SNAPSHOT,
          requestID = "perception-bad",
          payload = JSONObject().put("applicationID", "bad"),
        ),
      )
      val error = readJson(socket)
      assertEquals(RunnerProtocol.ERROR, error.getString("type"))
      assertEquals("invalid_argument", error.getJSONObject("payload").getString("code"))

      // The error is request-level, so the authenticated connection remains usable.
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-after-error"),
      )
      assertEquals(RunnerProtocol.PONG, readJson(socket).getString("type"))
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-1"),
      )
      assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
    }

    serviceThread.join(5_000)
    assertTrue(!serviceThread.isAlive)
    assertNull(failure.get())
  }

  @Test
  fun `tool requests share one authenticated persistent connection`() {
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val tools = FakeToolService()
    val serviceThread = Thread {
      try {
        service(configuration(), toolService = tools).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    serviceThread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))

    Socket("127.0.0.1", readyPort.get()).use { socket ->
      socket.soTimeout = 5_000
      authenticate(socket)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.CLIPBOARD_SUPPORT, requestID = "support-tools"),
      )
      val support = readJson(socket)
      assertTrue(support.getJSONObject("payload").getBoolean("read"))
      assertTrue(support.getJSONObject("payload").getBoolean("write"))
      assertEquals(0, tools.clipboardReadCount)
      assertEquals(0, tools.clipboardWriteCount)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.ACCESSIBILITY_TREE,
          requestID = "tree-1",
          payload = accessibilityLimits(),
        ),
      )
      val tree = readJson(socket)
      assertEquals(RunnerProtocol.ACCESSIBILITY_TREE_RESULT, tree.getString("type"))
      assertEquals("Root", tree.getJSONObject("payload").getJSONArray("nodes")
        .getJSONObject(0).getString("label"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.ACCESSIBILITY_HIT_TEST,
          requestID = "hit-1",
          payload = accessibilityLimits().put("x", 0.5).put("y", 0.5),
        ),
      )
      val hit = readJson(socket)
      assertEquals(RunnerProtocol.ACCESSIBILITY_HIT_TEST_RESULT, hit.getString("type"))
      assertEquals(0, hit.getJSONObject("payload").getJSONObject("node").getInt("index"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.CLIPBOARD_READ, requestID = "read-1"),
      )
      val read = readJson(socket)
      assertEquals(RunnerProtocol.CLIPBOARD_READ_RESULT, read.getString("type"))
      assertEquals(
        "from clipboard",
        RunnerClipboardCodec.decode(read.getJSONObject("payload").getString("textBase64")),
      )

      val written = "write 🌎"
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.CLIPBOARD_WRITE,
          requestID = "write-1",
          payload = JSONObject().put("textBase64", RunnerClipboardCodec.encode(written)),
        ),
        RunnerProtocol.MAXIMUM_TOOL_BYTES,
      )
      val write = readJson(socket)
      assertEquals(RunnerProtocol.CLIPBOARD_WRITE_RESULT, write.getString("type"))
      assertEquals(written.toByteArray(Charsets.UTF_8).size,
        write.getJSONObject("payload").getInt("byteCount"))
      assertEquals(written, tools.lastWritten)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-tools"),
      )
      assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
    }

    serviceThread.join(5_000)
    assertTrue(!serviceThread.isAlive)
    assertNull(failure.get())
  }

  @Test
  fun `fused mock set reaches the tool service and the connection end leaves mock mode`() {
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val tools = FakeToolService()
    val serviceThread = Thread {
      try {
        service(configuration(), toolService = tools).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    serviceThread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))

    Socket("127.0.0.1", readyPort.get()).use { socket ->
      socket.soTimeout = 5_000
      authenticate(socket)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.LOCATION_FUSED_MOCK_SET,
          requestID = "fused-1",
          payload = JSONObject().put("latitude", -23.55).put("longitude", -46.63),
        ),
      )
      val set = readJson(socket)
      assertEquals(RunnerProtocol.LOCATION_FUSED_MOCK_SET_RESULT, set.getString("type"))
      assertTrue(set.getJSONObject("payload").getBoolean("active"))
      assertEquals(listOf(-23.55 to -46.63), tools.fusedMockSets)
      assertEquals(0, tools.fusedMockClears)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-fused"),
      )
      assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
    }

    serviceThread.join(5_000)
    assertTrue(!serviceThread.isAlive)
    assertNull(failure.get())
    // No explicit clear: the connection ending must not leave the fused provider on the place.
    assertEquals(1, tools.fusedMockClears)
  }

  @Test
  fun `fused mock set request is strict about its coordinates`() {
    val set = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.LOCATION_FUSED_MOCK_SET,
        requestID = "fused-ok",
        payload = JSONObject().put("latitude", -23.55).put("longitude", -46.63),
      ).toString().toByteArray(Charsets.UTF_8),
    ).locationFusedMockSetRequest()
    assertEquals(-23.55 to -46.63, set)

    val invalidPayloads = listOf(
      JSONObject().put("latitude", 91).put("longitude", 0),
      JSONObject().put("latitude", 0).put("longitude", -181),
      JSONObject().put("latitude", "0").put("longitude", 0),
      JSONObject().put("latitude", 0),
      JSONObject().put("latitude", 0).put("longitude", 0).put("accuracy", 1),
    )
    invalidPayloads.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(
          RunnerProtocol.LOCATION_FUSED_MOCK_SET,
          requestID = "bad-fused-$index",
          payload = payload,
        ).toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.locationFusedMockSetRequest() }
    }
  }

  @Test
  fun `microphone set request is strict about the app, length, loop and live`() {
    val set = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.MICROPHONE_SET,
        requestID = "mic-ok",
        payload = JSONObject().put("packageName", "com.example.app").put("audioBytes", 3840).put("loop", true)
          .put("live", false),
      ).toString().toByteArray(Charsets.UTF_8),
    ).microphoneSetRequest()
    assertEquals(RunnerMicrophoneSetRequest("com.example.app", 3840, true, false), set)
    val live = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.MICROPHONE_SET,
        requestID = "mic-live",
        payload = JSONObject().put("packageName", "com.example.app").put("audioBytes", 0).put("loop", false)
          .put("live", true),
      ).toString().toByteArray(Charsets.UTF_8),
    ).microphoneSetRequest()
    assertEquals(RunnerMicrophoneSetRequest("com.example.app", 0, false, true), live)

    val invalidPayloads = listOf(
      JSONObject().put("packageName", "not a package").put("audioBytes", 0).put("loop", false).put("live", false),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 3).put("loop", false).put("live", false),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", -2).put("loop", false).put("live", false),
      JSONObject().put("packageName", "com.example.app")
        .put("audioBytes", RunnerMicrophone.MAXIMUM_AUDIO_BYTES + 2).put("loop", false).put("live", false),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 0).put("loop", "yes").put("live", false),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 0),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 0).put("loop", false).put("live", false)
        .put("path", "/x"),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 0).put("loop", false),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 2).put("loop", false).put("live", true),
      JSONObject().put("packageName", "com.example.app").put("audioBytes", 0).put("loop", true).put("live", true),
    )
    invalidPayloads.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(RunnerProtocol.MICROPHONE_SET, requestID = "bad-mic-$index", payload = payload)
          .toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.microphoneSetRequest() }
    }
  }

  @Test
  fun `microphone audio chunk is base64 of an even, bounded byte count`() {
    val chunk = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.MICROPHONE_AUDIO,
        requestID = "chunk-ok",
        payload = JSONObject().put("offset", 4).put("audioBase64", "AAECAw=="),
      ).toString().toByteArray(Charsets.UTF_8),
    ).microphoneAudioRequest()
    assertEquals(4, chunk.first)
    assertEquals(listOf<Byte>(0, 1, 2, 3), chunk.second.toList())

    val invalidPayloads = listOf(
      JSONObject().put("offset", -1).put("audioBase64", "AAE="),
      JSONObject().put("offset", 0).put("audioBase64", "AA=="),
      JSONObject().put("offset", 0).put("audioBase64", ""),
      JSONObject().put("offset", 0).put("audioBase64", "not base64!"),
      JSONObject().put("offset", 0),
      JSONObject().put("offset", 0).put("audioBase64", "AAE=").put("loop", true),
    )
    invalidPayloads.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(RunnerProtocol.MICROPHONE_AUDIO, requestID = "bad-chunk-$index", payload = payload)
          .toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.microphoneAudioRequest() }
    }
  }

  @Test
  fun `microphone stream chunk is base64 of an even, bounded byte count`() {
    val chunk = IncomingRunnerMessage.decode(
      incoming(
        RunnerProtocol.MICROPHONE_STREAM,
        requestID = "stream-ok",
        payload = JSONObject().put("audioBase64", "AAECAw=="),
      ).toString().toByteArray(Charsets.UTF_8),
    ).microphoneStreamRequest()
    assertEquals(listOf<Byte>(0, 1, 2, 3), chunk.toList())

    val invalidPayloads = listOf(
      JSONObject().put("audioBase64", "AA=="),
      JSONObject().put("audioBase64", ""),
      JSONObject().put("audioBase64", "not base64!"),
      JSONObject(),
      JSONObject().put("offset", 0).put("audioBase64", "AAE="),
    )
    invalidPayloads.forEachIndexed { index, payload ->
      val message = IncomingRunnerMessage.decode(
        incoming(RunnerProtocol.MICROPHONE_STREAM, requestID = "bad-stream-$index", payload = payload)
          .toString().toByteArray(Charsets.UTF_8),
      )
      assertThrows(RunnerProtocolException::class.java) { message.microphoneStreamRequest() }
    }
  }

  @Test
  fun `legacy service rejects clipboard write before invoking the tool backend`() {
    val configuration = configuration()
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val tools = FakeToolService()
    val serviceThread = Thread {
      try {
        service(configuration, toolService = tools, androidSDKInt = 30).run { port ->
          readyPort.set(port)
          ready.countDown()
        }
      } catch (error: Throwable) {
        failure.set(error)
      }
    }
    serviceThread.start()
    assertTrue(ready.await(5, TimeUnit.SECONDS))

    Socket("127.0.0.1", readyPort.get()).use { socket ->
      socket.soTimeout = 5_000
      authenticate(socket)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.CLIPBOARD_SUPPORT, requestID = "support-legacy"),
      )
      val support = readJson(socket).getJSONObject("payload")
      assertTrue(support.getBoolean("read"))
      assertTrue(!support.getBoolean("write"))

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(
          RunnerProtocol.CLIPBOARD_WRITE,
          requestID = "write-legacy",
          payload = JSONObject().put("textBase64", RunnerClipboardCodec.encode("secret")),
        ),
        RunnerProtocol.MAXIMUM_TOOL_BYTES,
      )
      val rejection = readJson(socket)
      assertEquals(RunnerProtocol.ERROR, rejection.getString("type"))
      assertEquals(
        RunnerCommandError.CAPABILITY_UNAVAILABLE,
        rejection.getJSONObject("payload").getString("code"),
      )
      assertEquals(0, tools.clipboardWriteCount)
      assertNull(tools.lastWritten)

      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-legacy"),
      )
      assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
    }

    serviceThread.join(5_000)
    assertTrue(!serviceThread.isAlive)
    assertNull(failure.get())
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

  /** Reads the Runner handshake and answers with the host's proof, like the real adapter. */
  private fun authenticate(socket: Socket) {
    val handshake = readJson(socket)
    RunnerFrameCodec.write(
      socket.getOutputStream(),
      RunnerTestHandshake.accepted(handshake, nonce = "nonce-1"),
    )
  }

  private class ServiceHarness(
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

  private fun startService(
    authenticationTimeoutMilliseconds: Int = 5_000,
    maximumRefusedConnections: Int = 32,
  ): ServiceHarness {
    val readyPort = AtomicInteger(-1)
    val ready = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>()
    val thread = Thread {
      try {
        RunnerService(
          configuration = configuration(),
          runnerInstanceID = "runner-1",
          listenerFactory = { ServerSocket(0, 16, InetAddress.getByName("127.0.0.1")) },
          androidSDKInt = 31,
          authenticationTimeoutMilliseconds = authenticationTimeoutMilliseconds,
          maximumRefusedConnections = maximumRefusedConnections,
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

  /** A legitimate host: authenticates, pings, shuts down. */
  private fun serveHost(port: Int) {
    Socket("127.0.0.1", port).use { socket ->
      socket.soTimeout = 5_000
      authenticate(socket)
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.PING, requestID = "ping-host"),
      )
      assertEquals(RunnerProtocol.PONG, readJson(socket).getString("type"))
      RunnerFrameCodec.write(
        socket.getOutputStream(),
        incoming(RunnerProtocol.SHUTDOWN, requestID = "shutdown-host"),
      )
      assertEquals(RunnerProtocol.CLOSING, readJson(socket).getString("type"))
    }
  }

  private fun challenge(handshake: JSONObject): String =
    handshake.getJSONObject("payload").getJSONObject("claims").getString("runnerChallenge")

  /** The Runner closed this peer: the next read ends the stream without a frame. */
  private fun assertRefused(socket: Socket) {
    assertThrows(RunnerProtocolException::class.java) {
      RunnerFrameCodec.read(socket.getInputStream())
    }
  }

  private fun readJson(socket: Socket): JSONObject = JSONObject(
    RunnerFrameCodec.read(socket.getInputStream()).toString(Charsets.UTF_8),
  )

  private fun accessibilityLimits(): JSONObject = JSONObject()
    .put("maximumNodeCount", RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES)
    .put("maximumDepth", RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH)

  private fun service(
    configuration: RunnerConfiguration,
    outputService: RunnerOutputService = UnavailableRunnerOutputService,
    toolService: RunnerToolService = UnavailableRunnerToolService,
    androidSDKInt: Int = 31,
  ): RunnerService = RunnerService(
    configuration = configuration,
    runnerInstanceID = "runner-1",
    listenerFactory = { ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")) },
    outputService = outputService,
    toolService = toolService,
    androidSDKInt = androidSDKInt,
  )

  private fun configuration(
    secret: ByteArray = ByteArray(32) { it.toByte() },
    deviceID: String = "android-emulator:Pixel_9",
    buildIdentity: String = BuildConfig.RUNNER_BUILD_IDENTITY,
    generationOrdinal: Long = 1,
  ): RunnerConfiguration = RunnerConfiguration(
    requestedPort = 1,
    secret = secret,
    nonce = "nonce-1",
    daemonBootID = "daemon-boot-1",
    deviceID = deviceID,
    bootIdentity = "boot-1",
    sessionID = "session-1",
    generationOrdinal = generationOrdinal,
    artifactGeneration = BuildConfig.RUNNER_ARTIFACT_GENERATION,
    buildIdentity = buildIdentity,
  )

  private object FakeOutputService : RunnerOutputService {
    private val geometry = RunnerScreenGeometryPayload(
      viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 50.0, 100.0),
      pixelSize = RunnerScreenPixelSizePayload(100, 200),
      scale = 2.0,
      orientation = "portrait",
    )

    override fun screenGeometry(): RunnerScreenGeometryPayload = geometry

    override fun perception(applicationID: String): RunnerPerceptionSnapshotPayload {
      if (applicationID == "bad") {
        throw RunnerCommandError.invalidArgument("bad application")
      }
      return RunnerPerceptionSnapshotPayload(
        applicationID = applicationID,
        geometry = geometry,
        nodes = listOf(
          RunnerPerceptionNodePayload(
            index = 0,
            parentIndex = null,
            role = "application",
            platformRole = "android.app.Application",
            accessibilityIdentifier = applicationID,
            label = null,
            title = null,
            value = null,
            placeholder = null,
            frameInScreenPoints = geometry.viewportInScreenPoints,
            enabled = true,
            focused = null,
            selected = null,
          ),
        ),
        truncated = false,
        truncationReason = null,
      )
    }
  }

  private class FakeToolService : RunnerToolService {
    var lastWritten: String? = null
    var clipboardReadCount = 0
    var clipboardWriteCount = 0

    private val geometry = RunnerScreenGeometryPayload(
      viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 100.0, 100.0),
      pixelSize = RunnerScreenPixelSizePayload(100, 100),
      scale = 1.0,
      orientation = "unknown",
    )

    override fun accessibilityTree(
      limits: RunnerAccessibilityLimitsPayload,
    ): RunnerProjectedAccessibilityTree = RunnerAccessibilityProjection().project(
      geometry,
      listOf(
        RunnerRawAccessibilityNode(
          className = "android.view.View",
          contentDescription = "Root",
          frameInScreenPoints = geometry.viewportInScreenPoints,
          clickable = true,
          accessibilityFocus = true,
          accessibilityOrder = 0,
        ),
      ),
      limits,
    )

    override fun clipboardSupport(sdkInt: Int): RunnerClipboardSupportPayload =
      RunnerClipboardSupportPayload(
        read = true,
        write = RunnerClipboardCommandLine.supportsStreamingWrite(sdkInt),
      )

    override fun readClipboard(): String {
      clipboardReadCount += 1
      return "from clipboard"
    }

    override fun writeClipboard(text: String): Int {
      clipboardWriteCount += 1
      lastWritten = text
      return text.toByteArray(Charsets.UTF_8).size
    }

    override fun readLocales(): List<String> = listOf("pt-BR", "en-US")

    override fun readSupportedRegional(): RunnerRegionalSupported =
      RunnerRegionalSupported(languages = listOf("en-US", "pt-BR"), timeZones = listOf("America/Sao_Paulo"))

    override fun writeLocales(languages: List<String>): List<String> = languages

    val fusedMockSets = mutableListOf<Pair<Double, Double>>()
    var fusedMockClears = 0

    override fun setFusedMockLocation(latitude: Double, longitude: Double): RunnerFusedMockResult {
      fusedMockSets += latitude to longitude
      return RunnerFusedMockResult(active = true)
    }

    override fun clearFusedMockLocation(): RunnerFusedMockResult {
      fusedMockClears += 1
      return RunnerFusedMockResult(active = false)
    }
  }
}
