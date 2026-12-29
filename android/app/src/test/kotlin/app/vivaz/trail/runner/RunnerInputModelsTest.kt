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
  fun focusedTextCommitPreservesExistingTextAndSelection() {
    val empty = RunnerEditingState("", -1, -1, empty = true)
    val caret = RunnerEditingState("Ada", 3, 3)
    val suffix = RunnerEditingState("Ada!", 3, 4)
    assertTrue(empty.canCommitText("Trail 42"))
    assertTrue(caret.canCommitText(" 42"))
    assertEquals("Ada 42", caret.inserting(" 42", caret))
    assertTrue(suffix.canCommitText(" 42"))
    assertEquals("Ada 42", suffix.inserting(" 42", suffix))
    assertFalse(caret.canCommitText("x"))
    assertFalse(caret.canCommitText("go\n"))
    assertFalse(caret.canCommitText("\tgo"))
    assertFalse(RunnerEditingState("Ada", 1, 1).canCommitText(" 42"))
    assertFalse(RunnerEditingState("Ada", -1, -1).canCommitText(" 42"))
    assertFalse(RunnerEditingState("", -1, -1).canCommitText(" 42"))
    assertThrows(RunnerCommandError::class.java) { caret.inserting(" 42", suffix) }
  }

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
  fun `a target with nothing to touch blames the keyboard only when it is over the target`() {
    val keyboard = RunnerPixelRect(0, 1500, 1080, 2400)
    val under = RunnerPixelRect(40, 2100, 1040, 2250)
    val above = RunnerPixelRect(40, 400, 1040, 550)

    assertTrue(invisibleTargetMessage(under, listOf(keyboard)).startsWith("The on-screen keyboard covers"))
    listOf(
      invisibleTargetMessage(under, emptyList()),
      invisibleTargetMessage(above, listOf(keyboard)),
      invisibleTargetMessage(null, listOf(keyboard)),
    ).forEach { assertTrue(it.contains("a PIN or code field made of boxes")) }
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
  fun aFingerThatLandsLateStillTravelsTheWholePath() {
    val landed = 6_000L
    for (hold in listOf(0L, 500L)) {
      val start = movementStart(downTimeMilliseconds = 1_000, holdMilliseconds = hold, landedMilliseconds = landed)
      val frames = syntheticMoveFrames(start, durationMilliseconds = 700)
      assertEquals("hold=$hold", 0, dueMoveFrame(frames, 0, landed))
      assertEquals("hold=$hold", 0.0, moveProgress(start, 700, landed), 0.0)
    }
    assertEquals(1_500L, movementStart(downTimeMilliseconds = 1_000, holdMilliseconds = 500, landedMilliseconds = 1_500))
  }

  @Test
  fun aLateFrameIsWhereTheFingerIsByThen() {
    assertEquals(0.5, moveProgress(1_000, 700, 1_350), 0.0)
    assertEquals(0.54, moveProgress(1_000, 700, 1_378), 0.0)
    assertEquals(1.0, moveProgress(1_000, 700, 1_900), 0.0)
    for (frame in syntheticMoveFrames(movementBaseMilliseconds = 1_000, durationMilliseconds = 700)) {
      assertEquals(frame.progress, moveProgress(1_000, 700, frame.eventTimeMilliseconds), 0.001)
    }
  }

  @Test
  fun anAppSlowerThanTheFramesGetsFewerOfThemInTheSameTime() {
    val frames = syntheticMoveFrames(movementBaseMilliseconds = 0, durationMilliseconds = 700)
    fun send(millisecondsPerFrame: Long): Pair<List<Int>, Long> {
      var now = 0L
      var next = 0
      val sent = mutableListOf<Int>()
      while (next < frames.size) {
        val due = dueMoveFrame(frames, next, now)
        now = maxOf(now, frames[due].eventTimeMilliseconds) + millisecondsPerFrame
        sent += due
        next = due + 1
      }
      return sent to now
    }

    val (prompt, _) = send(millisecondsPerFrame = 5)
    assertEquals(frames.indices.toList(), prompt)

    val (slow, finishedAt) = send(millisecondsPerFrame = 28)
    assertEquals(frames.lastIndex, slow.last())
    assertTrue("a slow app still gets a path of $slow", slow.size in 20..30)
    assertTrue("finished at $finishedAt", finishedAt <= 700 + 28)

    val (stuck, _) = send(millisecondsPerFrame = 5_000)
    assertEquals(listOf(0, frames.lastIndex), stuck)
  }

  @Test
  fun `directed edits require a unique identifier and a node action even for ASCII`() {
    val field = target(identifier = "field", role = "textField")
    requireDirectedTextAction(field, true)
    for ((candidate, writable) in listOf(
      field to false, field.copy(ordinal = 0) to true, target(role = "textField") to true,
    )) {
      val error = assertThrows(RunnerCommandError::class.java) {
        requireDirectedTextAction(candidate, writable)
      }
      assertEquals(RunnerCommandError.TARGET_NOT_ACTIONABLE, error.code)
    }
  }

  @Test
  fun `a password field is filled whole, never inserted into`() {
    requireInsertableField(password = true, replaces = true)
    requireInsertableField(password = false, replaces = false)
    val error = assertThrows(RunnerCommandError::class.java) {
      requireInsertableField(password = true, replaces = false)
    }
    assertEquals(RunnerCommandError.TARGET_NOT_ACTIONABLE, error.code)
  }

  @Test
  fun `a web field's placeholder comes from the supplemental description when the hint is empty`() {
    assertEquals("Payer name", fieldHint(hint = "", supplement = "Payer name"))
    assertEquals("Payer name", fieldHint(hint = null, supplement = "Payer name"))
    assertEquals("Email", fieldHint(hint = "Email", supplement = "Work address"))
    assertEquals(null, fieldHint(hint = "", supplement = ""))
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

  @Test
  fun `a recycled selector or failed refresh prevents the first edit`() {
    for (focused in listOf("A", "B")) {
      val buffers = mutableMapOf("A" to "old", "B" to "keep")
      assertThrows(RunnerCommandError::class.java) {
        editResolvedField("A", focused, { focused == "B" }, { true }) { buffers[it] = "new" }
      }
      assertEquals(mapOf("A" to "old", "B" to "keep"), buffers)
    }
  }

  @Test
  fun `a focus switch inside the node action cannot redirect text or cause a second write`() {
    val buffers = mutableMapOf("A" to "old", "B" to "keep")
    val writes = mutableListOf<String>()
    var focus = "A"
    assertThrows(RunnerInputOutcomeUnknownException::class.java) {
      editResolvedField("A", focus, { true }, { it == focus }) {
        focus = "B"
        writes += it
        buffers[it] = "new"
      }
    }
    assertEquals(listOf("A"), writes)
    assertEquals(mapOf("A" to "new", "B" to "keep"), buffers)
  }

  @Test
  fun `a field that shows the written text a few frames late is read until it does`() {
    var now = 0L
    val reads = ArrayDeque(listOf("old", "old", "new"))
    val observed = awaitWrittenText(
      before = "old", written = "new", timeoutMilliseconds = 1_000, pollMilliseconds = 16,
      nowMilliseconds = { now }, sleepMilliseconds = { now += it },
    ) { reads.removeFirstOrNull() ?: "new" }
    assertEquals("new", observed)
    assertEquals(32L, now)
  }

  @Test
  fun `a field that keeps its old text after the bound is reported as read`() {
    var now = 0L
    val observed = awaitWrittenText(
      before = "old", written = "new", timeoutMilliseconds = 100, pollMilliseconds = 16,
      nowMilliseconds = { now }, sleepMilliseconds = { now += it },
    ) { "old" }
    assertEquals("old", observed)
    assertEquals(100L, now)
  }

  @Test
  fun `a masked field that already showed the written digits took the write`() {
    var now = 0L
    val observed = awaitWrittenText(
      before = "987.654.321-00", written = "98765432100", timeoutMilliseconds = 1_000, pollMilliseconds = 16,
      nowMilliseconds = { now }, sleepMilliseconds = { now += it },
    ) { "987.654.321-00" }
    assertEquals("987.654.321-00", observed)
    assertEquals(0L, now)
    assertEquals(true, showsWrittenText("987.654.321-00", "98765432100"))
    assertEquals(false, showsWrittenText("987.654.321-00", "11122233344"))
    assertEquals(true, showsWrittenText("", ""))
    assertEquals(false, showsWrittenText("old", ""))
  }

  @Test
  fun `a write of the text the field already had needs no wait, and an unreadable field is null`() {
    var now = 0L
    assertEquals("same", awaitWrittenText("same", "same", 1_000, 16, { now }, { now += it }) { "same" })
    assertEquals(0L, now)
    assertEquals(null, awaitWrittenText("old", "new", 50, 16, { now }, { now += it }) { null })
  }

  @Test
  fun `an editor detached during the action has an unknown outcome`() {
    var attached = true
    assertThrows(RunnerInputOutcomeUnknownException::class.java) {
      editResolvedField("A", "A", { attached }, { true }) { attached = false }
    }
  }

  @Test
  fun `directed insertion refuses a missing or changed selection and concurrent edits`() {
    val selected = RunnerEditingState("abcd", 1, 3)
    assertEquals("axd", selected.inserting("x", RunnerEditingState("abcd", 1, 3)))
    for (current in listOf(
      RunnerEditingState("abcd", 3, 3), RunnerEditingState("changed", 1, 3), RunnerEditingState("abcd", -1, -1),
    )) {
      assertThrows(RunnerCommandError::class.java) { selected.inserting("x", current) }
    }
    val missing = RunnerEditingState("abcd", -1, -1)
    assertThrows(RunnerCommandError::class.java) { missing.inserting("x", missing) }
  }

  @Test
  fun `directed insertion needs no selection in an empty field and still refuses a concurrent edit`() {
    val empty = RunnerEditingState("", -1, -1, empty = true)
    assertEquals("x", empty.inserting("x", RunnerEditingState("", -1, -1, empty = true)))
    // Taking focus can place the cursor between the two readings.
    assertEquals("x", empty.inserting("x", RunnerEditingState("", 0, 0, empty = true)))

    // Someone typed meanwhile, or the field stopped saying what it holds.
    for (current in listOf(RunnerEditingState("a", 1, 1), RunnerEditingState("", -1, -1))) {
      assertThrows(RunnerCommandError::class.java) { empty.inserting("x", current) }
    }
  }

  @Test
  fun `a password field never says it is empty`() {
    assertFalse(isEmptyField(null, isShowingHintText = false, password = true))
    assertFalse(isEmptyField("Password", isShowingHintText = true, password = true))
  }
}
