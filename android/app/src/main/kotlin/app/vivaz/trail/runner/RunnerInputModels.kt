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

/**
 * A fill's clear, then its insert, with the same readiness gate between them as after focus.
 *
 * Clearing a React Native field is itself a change the app answers: `onChangeText("")`, the
 * floating label animating back, the value prop's round trip. Keys typed before that settles
 * were swallowed — "ada.lovelace@example.com" read "a.lovelace@…" on a production app's login, deterministically, while a
 * separate clear and then type matched. So when the clear changed the field,
 * the insert waits for a quiet accessibility stream (bounded; types anyway after the bound) and
 * for focus to still be there. An already-empty field has nothing to answer and types at once.
 */
internal fun fillClearedThenInsert(
  clear: () -> Boolean,
  insertsText: Boolean,
  awaitInputIdle: () -> Boolean,
  isFocused: () -> Boolean,
  lostFocus: () -> Nothing,
  onInputNotIdle: () -> Unit,
  insert: () -> Unit,
) {
  val cleared = clear()
  if (!insertsText) return
  if (cleared) {
    if (!awaitInputIdle()) onInputNotIdle()
    if (!isFocused()) lostFocus()
  }
  insert()
}

/** Bounded polling primitive used only for the post-tap focus handoff. */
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

internal enum class RunnerElementTextMode {
  KEY_EVENTS,
  DIRECT_SET_TEXT,
}

internal fun elementTextMode(hasKeyEvents: Boolean, supportsSetText: Boolean): RunnerElementTextMode =
  if (hasKeyEvents) {
    RunnerElementTextMode.KEY_EVENTS
  } else if (supportsSetText) {
    RunnerElementTextMode.DIRECT_SET_TEXT
  } else {
    throw RunnerCommandError.targetNotActionable(
      "The selected Android element cannot accept text input.",
    )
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
      "Android focused a different field after target dispatch.",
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

/** Extra key deletes beyond the field's length, so a fill leaves the field empty. */
internal const val FILL_KEY_DELETE_MARGIN = 8

/**
 * A password field may expose no text at all; its length is then unknown. Deleting in an empty
 * field does nothing, so a bounded generous count clears any realistic password.
 */
internal const val FILL_UNKNOWN_PASSWORD_LENGTH = 64

internal fun fillDeletableLength(rawTextLength: Int?, isShowingHintText: Boolean, password: Boolean): Int =
  when {
    isShowingHintText -> 0
    rawTextLength != null -> rawTextLength
    password -> FILL_UNKNOWN_PASSWORD_LENGTH
    else -> 0
  }

internal fun fillKeyDeleteCount(length: Int): Int = length + FILL_KEY_DELETE_MARGIN

internal fun selectionCoversWholeText(selectionStart: Int, selectionEnd: Int, length: Int): Boolean =
  minOf(selectionStart, selectionEnd) == 0 && maxOf(selectionStart, selectionEnd) == length

/** Android may expose a field's hint through AccessibilityNodeInfo.text while its value is empty. */
internal fun accessibilityTextForReplacement(
  accessibilityText: String?,
  isShowingHintText: Boolean,
): String? = if (isShowingHintText) null else accessibilityText

internal fun RunnerPixelRect.logicalRect(scale: Double): RunnerScreenRectPayload =
  RunnerScreenRectPayload(
    x = left / scale,
    y = top / scale,
    width = maxOf(width, 0) / scale,
    height = maxOf(height, 0) / scale,
  )
