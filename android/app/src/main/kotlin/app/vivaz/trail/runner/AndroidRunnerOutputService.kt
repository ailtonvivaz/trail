package app.vivaz.trail.runner

import android.app.UiAutomation
import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.SystemClock
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.RoundedCorner
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

/** Commands that can be served by the authenticated Runner without host I/O. */
internal interface RunnerOutputService {
  /** Only a focused system window may represent the shade while the device is unlocked. */
  fun canInspectNotifications(): Boolean = false

  @Throws(RunnerCommandError::class)
  fun screenGeometry(): RunnerScreenGeometryPayload

  @Throws(RunnerCommandError::class)
  fun perception(applicationID: String): RunnerPerceptionSnapshotPayload
}

/**
 * The instrumentation owns exactly one UiAutomation object for the lifetime of
 * the Runner. No uiautomator-dump fallback is permitted: it would create a
 * competing automation client and hide a degraded Runner from the Runtime.
 */
internal class AndroidRunnerOutputService(
  private val context: Context,
  private val automation: UiAutomation,
  private val projection: RunnerPerceptionProjection = RunnerPerceptionProjection(),
  private val gravity: RunnerGravityObserver? = null,
) : RunnerOutputService {
  init {
    // R6-D has no guest settle loop. The shared Runtime owns change/settled
    // semantics, therefore the UiAutomation idle wait is explicitly zero.
    check(UI_AUTOMATION_IDLE_WAIT_MILLISECONDS == 0L)
    refreshRunnerAccessibilityCache(automation)
  }

  override fun canInspectNotifications(): Boolean =
    context.getSystemService(android.app.KeyguardManager::class.java)?.isKeyguardLocked == false

  override fun screenGeometry(): RunnerScreenGeometryPayload =
    displayGeometry(context).copy(devicePhysicalOrientation = gravity?.heldOrientation())

  override fun perception(applicationID: String): RunnerPerceptionSnapshotPayload {
    // UiAutomation may retain a Compose node cache even after the rendered tree changed.
    // Reapplying the unchanged service configuration clears that cache without adding a
    // Runner-side settle loop, so every explicit Perception request observes the live tree.
    val startedAt = SystemClock.elapsedRealtimeNanos()
    refreshRunnerAccessibilityCache(automation)
    val refreshedAt = SystemClock.elapsedRealtimeNanos()
    val geometry = screenGeometry()
    val stats = RunnerAccessibilityFetchStats()
    val observedWindows = ArrayList<RunnerObservedWindow>()
    var windowsListedAt = refreshedAt
    val windows = try {
      // Deliberately do not call waitForIdle: its configured wait is 0 ms and
      // the capture must represent the current observation, not a Runner-side
      // settle policy.
      val platformWindows = automation.windows
      windowsListedAt = SystemClock.elapsedRealtimeNanos()
      platformWindows.forEachIndexed { observedOrder, window ->
        observedWindows += observedWindow(observedOrder, window, geometry.scale, stats)
      }
      observedWindows
    } catch (error: SecurityException) {
      observedWindows.forEach { it.root?.release() }
      throw RunnerCommandError.capabilityUnavailable(
        "Android UiAutomation could not read accessibility windows.",
        error,
      )
    } catch (error: IllegalStateException) {
      observedWindows.forEach { it.root?.release() }
      throw RunnerCommandError.capabilityUnavailable(
        "Android UiAutomation is no longer available for perception.",
        error,
      )
    }
    val walkStartedAt = SystemClock.elapsedRealtimeNanos()
    val snapshot = projection.project(applicationID, geometry, windows)
    val finishedAt = SystemClock.elapsedRealtimeNanos()
    // Permanent cost trace of one Perception read.
    // refreshMs = cache reset, windowsMs = window list, rootMs = window roots, walkMs = projection
    // (childFetchMs of it is spent fetching children; the rest is local getters and encoding).
    Log.d(
      LOG_TAG,
      "Perception read: windows=${windows.size} nodes=${snapshot.nodes.size} " +
        "truncated=${snapshot.truncated} " +
        "elapsedMs=${(finishedAt - startedAt) / 1_000_000.0} " +
        "refreshMs=${milliseconds(refreshedAt - startedAt)} " +
        "windowsMs=${milliseconds(windowsListedAt - refreshedAt)} " +
        "walkMs=${milliseconds(finishedAt - walkStartedAt)} " +
        "${stats.logFields()} prefetch=${activeRunnerTraversalPrefetchLabel()}",
    )
    return snapshot
  }

  private fun observedWindow(
    observedOrder: Int,
    window: AccessibilityWindowInfo,
    scale: Double,
    stats: RunnerAccessibilityFetchStats,
  ): RunnerObservedWindow {
    var root: AndroidAccessibilityNodeSource? = null
    try {
      val bounds = Rect().also(window::getBoundsInScreen)
      val kind = windowKind(window.type)
      // Only application and system windows can be projected (the application, or a system
      // dialog over it); the keyboard is reported from its bounds alone. Their roots would be
      // round trips to other processes for nothing.
      if (kind == RunnerObservedWindowKind.APPLICATION || kind == RunnerObservedWindowKind.SYSTEM) {
        val rootStartedAt = SystemClock.elapsedRealtimeNanos()
        val platformRoot = window.root
        stats.recordRootFetch(SystemClock.elapsedRealtimeNanos() - rootStartedAt)
        root = platformRoot?.let { AndroidAccessibilityNodeSource(it, scale, stats) }
      }
      return RunnerObservedWindow(
        kind = kind,
        layer = window.layer,
        observedOrder = observedOrder,
        boundsInScreen = bounds.payload(scale),
        root = root,
        notificationShade = kind == RunnerObservedWindowKind.SYSTEM &&
          window.isFocused && root?.packageName() == SYSTEM_UI_PACKAGE && canInspectNotifications(),
      )
    } catch (error: Throwable) {
      root?.release()
      throw error
    } finally {
      @Suppress("DEPRECATION")
      window.recycle()
    }
  }

  private fun windowKind(type: Int): RunnerObservedWindowKind = when (type) {
    AccessibilityWindowInfo.TYPE_APPLICATION -> RunnerObservedWindowKind.APPLICATION
    AccessibilityWindowInfo.TYPE_INPUT_METHOD -> RunnerObservedWindowKind.INPUT_METHOD
    AccessibilityWindowInfo.TYPE_SYSTEM -> RunnerObservedWindowKind.SYSTEM
    else -> RunnerObservedWindowKind.OTHER
  }

  companion object {
    const val UI_AUTOMATION_IDLE_WAIT_MILLISECONDS = 0L
    private const val LOG_TAG = "TrailRunnerOutput"
  }
}

internal fun refreshRunnerAccessibilityCache(automation: UiAutomation) {
  val serviceInfo = automation.serviceInfo
    ?: throw RunnerCommandError.capabilityUnavailable(
      "Android UiAutomation has no accessibility service configuration.",
    )
  // Perception and assistive tools intentionally observe the same rich native tree. Alternating
  // INCLUDE_NOT_IMPORTANT_VIEWS on the shared UiAutomation invalidates its cache and makes the
  // next Perception snapshot transiently incomplete after an accessibility-tool request.
  serviceInfo.flags = runnerAccessibilityServiceFlags(serviceInfo.flags)
  automation.serviceInfo = serviceInfo
}

internal fun runnerAccessibilityServiceFlags(current: Int): Int = current or
  AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS or
  AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS

/** Android geometry uses dp-like logical screen points with display density as scale. */
internal fun displayGeometry(context: Context): RunnerScreenGeometryPayload {
  val displayManager = context.getSystemService(DisplayManager::class.java)
    ?: throw RunnerCommandError.capabilityUnavailable("Android display manager is unavailable.")
  val display = displayManager.getDisplay(Display.DEFAULT_DISPLAY)
    ?: throw RunnerCommandError.capabilityUnavailable("Android default display is unavailable.")
  val metrics = DisplayMetrics()
  // The real size and the rotation are two reads: a turn between them can pair the old size with
  // the new rotation. The rotation read after the size counts once it agrees with that size against
  // the panel's natural mode (a quarter turn swaps the sides); only a read caught between the two
  // goes again.
  var rotation: Int? = null
  for (attempt in 0 until DISPLAY_ROTATION_READ_ATTEMPTS) {
    @Suppress("DEPRECATION")
    display.getRealMetrics(metrics)
    val read = display.rotation
    val mode = display.mode
    if (rotationMatchesSize(
        read, metrics.widthPixels, metrics.heightPixels, mode.physicalWidth, mode.physicalHeight,
      )
    ) {
      rotation = read
      break
    }
    Log.d(
      "TrailRunnerOutput",
      "display_rotation_read_disagrees attempt=$attempt rotation=$read " +
        "real=${metrics.widthPixels}x${metrics.heightPixels} mode=${mode.physicalWidth}x${mode.physicalHeight}",
    )
  }
  val width = metrics.widthPixels
  val height = metrics.heightPixels
  if (width <= 0 || height <= 0) {
    throw RunnerCommandError.capabilityUnavailable("Android display dimensions are invalid.")
  }
  // Still turning: the geometry goes without a rotation rather than with a wrong one.
  return screenGeometryFromPixels(
    width, height, metrics.density.toDouble(), rotation, displayCornerRadii(display),
  )
}

/**
 * The official rounded-corner radii of `display` (API 31+), in pixels of the picture as drawn at
 * its current rotation. nil on older guests and for square displays.
 */
private fun displayCornerRadii(display: Display): RunnerScreenCornerRadiiPayload? {
  if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
  fun radius(position: Int): Int = display.getRoundedCorner(position)?.radius ?: 0
  val radii = RunnerScreenCornerRadiiPayload(
    topLeft = radius(RoundedCorner.POSITION_TOP_LEFT),
    topRight = radius(RoundedCorner.POSITION_TOP_RIGHT),
    bottomRight = radius(RoundedCorner.POSITION_BOTTOM_RIGHT),
    bottomLeft = radius(RoundedCorner.POSITION_BOTTOM_LEFT),
  )
  val square = radii.topLeft == 0 && radii.topRight == 0 && radii.bottomRight == 0 && radii.bottomLeft == 0
  return if (square) null else radii
}

private const val DISPLAY_ROTATION_READ_ATTEMPTS = 3
private const val ASPECT_TOLERANCE = 0.02

/**
 * Whether `rotation` turns the panel's natural `physicalWidth`x`physicalHeight` mode into the real
 * `width`x`height`: a quarter turn swaps the sides. A square panel, a mode the guest does not
 * report, or a real size of another shape (a size override) decides nothing.
 */
internal fun rotationMatchesSize(
  rotation: Int,
  width: Int,
  height: Int,
  physicalWidth: Int,
  physicalHeight: Int,
): Boolean {
  if (physicalWidth <= 0 || physicalHeight <= 0 || physicalWidth == physicalHeight) return true
  // A size override of another shape (`wm size 1200x1200` on a tall panel) is neither the mode
  // nor its quarter turn: it decides nothing either.
  val real = width.toDouble() / height
  val mode = physicalWidth.toDouble() / physicalHeight
  if (abs(real - mode) > ASPECT_TOLERANCE * mode && abs(real - 1 / mode) > ASPECT_TOLERANCE / mode) return true
  val naturalWide = physicalWidth > physicalHeight
  val realWide = width > height
  return (rotation % 2 == 1) == (naturalWide != realWide)
}

/** Pure conversion kept separate so density and rotation remain JVM-testable. */
internal fun screenGeometryFromPixels(
  pixelWidth: Int,
  pixelHeight: Int,
  density: Double,
  surfaceRotation: Int? = null,
  cornerRadii: RunnerScreenCornerRadiiPayload? = null,
): RunnerScreenGeometryPayload {
  if (pixelWidth <= 0 || pixelHeight <= 0) {
    throw RunnerCommandError.capabilityUnavailable("Android display dimensions are invalid.")
  }
  if (!density.isFinite() || density <= 0) {
    throw RunnerCommandError.capabilityUnavailable("Android display density is invalid.")
  }
  val logicalWidth = pixelWidth / density
  val logicalHeight = pixelHeight / density
  val orientation = when {
    logicalWidth < logicalHeight -> "portrait"
    logicalWidth > logicalHeight -> "landscape"
    else -> "unknown"
  }
  return RunnerScreenGeometryPayload(
    viewportInScreenPoints = RunnerScreenRectPayload(
      x = 0.0,
      y = 0.0,
      width = logicalWidth,
      height = logicalHeight,
    ),
    pixelSize = RunnerScreenPixelSizePayload(pixelWidth, pixelHeight),
    scale = density,
    orientation = orientation,
    devicePhysicalOrientation = null,
    surfaceRotation = surfaceRotation,
    cornerRadii = cornerRadii,
  )
}

private class AndroidAccessibilityNodeSource(
  private val node: AccessibilityNodeInfo,
  private val scale: Double,
  private val stats: RunnerAccessibilityFetchStats,
) : RunnerAccessibilityNodeSource {
  private val released = AtomicBoolean(false)

  override fun packageName(): String? = read { node.packageName?.toString() }

  override fun className(): String? = read { node.className?.toString() }

  override fun isPassword(): Boolean = read { node.isPassword }

  override fun boundsInScreen(): RunnerScreenRectPayload = read {
    Rect().also(node::getBoundsInScreen).payload(scale)
  }

  override fun isEnabled(): Boolean = read { node.isEnabled }

  override fun isFocused(): Boolean = read { node.isFocused }

  override fun isSelected(): Boolean = read { node.isSelected }

  override fun isHeading(): Boolean? = read { node.headingOrNull() }

  override fun isCheckable(): Boolean = read { node.isCheckable }

  override fun isChecked(): Boolean = read { node.isChecked }

  override fun isScrollable(): Boolean = read { node.isScrollable }

  override fun canScrollForward(): Boolean = read { node.offersScrollForward() }

  override fun canScrollBackward(): Boolean = read { node.offersScrollBackward() }

  override fun childCount(): Int = read { node.childCount }

  override fun childAt(index: Int): RunnerAccessibilityNodeSource? = read {
    val startedAt = SystemClock.elapsedRealtimeNanos()
    val child = runnerPlatformChild { node.traversalChild(index) }
    stats.recordChildFetch(SystemClock.elapsedRealtimeNanos() - startedAt)
    child?.let { AndroidAccessibilityNodeSource(it, scale, stats) }
  }

  override fun accessibilityIdentifier(): String? = read { node.viewIdResourceName }

  override fun label(): String? = read { node.contentDescription?.toString() }

  override fun title(): String? = null

  /**
   * The node's text, or for a node with a range (a determinate progress bar, a slider) its
   * position as a percentage. An indeterminate spinner has no range, so no value: that is how
   * Perception tells a screen loading from progress it shows (J9, measured on Android 36:
   * Compose's 50% bar carries a range, its spinner none). Never the localized state text.
   */
  override fun value(): String? = read {
    node.text?.toString()?.takeIf(String::isNotEmpty)
      ?: node.rangeInfo?.let { range -> rangePercentText(range.type, range.current, range.min, range.max) }
  }

  override fun placeholder(): String? = read { node.fieldHint() }

  override fun release() {
    if (released.compareAndSet(false, true)) {
      @Suppress("DEPRECATION")
      node.recycle()
    }
  }

  private fun <T> read(operation: () -> T): T = runnerAccessibilityRead(operation)
}

/**
 * One read of a live accessibility node. A node whose window changed or went away fails inside the
 * platform with a `SecurityException` or `IllegalStateException`: a failed capture the caller can
 * retry, never a broken Runner.
 */
internal fun <T> runnerAccessibilityRead(operation: () -> T): T = try {
  operation()
} catch (error: SecurityException) {
  throw RunnerAccessibilityCaptureException(error)
} catch (error: IllegalStateException) {
  throw RunnerAccessibilityCaptureException(error)
}

/**
 * Asks the platform for a child node. While accessibility state changes (a screen reader turning
 * off), `getChild` throws a `NullPointerException` from the interaction client's result integrity
 * check (measured on API 36): the window changed under the read, a failed capture like the others.
 * Only this platform call is covered, so a null in the Runner's own code still surfaces as a bug.
 */
internal fun <T> runnerPlatformChild(fetch: () -> T): T = try {
  fetch()
} catch (error: NullPointerException) {
  throw RunnerAccessibilityCaptureException(error)
}

private fun Rect.payload(scale: Double): RunnerScreenRectPayload = screenRectFromPixels(
  left = left,
  top = top,
  width = width(),
  height = height(),
  density = scale,
)

/**
 * Converts raw AccessibilityNodeInfo display-pixel bounds without clamping offscreen values.
 * An inverted extent (Android reports e.g. top=279, bottom=0 for a node clipped out of its
 * window) is Android's empty rect, so it is sent as zero size at its origin: a negative size is
 * not a rectangle, and the host rejects the whole snapshot over one such node.
 */
internal fun screenRectFromPixels(
  left: Int,
  top: Int,
  width: Int,
  height: Int,
  density: Double,
): RunnerScreenRectPayload {
  require(density.isFinite() && density > 0) { "screen bounds require positive density" }
  return RunnerScreenRectPayload(
    x = left / density,
    y = top / density,
    width = maxOf(width, 0) / density,
    height = maxOf(height, 0) / density,
  )
}
