package app.vivaz.trail.runner

import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.roundToLong

/**
 * Any failure after the first mutation primitive is intentionally structural.
 * RunnerService lets it close the channel instead of converting it into a semantic error ACK.
 */
internal class RunnerInputOutcomeUnknownException(
  message: String,
  cause: Throwable? = null,
) : Exception(message, cause)

internal data class RunnerInputNodeSnapshot(
  val accessibilityIdentifier: String?,
  val label: String?,
  val title: String?,
  val text: String?,
  val role: String,
  val password: Boolean,
  val enabled: Boolean,
  val visibleBoundsInPixels: RunnerPixelRect?,
  /** The hint an empty field shows: Perception's `placeholder`, which the Runtime grounds as text. */
  val placeholder: String? = null,
) {
  /**
   * Android's accessible name: the content description, or the visible text when there is none
   * (what TalkBack speaks). A `label` target is matched against it, so the Runtime's visible-text
   * query (`tap "Allow"`, sent as `label`) reaches a plain Button or TextView, while a target
   * grounded on a content description keeps matching exactly that.
   */
  val accessibleName: String?
    get() = label?.takeIf(String::isNotEmpty) ?: text.takeUnless { password }

  fun matches(target: RunnerElementTargetPayload): Boolean =
    (target.accessibilityIdentifier == null || accessibilityIdentifier == target.accessibilityIdentifier) &&
      (target.label == null || accessibleName == target.label) &&
      (target.title == null || title == target.title) &&
      (target.text == null || (!password && target.text in listOfNotNull(label, title, text, placeholder))) &&
      (target.role == null || role == target.role)
}

internal data class RunnerInputWindowSnapshot(
  val kind: RunnerObservedWindowKind,
  val applicationID: String?,
  val active: Boolean,
  val focused: Boolean,
) {
  fun provesForeground(expectedApplicationID: String): Boolean =
    kind == RunnerObservedWindowKind.APPLICATION &&
      applicationID == expectedApplicationID &&
      (active || focused)
}

internal data class RunnerInputFocusState(
  val focused: Boolean,
  val editable: Boolean,
  val enabled: Boolean,
) {
  val isFocusedEditable: Boolean get() = focused && editable && enabled
}

/** Tracks the fallback DFS cardinality without retaining platform nodes. */
internal class RunnerFocusedInputSelection {
  private var matchCount = 0

  fun observe(state: RunnerInputFocusState): Boolean {
    if (!state.isFocusedEditable) return false
    matchCount += 1
    if (matchCount > 1) {
      throw RunnerCommandError.targetAmbiguous(
        "More than one Android node reports focused editable input state.",
      )
    }
    return true
  }

  val found: Boolean get() = matchCount == 1
}

/**
 * Brings an element text target to where a typed key lands, one path for a field that already
 * holds focus and one that does not.
 *
 * Focus alone is not readiness: a React Native field reports `isFocused` as soon as the tap
 * lands, while the keyboard window is still coming up and the app is still re-rendering for the
 * focus (an `onFocus` state change rewrites the native value). Keys typed in that window were
 * lost: "Grace" read "race", an e-mail lost two letters (measured on a production React Native app, API 3x). So
 * after focus the input waits for the accessibility event stream to go quiet — the keyboard
 * window, the focus re-render and its content changes all post events — bounded, and only then
 * types. A field that settled long ago is already quiet, so the wait returns at once.
 *
 * A stream that never goes quiet (an animation on screen) does not refuse the input: it types
 * after the bound, as it did before, and says so through [onInputNotIdle]. Focus is read again
 * after the wait; a field that lost it is a divergence reported before any text went out.
 */
internal fun <N : Any> acquireTextEntryFocus(
  resolvedNode: N,
  focusedAtResolution: Boolean,
  isFocused: (N) -> Boolean,
  focusByTap: () -> N?,
  awaitInputIdle: () -> Boolean,
  release: (N) -> Unit,
  lostFocus: () -> Nothing,
  neverFocused: () -> Nothing,
  onInputNotIdle: () -> Unit,
): N {
  val focused = if (focusedAtResolution) {
    if (!isFocused(resolvedNode)) lostFocus()
    resolvedNode
  } else {
    focusByTap() ?: neverFocused()
  }
  try {
    if (!awaitInputIdle()) onInputNotIdle()
    if (!isFocused(focused)) lostFocus()
  } catch (error: Throwable) {
    if (focused !== resolvedNode) release(focused)
    throw error
  }
  return focused
}

/** A refresh failure invalidates all cached flags, including focus. Never switch nodes by selector. */
internal fun <N, Result> editResolvedField(
  resolved: N,
  focused: N,
  refresh: (N) -> Boolean,
  ready: (N) -> Boolean,
  write: (N) -> Result,
): Result {
  if (resolved != focused || !refresh(resolved) || !ready(resolved)) throw targetDivergence(false)
  val result = write(resolved)
  if (!refresh(resolved) || !ready(resolved)) throw targetDivergence(true)
  return result
}

/**
 * The field's value after a node action set its text. Jetpack Compose applies the new value to its
 * semantics on the next frame, so a read right after `ACTION_SET_TEXT` can still show the old text
 * of a field that took the write. Reads until the field [shows][showsWrittenText] the written
 * text or differs from [before], within the bound. Returns the last value read, or null when the
 * field could never be read.
 */
internal fun awaitWrittenText(
  before: String,
  written: String,
  timeoutMilliseconds: Long,
  pollMilliseconds: Long,
  nowMilliseconds: () -> Long,
  sleepMilliseconds: (Long) -> Unit,
  read: () -> String?,
): String? {
  var last: String? = null
  return acquireBounded(
    timeoutMilliseconds = timeoutMilliseconds,
    pollMilliseconds = pollMilliseconds,
    nowMilliseconds = nowMilliseconds,
    sleepMilliseconds = sleepMilliseconds,
  ) {
    read()?.let { value ->
      last = value
      if (value != before || showsWrittenText(value, written)) value else null
    }
  } ?: last
}

/**
 * The field holds what was written: the same text, or the same letters and digits once an input
 * mask formatted it (`98765432100` shown as `987.654.321-00`). Only decides whether the write
 * took; the host reports the value as read.
 */
internal fun showsWrittenText(value: String, written: String): Boolean {
  if (value == written) return true
  fun significant(text: String) = text.filter(Char::isLetterOrDigit).lowercase()
  return significant(written).isNotEmpty() && significant(value) == significant(written)
}

/** Bounded polling primitive used for the post-tap focus handoff and the post-write read. */
internal fun <T> acquireBounded(
  timeoutMilliseconds: Long,
  pollMilliseconds: Long,
  nowMilliseconds: () -> Long,
  sleepMilliseconds: (Long) -> Unit,
  discardLateValue: (T) -> Unit = {},
  attempt: () -> T?,
): T? {
  require(timeoutMilliseconds >= 0)
  require(pollMilliseconds > 0)
  val started = nowMilliseconds()
  val deadline = if (Long.MAX_VALUE - started < timeoutMilliseconds) {
    Long.MAX_VALUE
  } else {
    started + timeoutMilliseconds
  }
  while (true) {
    attempt()?.let { value ->
      if (nowMilliseconds() <= deadline) return value
      discardLateValue(value)
      return null
    }
    val remaining = deadline - nowMilliseconds()
    if (remaining <= 0) return null
    sleepMilliseconds(min(pollMilliseconds, remaining))
  }
}

internal data class RunnerSyntheticMoveFrame(
  val progress: Double,
  val eventTimeMilliseconds: Long,
  val waitForDispatch: Boolean = true,
)

/** Matches the proven on-device oracle's exact `frameCount` and `1 until frameCount` sequence. */
internal fun syntheticMoveFrames(
  movementBaseMilliseconds: Long,
  durationMilliseconds: Long,
): List<RunnerSyntheticMoveFrame> {
  require(durationMilliseconds > 0)
  val frameCount = maxOf(3, (durationMilliseconds / 16.0).roundToInt())
  return (1 until frameCount).map { index ->
    val progress = index.toDouble() / frameCount
    RunnerSyntheticMoveFrame(
      progress = progress,
      eventTimeMilliseconds = movementBaseMilliseconds +
        (durationMilliseconds * progress).roundToLong(),
    )
  }
}

/**
 * When the finger starts to move. Android holds a touch until the window animations end, for up to 5 s, so the
 * finger may land long after [downTimeMilliseconds]: a movement counted from there would be over before it starts.
 */
internal fun movementStart(downTimeMilliseconds: Long, holdMilliseconds: Long, landedMilliseconds: Long): Long =
  maxOf(downTimeMilliseconds + holdMilliseconds, landedMilliseconds)

/**
 * The frame to send at [nowMilliseconds], from [index] on: the newest one already due, or the one at
 * [index] while it is still ahead. Each frame waits for the app to take it, so an app slower than the
 * frames would otherwise stretch the gesture past its duration. The last frame is never skipped.
 */
internal fun dueMoveFrame(frames: List<RunnerSyntheticMoveFrame>, index: Int, nowMilliseconds: Long): Int {
  var due = index
  while (due + 1 < frames.size && frames[due + 1].eventTimeMilliseconds <= nowMilliseconds) due += 1
  return due
}

/**
 * How far along its path the finger is at [eventTimeMilliseconds]. A frame sent late is where the finger
 * is by then, not where it should have been: a finger that lags and then jumps to the end flings.
 */
internal fun moveProgress(baseMilliseconds: Long, durationMilliseconds: Long, eventTimeMilliseconds: Long): Double =
  ((eventTimeMilliseconds - baseMilliseconds).toDouble() / durationMilliseconds).coerceIn(0.0, 1.0)

/** Sleeps at most once for a motion target and never timestamps an event in the past. */
internal fun pacedMotionEventTimeMilliseconds(
  targetMilliseconds: Long,
  nowMilliseconds: () -> Long,
  sleepMilliseconds: (Long) -> Unit,
): Long {
  val remaining = targetMilliseconds - nowMilliseconds()
  if (remaining > 0) sleepMilliseconds(remaining)
  return maxOf(targetMilliseconds, nowMilliseconds())
}

/**
 * Capture selection and text together. Replacing a stale selection can destroy concurrent edits.
 *
 * [empty]: the field itself says it has no text ([isEmptyField]).
 */
internal class RunnerEditingState(
  val text: String,
  val start: Int,
  val end: Int,
  val empty: Boolean = false,
) {
  // ACTION_SET_TEXT moves the caret to the end. Use it for a text commit only when
  // that is where typing would leave the caret. Keep individual and control keys as events.
  fun canCommitText(inserted: String): Boolean =
    inserted.length > 1 && inserted.none { it.isISOControl() } &&
      (empty || (text.isNotEmpty() && start in 0..text.length && end == text.length))

  fun inserting(inserted: String, current: RunnerEditingState): String {
    // An empty field has one place to insert at, whatever it reports as its selection.
    if (empty && current.empty) return inserted
    if (current.text != text || current.start != start || current.end != end ||
      start !in 0..text.length || end !in start..text.length
    ) throw RunnerCommandError.targetNotActionable(
      "Android could not verify the current selection. Check the field before typing.",
    )
    return text.replaceRange(start, end, inserted)
  }
}

internal fun requireDirectedTextAction(target: RunnerElementTargetPayload, supportsSetText: Boolean) {
  if (!supportsSetText || target.accessibilityIdentifier.isNullOrBlank() || target.ordinal != null) {
    throw RunnerCommandError.targetNotActionable(
      "Android cannot edit this field directly. Check its identifier and support for setting text.",
    )
  }
}

/** Inserting needs the text a field already holds, and a [password] field's is never read. */
internal fun requireInsertableField(password: Boolean, replaces: Boolean) {
  if (password && !replaces) {
    throw RunnerCommandError.targetNotActionable(
      "Trail never reads what a password field holds, so it cannot insert into it. Fill it instead: that replaces the whole text.",
    )
  }
}

internal data class RunnerPixelPoint(val x: Float, val y: Float)

/** A point of a touch the Runner made, in pixels, at milliseconds from the finger going down. */
internal data class RunnerTouchPixelPoint(val point: RunnerPixelPoint, val milliseconds: Long)

/** One finger the Runner put on the screen for an action, in pixels. */
internal data class RunnerPixelTouch(
  val kind: String,
  val points: List<RunnerTouchPixelPoint>,
  val durationMilliseconds: Long,
  val startMilliseconds: Long,
)

/**
 * Every finger an action puts on the screen (its own tap, the focus tap before typing), so the
 * host draws it on the mirrors and keeps it in the video. Times are from the action's dispatch.
 */
internal class RunnerTouchLog(private val startedAtMilliseconds: Long) {
  private val recorded = mutableListOf<RunnerPixelTouch>()
  val touches: List<RunnerPixelTouch> get() = recorded.toList()

  fun record(kind: String, points: List<RunnerTouchPixelPoint>, durationMilliseconds: Long, downAtMilliseconds: Long) {
    recorded += RunnerPixelTouch(
      kind = kind,
      points = points,
      durationMilliseconds = durationMilliseconds,
      startMilliseconds = maxOf(0L, downAtMilliseconds - startedAtMilliseconds),
    )
  }
}

internal fun RunnerPixelTouch.normalized(geometry: RunnerScreenGeometryPayload): RunnerPerformedTouchPayload =
  RunnerPerformedTouchPayload(
    kind = kind,
    points = points.map { RunnerPerformedTouchPointPayload(pointInNormalizedScreen(it.point, geometry), it.milliseconds) },
    durationMilliseconds = durationMilliseconds,
    startMilliseconds = startMilliseconds,
  )

internal data class RunnerPixelRect(
  val left: Int,
  val top: Int,
  val right: Int,
  val bottom: Int,
) {
  val width: Int get() = right - left
  val height: Int get() = bottom - top
  val isNonEmpty: Boolean get() = width > 0 && height > 0

  fun intersect(other: RunnerPixelRect): RunnerPixelRect? {
    val result = RunnerPixelRect(
      left = maxOf(left, other.left),
      top = maxOf(top, other.top),
      right = minOf(right, other.right),
      bottom = minOf(bottom, other.bottom),
    )
    return result.takeIf(RunnerPixelRect::isNonEmpty)
  }

  fun center(): RunnerPixelPoint = RunnerPixelPoint(
    x = left + (width - 1) / 2f,
    y = top + (height - 1) / 2f,
  )
}

/** Why an element with nothing to touch is refused: the keyboard over it, or nothing drawn at all. */
internal fun invisibleTargetMessage(target: RunnerPixelRect?, keyboards: List<RunnerPixelRect>): String {
  val center = target?.center()
  val underKeyboard = center != null && keyboards.any { keyboard ->
    center.x >= keyboard.left && center.x < keyboard.right &&
      center.y >= keyboard.top && center.y < keyboard.bottom
  }
  return if (underKeyboard) {
    "The on-screen keyboard covers the Android input target. Close the keyboard or scroll the target " +
      "above it, then ask again."
  } else {
    "The Android input target has no visible area: it is hidden, outside the screen, or an input " +
      "drawn by other views (a PIN or code field made of boxes). Tap the visible container, check " +
      "that the snapshot shows this field as focused, then type into the focused field."
  }
}

internal fun normalizedPointInPixels(
  point: RunnerNormalizedPointPayload,
  geometry: RunnerScreenGeometryPayload,
): RunnerPixelPoint = RunnerPixelPoint(
  x = normalizedAxisInPixels(point.x, geometry.pixelSize.width),
  y = normalizedAxisInPixels(point.y, geometry.pixelSize.height),
)

/** Normalized 1.0 addresses the final pixel, never an out-of-bounds width/height coordinate. */
internal fun normalizedAxisInPixels(value: Double, extent: Int): Float {
  require(value.isFinite() && value in 0.0..1.0)
  require(extent > 0)
  return (value * (extent - 1)).toFloat()
}

internal fun pointInNormalizedScreen(
  point: RunnerPixelPoint,
  geometry: RunnerScreenGeometryPayload,
): RunnerNormalizedPointPayload = RunnerNormalizedPointPayload(
  x = if (geometry.pixelSize.width == 1) 0.0 else point.x.toDouble() / (geometry.pixelSize.width - 1),
  y = if (geometry.pixelSize.height == 1) 0.0 else point.y.toDouble() / (geometry.pixelSize.height - 1),
)

internal fun nativeElementResolution(
  target: RunnerElementTargetPayload,
  bounds: RunnerPixelRect,
  scale: Double,
): RunnerActionResolutionPayload = RunnerActionResolutionPayload(
  method = "nativeElement",
  target = target,
  frameInScreenPoints = bounds.logicalRect(scale),
)

internal fun targetDivergence(mutationAttempted: Boolean): Exception =
  if (mutationAttempted) {
    RunnerInputOutcomeUnknownException(
      "The Android field may have changed. Check its value before trying again.",
    )
  } else {
    RunnerCommandError.targetNotActionable(
      "The Android input target diverged before dispatch.",
    )
  }

/**
 * ACTION_SET_TEXT replaces the whole value. Build that value before dispatch so Unicode input is
 * atomic: no representable prefix is injected before discovering an unsupported scalar.
 */
internal fun replacementText(
  existing: String?,
  selectionStart: Int,
  selectionEnd: Int,
  inserted: String,
  password: Boolean,
): String {
  if (password) return inserted
  val current = existing.orEmpty()
  val validSelection = selectionStart in 0..current.length &&
    selectionEnd in selectionStart..current.length
  if (!validSelection) return current + inserted
  return current.replaceRange(selectionStart, selectionEnd, inserted)
}

/** Android may expose a field's hint through AccessibilityNodeInfo.text while its value is empty. */
internal fun accessibilityTextForReplacement(
  accessibilityText: String?,
  isShowingHintText: Boolean,
): String? = if (isShowingHintText) null else accessibilityText

/**
 * Whether a field says it holds no text. Android gives an empty field its hint as text, or none at all
 * when it has no hint; a [password] field's text is withheld, so it never says it is empty.
 */
internal fun isEmptyField(
  accessibilityText: String?,
  isShowingHintText: Boolean,
  password: Boolean,
): Boolean = !password && (isShowingHintText || accessibilityText.isNullOrEmpty())

internal fun RunnerPixelRect.logicalRect(scale: Double): RunnerScreenRectPayload =
  RunnerScreenRectPayload(
    x = left / scale,
    y = top / scale,
    width = maxOf(width, 0) / scale,
    height = maxOf(height, 0) / scale,
  )
