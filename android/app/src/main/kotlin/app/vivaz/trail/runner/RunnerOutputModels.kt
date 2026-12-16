package app.vivaz.trail.runner

import org.json.JSONArray
import org.json.JSONObject

/**
 * Bounds use Android logical display points (dp). The shared Runtime names
 * this field `frameInScreenPoints`; `scale` carries the observed display
 * density so the host can relate them losslessly to `pixelSize`.
 */
internal data class RunnerScreenRectPayload(
  val x: Double,
  val y: Double,
  val width: Double,
  val height: Double,
) {
  fun json(): JSONObject = JSONObject()
    .put("x", x)
    .put("y", y)
    .put("width", width)
    .put("height", height)
}

internal data class RunnerScreenPixelSizePayload(
  val width: Int,
  val height: Int,
) {
  init {
    require(width > 0) { "pixel width must be positive" }
    require(height > 0) { "pixel height must be positive" }
  }

  fun json(): JSONObject = JSONObject()
    .put("width", width)
    .put("height", height)
}

/**
 * The display's official rounded-corner radii in pixels of the upright picture
 * (`Display.getRoundedCorner`, API 31+).
 */
internal data class RunnerScreenCornerRadiiPayload(
  val topLeft: Int,
  val topRight: Int,
  val bottomRight: Int,
  val bottomLeft: Int,
) {
  init {
    require(topLeft >= 0 && topRight >= 0 && bottomRight >= 0 && bottomLeft >= 0) {
      "corner radii must be non-negative"
    }
  }

  fun json(): JSONObject = JSONObject()
    .put("topLeft", topLeft)
    .put("topRight", topRight)
    .put("bottomRight", bottomRight)
    .put("bottomLeft", bottomLeft)
}

internal data class RunnerScreenGeometryPayload(
  val viewportInScreenPoints: RunnerScreenRectPayload,
  val pixelSize: RunnerScreenPixelSizePayload,
  val scale: Double,
  val orientation: String,
  val devicePhysicalOrientation: String? = null,
  /**
   * `Display.getRotation()` of the default display (`Surface.ROTATION_*`, 0...3): the turn the
   * interface is drawn at on the panel, which can differ from how the device is held (an app
   * that keeps landscape on a device held in portrait).
   */
  val surfaceRotation: Int? = null,
  /** The display's rounded corners; omitted when the guest reports none (API < 31 or square). */
  val cornerRadii: RunnerScreenCornerRadiiPayload? = null,
) {
  init {
    require(scale.isFinite() && scale > 0) { "screen scale must be finite and positive" }
    require(surfaceRotation == null || surfaceRotation in 0..3) {
      "display rotation must be a Surface.ROTATION_* value"
    }
    require(orientation in setOf("portrait", "landscape", "unknown")) {
      "screen orientation is unsupported"
    }
  }

  fun json(): JSONObject = JSONObject()
    .put("viewportInScreenPoints", viewportInScreenPoints.json())
    .put("pixelSize", pixelSize.json())
    .put("scale", scale)
    .put("orientation", orientation)
    .apply {
      // Android has no reliable physical device orientation for an Emulator-only
      // contract. Omit it rather than inventing one from display rotation.
      if (devicePhysicalOrientation != null) {
        put("devicePhysicalOrientation", devicePhysicalOrientation)
      }
      if (surfaceRotation != null) {
        put("surfaceRotation", surfaceRotation)
      }
      if (cornerRadii != null) {
        put("cornerRadii", cornerRadii.json())
      }
    }
}

internal data class RunnerPerceptionNodePayload(
  val index: Int,
  val parentIndex: Int?,
  val role: String,
  val platformRole: String,
  val accessibilityIdentifier: String?,
  val label: String?,
  val title: String?,
  val value: String?,
  val placeholder: String?,
  val frameInScreenPoints: RunnerScreenRectPayload,
  val enabled: Boolean,
  val focused: Boolean?,
  val selected: Boolean?,
  val heading: Boolean? = null,
  val checkable: Boolean? = null,
  val checked: Boolean? = null,
  /** Package of the system dialog that owns this window; only on a synthetic `window`. */
  val systemOwner: String? = null,
  /** J3: scroll semantics; `canScroll*` only on a scrollable node. */
  val scrollable: Boolean? = null,
  val canScrollForward: Boolean? = null,
  val canScrollBackward: Boolean? = null,
) {
  init {
    require(checked == null || checkable == true) { "only a checkable perception node can be checked" }
    require((canScrollForward == null && canScrollBackward == null) || scrollable == true) {
      "only a scrollable perception node can say whether it scrolls"
    }
    require(systemOwner == null || (role == "window" && systemOwner.isNotEmpty())) {
      "only a synthetic window node can carry a system owner"
    }
  }

  fun json(): JSONObject = JSONObject()
    .put("index", index)
    .putOptional("parentIndex", parentIndex)
    .put("role", role)
    .put("platformRole", platformRole)
    .putOptional("accessibilityIdentifier", accessibilityIdentifier)
    .putOptional("label", label)
    .putOptional("title", title)
    .putOptional("value", value)
    .putOptional("placeholder", placeholder)
    .put("frameInScreenPoints", frameInScreenPoints.json())
    .put("enabled", enabled)
    .putOptional("focused", focused)
    .putOptional("selected", selected)
    .putOptional("heading", heading)
    .putOptional("checkable", checkable)
    .putOptional("checked", checked)
    .putOptional("systemOwner", systemOwner)
    .putOptional("scrollable", scrollable)
    .putOptional("canScrollForward", canScrollForward)
    .putOptional("canScrollBackward", canScrollBackward)
}

/**
 * Heading and check state as observed on one node. `checked` only means something on a
 * checkable node: Android answers `isChecked() == false` for every plain view, which is not an
 * observation of a check state, so it is dropped there.
 */
internal data class RunnerSemanticFlags(
  val heading: Boolean?,
  val checkable: Boolean?,
  val checked: Boolean?,
) {
  companion object {
    val UNOBSERVED = RunnerSemanticFlags(null, null, null)

    fun of(heading: Boolean?, checkable: Boolean?, checked: Boolean?): RunnerSemanticFlags =
      RunnerSemanticFlags(
        heading = heading,
        checkable = checkable,
        checked = if (checkable == true) checked else null,
      )
  }
}

/**
 * Scroll semantics of one node (J3). `canScrollForward/Backward` only mean something on a
 * scrollable node: a plain view offers no scroll action, which is not an observation that it
 * reached an end, so they are dropped there.
 */
internal data class RunnerScrollFlags(
  val scrollable: Boolean?,
  val canScrollForward: Boolean?,
  val canScrollBackward: Boolean?,
) {
  companion object {
    val UNOBSERVED = RunnerScrollFlags(null, null, null)

    fun of(scrollable: Boolean?, canScrollForward: Boolean?, canScrollBackward: Boolean?): RunnerScrollFlags =
      if (scrollable == true) {
        RunnerScrollFlags(true, canScrollForward, canScrollBackward)
      } else {
        RunnerScrollFlags(scrollable, null, null)
      }
  }
}

internal data class RunnerPerceptionSnapshotPayload(
  val applicationID: String,
  val geometry: RunnerScreenGeometryPayload,
  val nodes: List<RunnerPerceptionNodePayload>,
  val truncated: Boolean,
  val truncationReason: String?,
  /** An input method window is up. Android draws the keyboard in its own window,
   * never in the application's tree, so only the window list can tell. That window is
   * also a `keyboard` leaf under the application root, with the area it covers. */
  val keyboardVisible: Boolean = false,
) {
  init {
    require(nodes.isNotEmpty()) { "perception requires at least the synthetic application root" }
    require(truncated || truncationReason == null) {
      "a complete perception snapshot cannot have a truncation reason"
    }
    require(!truncated || !truncationReason.isNullOrEmpty()) {
      "a truncated perception snapshot requires a reason"
    }
  }

  fun json(runnerInstanceID: String): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("applicationID", applicationID)
    .put("geometry", geometry.json())
    .put("nodes", JSONArray(nodes.map(RunnerPerceptionNodePayload::json)))
    .put("truncated", truncated)
    .putOptional("truncationReason", truncationReason)
    .put("keyboardVisible", keyboardVisible)
}

/** A request-level failure that preserves the authenticated Runner generation. */
internal class RunnerCommandError(
  val code: String,
  message: String,
  cause: Throwable? = null,
  /** The same request can succeed if the host asks again (`payload.retryable` on the wire). */
  val retryable: Boolean = false,
) : Exception(message, cause) {
  init {
    require(code in semanticCodes) { "unsupported semantic Runner error code: $code" }
  }

  companion object {
    const val INVALID_ARGUMENT = "invalid_argument"
    const val APPLICATION_NOT_FOREGROUND = "application_not_foreground"
    const val APPLICATION_CONTEXT_CHANGED = "application_context_changed"
    const val CAPABILITY_UNAVAILABLE = "capability_unavailable"
    const val TIMEOUT = "timeout"
    const val TARGET_NOT_FOUND = "target_not_found"
    const val TARGET_AMBIGUOUS = "target_ambiguous"
    const val TARGET_NOT_ACTIONABLE = "target_not_actionable"
    const val INPUT_UNSUPPORTED = "input_unsupported"
    const val SYSTEM_OVERLAY_PRESENT = "system_overlay_present"

    private val semanticCodes = setOf(
      INVALID_ARGUMENT,
      APPLICATION_NOT_FOREGROUND,
      APPLICATION_CONTEXT_CHANGED,
      CAPABILITY_UNAVAILABLE,
      TIMEOUT,
      TARGET_NOT_FOUND,
      TARGET_AMBIGUOUS,
      TARGET_NOT_ACTIONABLE,
      INPUT_UNSUPPORTED,
      SYSTEM_OVERLAY_PRESENT,
    )

    fun invalidArgument(message: String): RunnerCommandError =
      RunnerCommandError(INVALID_ARGUMENT, message)

    fun applicationNotForeground(message: String): RunnerCommandError =
      RunnerCommandError(APPLICATION_NOT_FOREGROUND, message)

    fun applicationContextChanged(message: String): RunnerCommandError =
      RunnerCommandError(APPLICATION_CONTEXT_CHANGED, message)

    fun capabilityUnavailable(message: String, cause: Throwable? = null): RunnerCommandError =
      RunnerCommandError(CAPABILITY_UNAVAILABLE, message, cause)

    /**
     * The window tree changed under the read (a window went away, accessibility state changed):
     * this capture failed, and reading again once the screen settles can succeed.
     */
    fun captureInterrupted(message: String, cause: Throwable? = null): RunnerCommandError =
      RunnerCommandError(CAPABILITY_UNAVAILABLE, message, cause, retryable = true)

    fun timeout(message: String, cause: Throwable? = null): RunnerCommandError =
      RunnerCommandError(TIMEOUT, message, cause)

    fun targetNotFound(message: String): RunnerCommandError =
      RunnerCommandError(TARGET_NOT_FOUND, message)

    fun targetAmbiguous(message: String): RunnerCommandError =
      RunnerCommandError(TARGET_AMBIGUOUS, message)

    fun targetNotActionable(message: String): RunnerCommandError =
      RunnerCommandError(TARGET_NOT_ACTIONABLE, message)

    fun inputUnsupported(message: String, cause: Throwable? = null): RunnerCommandError =
      RunnerCommandError(INPUT_UNSUPPORTED, message, cause)

    /** A system dialog covers the application and the element target is not in it. */
    fun systemOverlayPresent(message: String): RunnerCommandError =
      RunnerCommandError(SYSTEM_OVERLAY_PRESENT, message)
  }
}

/**
 * Marker emitted only by the Android AccessibilityNodeInfo boundary when that
 * framework object becomes stale or unavailable. It deliberately does not
 * wrap arbitrary projection errors, which remain structural Runner failures.
 */
internal class RunnerAccessibilityCaptureException(
  cause: RuntimeException,
) : Exception(cause.message, cause)

private fun JSONObject.putOptional(name: String, value: Any?): JSONObject = apply {
  if (value != null) put(name, value)
}
