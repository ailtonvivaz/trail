package app.vivaz.trail.runner

import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerInputModelsTest {
  @Test
  fun `normalized bounds address valid edge pixels`() {
    assertEquals(0f, normalizedAxisInPixels(0.0, 1080))
    assertEquals(539.5f, normalizedAxisInPixels(0.5, 1080))
    assertEquals(1079f, normalizedAxisInPixels(1.0, 1080))
  }

  @Test
  fun `pixel point round trips through observed geometry`() {
    val geometry = geometry(width = 1080, height = 2400)
    val normalized = RunnerNormalizedPointPayload(x = 0.25, y = 0.75)
    val pixels = normalizedPointInPixels(normalized, geometry)
    val roundTrip = pointInNormalizedScreen(pixels, geometry)

    assertEquals(normalized.x, roundTrip.x, 0.001)
    assertEquals(normalized.y, roundTrip.y, 0.001)
  }

  @Test
  fun `fill sizes its delete by the field text and never by a showing hint`() {
    assertEquals(19, fillDeletableLength(rawTextLength = 19, isShowingHintText = false, password = false))
    assertEquals(0, fillDeletableLength(rawTextLength = 12, isShowingHintText = true, password = false))
    assertEquals(0, fillDeletableLength(rawTextLength = null, isShowingHintText = false, password = false))
    // A password's masked text keeps the length; an unexposed one falls back to a bound.
    assertEquals(6, fillDeletableLength(rawTextLength = 6, isShowingHintText = false, password = true))
    assertEquals(
      FILL_UNKNOWN_PASSWORD_LENGTH,
      fillDeletableLength(rawTextLength = null, isShowingHintText = false, password = true),
    )
  }

  @Test
  fun `fill key fallback deletes past the length on both sides of the caret`() {
    // "Florianopolis - FLN" (19) is what the legacy fill left as "Florianopolis - FLGRU".
    assertEquals(19 + FILL_KEY_DELETE_MARGIN, fillKeyDeleteCount(19))
  }

  @Test
  fun `select all must cover the whole text in either direction`() {
    assertTrue(selectionCoversWholeText(0, 10, 10))
    assertTrue(selectionCoversWholeText(10, 0, 10))
    assertFalse(selectionCoversWholeText(0, 9, 10))
    assertFalse(selectionCoversWholeText(10, 10, 10))
    assertFalse(selectionCoversWholeText(-1, -1, 10))
  }

  @Test
  fun `selector matching is conjunctive and text accepts label title or value`() {
    val node = node(identifier = "submit", label = "Continue", text = "Ready", role = "button")

    assertTrue(node.matches(target(identifier = "submit", text = "Continue", role = "button")))
    assertTrue(node.matches(target(identifier = "submit", text = "Ready", role = "button")))
    assertFalse(node.matches(target(identifier = "submit", text = "Continue", role = "text")))
    assertFalse(node.matches(target(identifier = "other", text = "Continue", role = "button")))
  }

  @Test
  fun `a text target reaches an empty field by its hint, as Perception's placeholder`() {
    val field = node(identifier = null, label = null, text = null, role = "textField")
      .copy(placeholder = "E-mail")

    assertTrue(field.matches(target(text = "E-mail", role = "textField")))
    assertFalse(field.copy(password = true).matches(target(text = "E-mail", role = "textField")))
  }

  @Test
  fun `password nodes never match textual selectors`() {
    val password = node(
      identifier = null,
      label = null,
      text = null,
      role = "secureTextField",
      password = true,
    )

    assertFalse(password.matches(target(text = "secret", role = "secureTextField")))
    assertTrue(password.matches(target(role = "secureTextField")))
  }

  @Test
  fun `visible hit bounds intersect the display and preserve an actual center pixel`() {
    val partlyOffscreen = RunnerPixelRect(left = -20, top = 30, right = 80, bottom = 90)
    val display = RunnerPixelRect(left = 0, top = 0, right = 100, bottom = 100)
    val visible = partlyOffscreen.intersect(display)

    assertEquals(RunnerPixelRect(0, 30, 80, 90), visible)
    assertEquals(RunnerPixelPoint(39.5f, 59.5f), visible?.center())
    assertNull(RunnerPixelRect(100, 0, 120, 20).intersect(display))
  }

  @Test
  fun `unicode fallback replaces selection or appends without a valid selection`() {
    assertEquals(
      "Olá 🌎!",
      replacementText("Olá mundo!", 4, 9, "🌎", password = false),
    )
    assertEquals(
      "Olá 🌎",
      replacementText("Olá ", -1, -1, "🌎", password = false),
    )
  }

  @Test
  fun `unicode fallback never treats a visible hint as the field value`() {
    val existing = accessibilityTextForReplacement(
      accessibilityText = "Unicode input",
      isShowingHintText = true,
    )

    assertNull(existing)
    assertEquals(
      "Olá 世界 🚀",
      replacementText(existing, 0, 0, "Olá 世界 🚀", password = false),
    )
  }

  @Test
  fun `password unicode fallback never appends masked accessibility text`() {
    assertEquals(
      "nova senha 🌎",
      replacementText("••••••", 6, 6, "nova senha 🌎", password = true),
    )
  }

  @Test
  fun `application context fence requires an active or focused window for the exact app`() {
    val inactive = RunnerInputWindowSnapshot(
      kind = RunnerObservedWindowKind.APPLICATION,
      applicationID = "app.vivaz.sample",
      active = false,
      focused = false,
    )
    val active = inactive.copy(active = true)
    val focused = inactive.copy(focused = true)

    assertFalse(inactive.provesForeground("app.vivaz.sample"))
    assertTrue(active.provesForeground("app.vivaz.sample"))
    assertTrue(focused.provesForeground("app.vivaz.sample"))
    assertFalse(active.provesForeground("app.vivaz.other"))
    assertFalse(
      active.copy(kind = RunnerObservedWindowKind.SYSTEM).provesForeground("app.vivaz.sample"),
    )
  }

  @Test
  fun `element acknowledgement uses the exact revalidated bounds supplied to dispatch`() {
    val target = target(identifier = "moving-target", role = "button")
    val stale = RunnerPixelRect(10, 20, 110, 80)
    val revalidated = RunnerPixelRect(210, 320, 410, 440)

    val staleResolution = nativeElementResolution(target, stale, scale = 2.0)
    val actualResolution = nativeElementResolution(target, revalidated, scale = 2.0)

    assertEquals(RunnerScreenRectPayload(105.0, 160.0, 100.0, 60.0), actualResolution.frameInScreenPoints)
    assertFalse(staleResolution.frameInScreenPoints == actualResolution.frameInScreenPoints)
  }

  @Test
  fun `target divergence is semantic before mutation and unknown after mutation`() {
    val before = targetDivergence(mutationAttempted = false)
    val after = targetDivergence(mutationAttempted = true)

    assertTrue(before is RunnerCommandError)
    assertEquals(RunnerCommandError.TARGET_NOT_ACTIONABLE, (before as RunnerCommandError).code)
    assertTrue(after is RunnerInputOutcomeUnknownException)
  }

  @Test
  fun `focused input fallback accepts one Compose focus and rejects ambiguity`() {
    val selection = RunnerFocusedInputSelection()

    assertFalse(selection.observe(RunnerInputFocusState(focused = false, editable = true, enabled = true)))
    assertFalse(selection.observe(RunnerInputFocusState(focused = true, editable = false, enabled = true)))
    assertTrue(selection.observe(RunnerInputFocusState(focused = true, editable = true, enabled = true)))
    assertTrue(selection.found)

    val error = assertThrows(RunnerCommandError::class.java) {
      selection.observe(RunnerInputFocusState(focused = true, editable = true, enabled = true))
    }
    assertEquals(RunnerCommandError.TARGET_AMBIGUOUS, error.code)
  }

  @Test
  fun `motion event contract uses a finger and synchronously dispatches every gesture phase`() {
    assertEquals(8L, RunnerMotionEventContract.MINIMUM_KEY_HOLD_MILLISECONDS)
    assertEquals(1, RunnerMotionEventContract.POINTER_COUNT)
    assertEquals(0, RunnerMotionEventContract.VIRTUAL_DEVICE_ID)
    assertEquals(0, RunnerMotionEventContract.POINTER_ID)
    assertEquals(MotionEvent.TOOL_TYPE_FINGER, RunnerMotionEventContract.TOOL_TYPE)
    assertEquals(1.0f, RunnerMotionEventContract.PRESSURE)
    assertEquals(1.0f, RunnerMotionEventContract.pressure(MotionEvent.ACTION_DOWN))
    assertEquals(1.0f, RunnerMotionEventContract.pressure(MotionEvent.ACTION_MOVE))
    assertEquals(0.0f, RunnerMotionEventContract.pressure(MotionEvent.ACTION_UP))
    assertEquals(0.0f, RunnerMotionEventContract.pressure(MotionEvent.ACTION_CANCEL))
    assertEquals(1.0f, RunnerMotionEventContract.SIZE)
    assertEquals(InputDevice.SOURCE_TOUCHSCREEN, RunnerMotionEventContract.SOURCE)
    assertTrue(RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_DOWN))
    assertFalse(RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_MOVE))
    assertTrue(RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_UP))
    assertTrue(RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_CANCEL))
  }

  @Test
  fun `textual press keys use virtual keyboard character events`() {
    assertEquals(' ', RunnerKeyEventContract.textCharacter(KeyEvent.KEYCODE_SPACE))
    assertEquals('\t', RunnerKeyEventContract.textCharacter(KeyEvent.KEYCODE_TAB))
    assertEquals('\n', RunnerKeyEventContract.textCharacter(KeyEvent.KEYCODE_ENTER))
    assertNull(RunnerKeyEventContract.textCharacter(KeyEvent.KEYCODE_HOME))
  }

  @Test
  fun `post tap focus handoff observes a field that appears after bounded attempts`() {
    var now = 1_000L
    var attempts = 0
    val focused = acquireBounded(
      timeoutMilliseconds = 500,
      pollMilliseconds = 10,
      nowMilliseconds = { now },
      sleepMilliseconds = { now += it },
    ) {
      attempts += 1
      if (attempts == 3) "focused-target" else null
    }

    assertEquals("focused-target", focused)
    assertEquals(3, attempts)
    assertEquals(1_020L, now)
  }

  @Test
  fun `swipe sequencing matches the proven oracle frame count and timestamps`() {
    val frames = syntheticMoveFrames(
      movementBaseMilliseconds = 2_000,
      durationMilliseconds = 300,
    )

    // Oracle: frameCount = max(3, round(300 / 16)) = 19; MOVE uses 1..<frameCount.
    assertEquals(18, frames.size)
    assertTrue(frames.all { it.waitForDispatch })
    assertTrue(frames.zipWithNext().all { (left, right) ->
      left.eventTimeMilliseconds < right.eventTimeMilliseconds
    })
    assertEquals(1.0 / 19.0, frames.first().progress, 0.0)
    assertEquals(18.0 / 19.0, frames.last().progress, 0.0)
    assertEquals(2_016L, frames.first().eventTimeMilliseconds)
    assertEquals(2_284L, frames.last().eventTimeMilliseconds)
  }

  @Test
  fun `motion pacing consumes target time once and clamps late event timestamps to now`() {
    var now = 2_000L
    val sleeps = mutableListOf<Long>()
    val clock = { now }
    val sleep = { milliseconds: Long ->
      sleeps += milliseconds
      now += milliseconds
    }

    assertEquals(2_016L, pacedMotionEventTimeMilliseconds(2_016L, clock, sleep))
    assertEquals(listOf(16L), sleeps)

    now = 2_025L
    assertEquals(2_025L, pacedMotionEventTimeMilliseconds(2_020L, clock, sleep))
    assertEquals(listOf(16L), sleeps)
  }

  @Test
  fun `element Unicode selects direct native set text without focus handoff`() {
    assertEquals(
      RunnerElementTextMode.DIRECT_SET_TEXT,
      elementTextMode(hasKeyEvents = false, supportsSetText = true),
    )
    assertEquals(
      RunnerElementTextMode.KEY_EVENTS,
      elementTextMode(hasKeyEvents = true, supportsSetText = true),
    )
    val error = assertThrows(RunnerCommandError::class.java) {
      elementTextMode(hasKeyEvents = false, supportsSetText = false)
    }
    assertEquals(RunnerCommandError.TARGET_NOT_ACTIONABLE, error.code)
  }

  @Test
  fun `a label target matches the Android accessible name, falling back to visible text`() {
    // A permission dialog button: no content description, the label is its text.
    val dialogButton = node(identifier = null, label = null, text = "Only this time", role = "button")
    assertTrue(dialogButton.matches(target(label = "Only this time")))
    assertFalse(dialogButton.matches(target(label = "Only")))

    // A content description is the accessible name and wins over the text.
    val described = node(identifier = null, label = "Help", text = "?", role = "button")
    assertTrue(described.matches(target(label = "Help")))
    assertFalse(described.matches(target(label = "?")))

    // A password never exposes its text as a name.
    val password = node(identifier = null, label = null, text = "secret", role = "secureTextField", password = true)
    assertFalse(password.matches(target(label = "secret")))
  }

  private fun geometry(width: Int, height: Int) = RunnerScreenGeometryPayload(
    viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, width / 2.0, height / 2.0),
    pixelSize = RunnerScreenPixelSizePayload(width, height),
    scale = 2.0,
    orientation = "portrait",
  )

  private fun node(
    identifier: String?,
    label: String?,
    text: String?,
    role: String,
    password: Boolean = false,
  ) = RunnerInputNodeSnapshot(
    accessibilityIdentifier = identifier,
    label = label,
    title = null,
    text = text,
    role = role,
    password = password,
    enabled = true,
    visibleBoundsInPixels = RunnerPixelRect(0, 0, 100, 100),
  )

  private fun target(
    identifier: String? = null,
    text: String? = null,
    role: String? = null,
    label: String? = null,
  ) = RunnerElementTargetPayload(
    accessibilityIdentifier = identifier,
    label = label,
    title = null,
    text = text,
    role = role,
    ordinal = null,
  )

  private class FocusFake(
    var resolvedFocused: Boolean = true,
    var tapped: String? = "tapped-node",
    var idle: Boolean = true,
    var focusedAfterIdle: Boolean = true,
  ) {
    val calls = mutableListOf<String>()
    var idleDone = false

    fun acquire(focusedAtResolution: Boolean): String = acquireTextEntryFocus(
      resolvedNode = "resolved-node",
      focusedAtResolution = focusedAtResolution,
      isFocused = { node ->
        calls += "isFocused($node)"
        if (idleDone) focusedAfterIdle else resolvedFocused
      },
      focusByTap = {
        calls += "tap"
        tapped
      },
      awaitInputIdle = {
        calls += "awaitIdle"
        idleDone = true
        idle
      },
      release = { node -> calls += "release($node)" },
      lostFocus = { throw IllegalStateException("lost") },
      neverFocused = { throw IllegalArgumentException("never") },
      onInputNotIdle = { calls += "notIdle" },
    )
  }

  @Test
  fun `unfocused text target taps, waits for focus, then for a quiet stream, then rechecks focus`() {
    val fake = FocusFake()
    assertEquals("tapped-node", fake.acquire(focusedAtResolution = false))
    assertEquals(listOf("tap", "awaitIdle", "isFocused(tapped-node)"), fake.calls)
  }

  @Test
  fun `focused text target takes the same quiet-stream wait, without a tap`() {
    val fake = FocusFake()
    assertEquals("resolved-node", fake.acquire(focusedAtResolution = true))
    assertEquals(
      listOf("isFocused(resolved-node)", "awaitIdle", "isFocused(resolved-node)"),
      fake.calls,
    )
  }

  @Test
  fun `a field that never takes focus refuses before any idle wait`() {
    val fake = FocusFake(tapped = null)
    assertThrows(IllegalArgumentException::class.java) { fake.acquire(focusedAtResolution = false) }
    assertEquals(listOf("tap"), fake.calls)
  }

  @Test
  fun `a field that lost focus at dispatch refuses without tapping`() {
    val fake = FocusFake(resolvedFocused = false)
    assertThrows(IllegalStateException::class.java) { fake.acquire(focusedAtResolution = true) }
    assertEquals(listOf("isFocused(resolved-node)"), fake.calls)
  }

  @Test
  fun `a field that loses focus during the wait refuses and releases the tapped node`() {
    val fake = FocusFake(focusedAfterIdle = false)
    assertThrows(IllegalStateException::class.java) { fake.acquire(focusedAtResolution = false) }
    assertEquals(
      listOf("tap", "awaitIdle", "isFocused(tapped-node)", "release(tapped-node)"),
      fake.calls,
    )
  }

  @Test
  fun `the resolved node is never released by the focus step`() {
    val fake = FocusFake(focusedAfterIdle = false)
    assertThrows(IllegalStateException::class.java) { fake.acquire(focusedAtResolution = true) }
    assertFalse(fake.calls.any { it.startsWith("release") })
  }

  @Test
  fun `a stream that never goes quiet still types after the bound`() {
    val fake = FocusFake(idle = false)
    assertEquals("tapped-node", fake.acquire(focusedAtResolution = false))
    assertEquals(listOf("tap", "awaitIdle", "notIdle", "isFocused(tapped-node)"), fake.calls)
  }

  private class FillFake(
    val cleared: Boolean = true,
    val idle: Boolean = true,
    val focused: Boolean = true,
  ) {
    val calls = mutableListOf<String>()

    fun run(insertsText: Boolean = true) = fillClearedThenInsert(
      clear = {
        calls += "clear"
        cleared
      },
      insertsText = insertsText,
      awaitInputIdle = {
        calls += "awaitIdle"
        idle
      },
      isFocused = {
        calls += "isFocused"
        focused
      },
      lostFocus = { throw IllegalStateException("lost") },
      onInputNotIdle = { calls += "notIdle" },
      insert = { calls += "insert" },
    )
  }

  @Test
  fun `fill waits for a quiet stream and focus after a clear that changed the field`() {
    val fake = FillFake()
    fake.run()
    assertEquals(listOf("clear", "awaitIdle", "isFocused", "insert"), fake.calls)
  }

  @Test
  fun `fill into an already empty field inserts at once`() {
    val fake = FillFake(cleared = false)
    fake.run()
    assertEquals(listOf("clear", "insert"), fake.calls)
  }

  @Test
  fun `a clear-only fill never waits`() {
    val fake = FillFake()
    fake.run(insertsText = false)
    assertEquals(listOf("clear"), fake.calls)
  }

  @Test
  fun `fill whose field loses focus after the clear inserts nothing`() {
    val fake = FillFake(focused = false)
    assertThrows(IllegalStateException::class.java) { fake.run() }
    assertEquals(listOf("clear", "awaitIdle", "isFocused"), fake.calls)
  }

  @Test
  fun `fill after a clear that never goes quiet still inserts after the bound`() {
    val fake = FillFake(idle = false)
    fake.run()
    assertEquals(listOf("clear", "awaitIdle", "notIdle", "isFocused", "insert"), fake.calls)
  }
}
