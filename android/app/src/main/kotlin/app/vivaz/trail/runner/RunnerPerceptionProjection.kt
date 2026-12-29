package app.vivaz.trail.runner

import java.util.ArrayDeque
import java.util.Collections
import java.util.IdentityHashMap

/**
 * Small platform-neutral view of AccessibilityNodeInfo. Keeping traversal and
 * redaction here makes its limits testable on the JVM and keeps Android object
 * lifetimes at the capture boundary.
 */
internal interface RunnerAccessibilityNodeSource {
  fun packageName(): String?
  fun className(): String?
  fun isPassword(): Boolean
  fun boundsInScreen(): RunnerScreenRectPayload
  fun isEnabled(): Boolean
  fun isFocused(): Boolean?
  fun isSelected(): Boolean?

  /** `null` = the platform cannot tell (heading needs API 28); never a guessed `false`. */
  fun isHeading(): Boolean? = null
  fun isCheckable(): Boolean? = null
  fun isChecked(): Boolean? = null

  /** J3. `null` = not observed; the end of a list drops the scroll action. */
  fun isScrollable(): Boolean? = null
  fun canScrollForward(): Boolean? = null
  fun canScrollBackward(): Boolean? = null
  fun childCount(): Int
  fun childAt(index: Int): RunnerAccessibilityNodeSource?

  /** Text-like getters are never called for a password node. */
  fun accessibilityIdentifier(): String?
  fun label(): String?
  fun title(): String?
  fun value(): String?
  fun placeholder(): String?

  /**
   * Releases a platform object when the source owns one; implementations must
   * be idempotent because a truncated traversal releases its remaining roots
   * during final cleanup. Pure test sources are no-ops.
   */
  fun release()
}

internal enum class RunnerObservedWindowKind {
  APPLICATION,
  INPUT_METHOD,
  SYSTEM,
  OTHER,
}

internal data class RunnerObservedWindow(
  val kind: RunnerObservedWindowKind,
  val layer: Int,
  val observedOrder: Int,
  val boundsInScreen: RunnerScreenRectPayload,
  val root: RunnerAccessibilityNodeSource?,
  val notificationShade: Boolean = false,
)

internal data class RunnerPerceptionProjectionLimits(
  val maximumNodes: Int = RunnerProtocol.MAXIMUM_PERCEPTION_NODES,
  val maximumTextBytesPerField: Int = RunnerProtocol.MAXIMUM_PERCEPTION_TEXT_BYTES_PER_FIELD,
  val maximumTotalTextBytes: Int = RunnerProtocol.MAXIMUM_PERCEPTION_TEXT_BYTES,
) {
  init {
    require(maximumNodes > 0) { "perception maximumNodes must be positive" }
    require(maximumTextBytesPerField > 0) { "perception maximumTextBytesPerField must be positive" }
    require(maximumTotalTextBytes > 0) { "perception maximumTotalTextBytes must be positive" }
  }
}

/**
 * Projects raw Android windows into the portable flat preorder expected by
 * the runtime on the host. The app root and every included window are intentionally
 * synthetic: AccessibilityWindowInfo itself is not an AccessibilityNodeInfo.
 */
/** A range position as a whole percentage ("50%"); `null` for an empty or invalid range. */
internal fun rangePercentText(type: Int, current: Float, min: Float, max: Float): String? {
  if (type == android.view.accessibility.AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_PERCENT) {
    return "${Math.round(current)}%"
  }
  val span = max - min
  if (!span.isFinite() || span <= 0f || !current.isFinite()) return null
  val percent = ((current - min) / span * 100f).coerceIn(0f, 100f)
  return "${Math.round(percent)}%"
}

/** An input method window with an area is the on-screen keyboard. */
internal fun isKeyboard(window: RunnerObservedWindow): Boolean =
  window.kind == RunnerObservedWindowKind.INPUT_METHOD &&
    window.boundsInScreen.width > 0 && window.boundsInScreen.height > 0

internal fun isKeyboardVisible(windows: List<RunnerObservedWindow>): Boolean = windows.any(::isKeyboard)

internal class RunnerPerceptionProjection(
  private val limits: RunnerPerceptionProjectionLimits = RunnerPerceptionProjectionLimits(),
) {
  fun project(
    applicationID: String,
    geometry: RunnerScreenGeometryPayload,
    windows: List<RunnerObservedWindow>,
  ): RunnerPerceptionSnapshotPayload {
    val releaseRegistry = ReleaseRegistry()
    var projection: ProjectionState? = null
    try {
      val normalizedApplicationID = validateApplicationID(applicationID)
      // The application's own windows, plus any system dialog drawn over it. While a system
      // dialog is up Android drops the covered application window from the accessibility list, so
      // a dialog alone is still an observation of the application: covered, not absent.
      val selectedWindows = windows
        .asSequence()
        .mapNotNull { window ->
          val packageName = window.root?.packageName()
          when {
            window.notificationShade && normalizedApplicationID == SYSTEM_UI_PACKAGE &&
              packageName == normalizedApplicationID -> SelectedWindow(window, packageName, null)
            window.kind == RunnerObservedWindowKind.APPLICATION &&
              packageName == normalizedApplicationID -> SelectedWindow(window, packageName, null)
            RunnerSystemDialogs.isSystemDialog(window.kind, packageName, normalizedApplicationID) ->
              SelectedWindow(window, requireNotNull(packageName), packageName)
            else -> null
          }
        }
        .sortedWith(
          compareBy<SelectedWindow> { it.window.layer }.thenBy { it.window.observedOrder },
        )
        .toList()

      if (selectedWindows.isEmpty()) {
        throw RunnerCommandError.applicationNotForeground(
          "Application $normalizedApplicationID is not in the foreground accessibility windows.",
        )
      }

      // The keyboard covers what lies under it, so the host needs to know where it is. Only its
      // window is reported, as one leaf in drawing order: never the keys.
      val keyboards = windows
        .filter(::isKeyboard)
        .sortedWith(compareBy<RunnerObservedWindow> { it.layer }.thenBy { it.observedOrder })
        .toMutableList()

      val activeProjection = ProjectionState(
        normalizedApplicationID,
        geometry,
        releaseRegistry::release,
      )
      projection = activeProjection
      activeProjection.appendSyntheticApplicationRoot()
      for (selected in selectedWindows) {
        while (keyboards.isNotEmpty() && keyboards[0].layer < selected.window.layer) {
          activeProjection.appendKeyboard(keyboards.removeAt(0))
        }
        if (!activeProjection.canAppendNode()) {
          activeProjection.nodeLimitReached = true
          break
        }
        val windowIndex = activeProjection.appendSyntheticWindow(selected.window, selected.systemOwner)
        val root = selected.window.root ?: continue
        activeProjection.appendSubtree(root, windowIndex, selected.ownerPackage)
        if (activeProjection.nodeLimitReached) break
      }
      for (keyboard in keyboards) activeProjection.appendKeyboard(keyboard)
      return activeProjection.finish().copy(keyboardVisible = isKeyboardVisible(windows))
    } catch (error: RunnerAccessibilityCaptureException) {
      throw RunnerCommandError.captureInterrupted(
        "Android accessibility capture could not read the current window tree.",
        error,
      )
    } finally {
      // Nodes pushed but not visited after a limit/error still own platform
      // references. This is a no-op for pure JVM test sources.
      projection?.releasePendingNodes()
      windows.forEach { window -> window.root?.let(releaseRegistry::release) }
    }
  }

  private fun validateApplicationID(value: String): String {
    val byteCount = value.toByteArray(Charsets.UTF_8).size
    if (value.isEmpty() || byteCount > RunnerProtocol.MAXIMUM_APPLICATION_ID_BYTES ||
      value.any { it.isWhitespace() || it.isISOControl() }
    ) {
      throw RunnerCommandError.invalidArgument("Perception requires a valid application identifier.")
    }
    return value
  }

  private inner class ProjectionState(
    private val applicationID: String,
    private val geometry: RunnerScreenGeometryPayload,
    private val releaseSource: (RunnerAccessibilityNodeSource) -> Unit,
  ) {
    private val nodes = ArrayList<RunnerPerceptionNodePayload>(minOf(limits.maximumNodes, 1_024))
    private val pending = ArrayDeque<TraversalEntry>()
    private var remainingTextBytes = limits.maximumTotalTextBytes
    private var textWasTruncated = false
    var nodeLimitReached = false

    fun canAppendNode(): Boolean = nodes.size < limits.maximumNodes

    fun appendSyntheticApplicationRoot() {
      append(
        parentIndex = null,
        role = "application",
        platformRole = "android.app.Application",
        // This is structural identity supplied by the request, rather than
        // accessibility text observed from the app. It is already bounded by
        // MAXIMUM_APPLICATION_ID_BYTES and does not consume the AX text budget.
        accessibilityIdentifier = applicationID,
        label = null,
        title = null,
        value = null,
        placeholder = null,
        frame = geometry.viewportInScreenPoints,
        enabled = true,
        focused = null,
        selected = null,
      )
    }

    fun appendSyntheticWindow(window: RunnerObservedWindow, systemOwner: String?): Int = append(
      parentIndex = 0,
      role = "window",
      platformRole = "android.view.accessibility.AccessibilityWindowInfo",
      accessibilityIdentifier = null,
      label = null,
      title = null,
      value = null,
      placeholder = null,
      frame = window.boundsInScreen,
      enabled = true,
      focused = null,
      selected = null,
      systemOwner = systemOwner,
    )

    /** The keyboard's window, whose frame is the area it takes from the application. */
    fun appendKeyboard(window: RunnerObservedWindow) {
      if (!canAppendNode()) {
        nodeLimitReached = true
        return
      }
      append(
        parentIndex = 0,
        role = "keyboard",
        platformRole = "android.view.accessibility.AccessibilityWindowInfo",
        accessibilityIdentifier = null,
        label = null,
        title = null,
        value = null,
        placeholder = null,
        frame = window.boundsInScreen,
        enabled = true,
        focused = null,
        selected = null,
      )
    }

    /** [ownerPackage] is the application, or the system dialog's owner for a system window. */
    fun appendSubtree(root: RunnerAccessibilityNodeSource, parentIndex: Int, ownerPackage: String) {
      pending.addLast(TraversalEntry(root, parentIndex))
      while (pending.isNotEmpty()) {
        if (!canAppendNode()) {
          nodeLimitReached = true
          return
        }
        val entry = pending.removeLast()
        try {
          val source = entry.source
          val belongsToWindowOwner = source.packageName() == ownerPackage
          val nextParentIndex = if (belongsToWindowOwner) {
            appendSourceNode(source, entry.parentIndex)
          } else {
            // A foreign node never reaches the projection, but traversal keeps
            // going so an app-owned descendant is not silently discarded.
            entry.parentIndex
          }
          val childCount = source.childCount()
          val children = ArrayList<RunnerAccessibilityNodeSource>(childCount)
          try {
            for (childIndex in 0 until childCount) {
              source.childAt(childIndex)?.let(children::add)
            }
          } catch (error: Throwable) {
            children.forEach(releaseSource)
            throw error
          }
          children.asReversed().forEach { child ->
            pending.addLast(TraversalEntry(child, nextParentIndex))
          }
        } finally {
          releaseSource(entry.source)
        }
      }
    }

    fun finish(): RunnerPerceptionSnapshotPayload {
      val truncationReason = when {
        nodeLimitReached && textWasTruncated -> "node_and_payload_limit"
        nodeLimitReached -> "node_limit"
        textWasTruncated -> "payload_limit"
        else -> null
      }
      return RunnerPerceptionSnapshotPayload(
        applicationID = applicationID,
        geometry = geometry,
        nodes = nodes,
        truncated = truncationReason != null,
        truncationReason = truncationReason,
      )
    }

    fun releasePendingNodes() {
      while (pending.isNotEmpty()) {
        releaseSource(pending.removeLast().source)
      }
    }

    private fun appendSourceNode(
      source: RunnerAccessibilityNodeSource,
      parentIndex: Int,
    ): Int {
      // Password is deliberately queried before all text-like getters. A
      // password source may reject those getters in tests and must never leak
      // text by a future projection refactor. The identifier is the developer's
      // constant, not what the user typed: it is what lets a fill name the field.
      val isPassword = source.isPassword()
      val platformRole = boundedPlatformRole(source.className())
      val accessibilityIdentifier = boundedText(source.accessibilityIdentifier())
      val (label, title, value, placeholder) = if (isPassword) {
        TextFields(null, null, null, null)
      } else {
        TextFields(
          label = boundedText(source.label()),
          title = boundedText(source.title()),
          value = boundedText(source.value()),
          placeholder = boundedText(source.placeholder()),
        )
      }
      return append(
        parentIndex = parentIndex,
        role = RunnerAndroidRoleMapper.canonical(platformRole, isPassword),
        platformRole = platformRole,
        accessibilityIdentifier = accessibilityIdentifier,
        label = label,
        title = title,
        value = value,
        placeholder = placeholder,
        frame = source.boundsInScreen(),
        enabled = source.isEnabled(),
        focused = source.isFocused(),
        selected = source.isSelected(),
        semantics = RunnerSemanticFlags.of(
          heading = source.isHeading(),
          checkable = source.isCheckable(),
          checked = source.isChecked(),
        ),
        scroll = RunnerScrollFlags.of(
          scrollable = source.isScrollable(),
          canScrollForward = source.canScrollForward(),
          canScrollBackward = source.canScrollBackward(),
        ),
      )
    }

    private fun append(
      parentIndex: Int?,
      role: String,
      platformRole: String,
      accessibilityIdentifier: String?,
      label: String?,
      title: String?,
      value: String?,
      placeholder: String?,
      frame: RunnerScreenRectPayload,
      enabled: Boolean,
      focused: Boolean?,
      selected: Boolean?,
      semantics: RunnerSemanticFlags = RunnerSemanticFlags.UNOBSERVED,
      scroll: RunnerScrollFlags = RunnerScrollFlags.UNOBSERVED,
      systemOwner: String? = null,
    ): Int {
      check(canAppendNode()) { "perception node limit was not checked before append" }
      val index = nodes.size
      nodes += RunnerPerceptionNodePayload(
        index = index,
        parentIndex = parentIndex,
        role = role,
        platformRole = platformRole,
        accessibilityIdentifier = accessibilityIdentifier,
        label = label,
        title = title,
        value = value,
        placeholder = placeholder,
        frameInScreenPoints = frame,
        enabled = enabled,
        focused = focused,
        selected = selected,
        heading = semantics.heading,
        checkable = semantics.checkable,
        checked = semantics.checked,
        systemOwner = systemOwner,
        scrollable = scroll.scrollable,
        canScrollForward = scroll.canScrollForward,
        canScrollBackward = scroll.canScrollBackward,
      )
      return index
    }

    private fun boundedPlatformRole(value: String?): String {
      val normalized = value?.trim().orEmpty().ifEmpty { "android.view.View" }
      return truncateUTF8(normalized, RunnerProtocol.MAXIMUM_PLATFORM_ROLE_BYTES)
        .ifEmpty { "android.view.View" }
    }

    private fun boundedText(value: String?): String? {
      val normalized = value?.takeIf(String::isNotEmpty) ?: return null
      val allowedBytes = minOf(limits.maximumTextBytesPerField, remainingTextBytes)
      if (allowedBytes <= 0) {
        textWasTruncated = true
        return null
      }
      val byteCount = normalized.toByteArray(Charsets.UTF_8).size
      if (byteCount <= allowedBytes) {
        remainingTextBytes -= byteCount
        return normalized
      }
      textWasTruncated = true
      return truncateUTF8(normalized, allowedBytes).also { result ->
        remainingTextBytes -= result.toByteArray(Charsets.UTF_8).size
      }.takeIf(String::isNotEmpty)
    }
  }

  private data class SelectedWindow(
    val window: RunnerObservedWindow,
    /** Package whose nodes this window contributes. */
    val ownerPackage: String,
    /** Non-null only for a system dialog window. */
    val systemOwner: String?,
  )

  private data class TraversalEntry(
    val source: RunnerAccessibilityNodeSource,
    val parentIndex: Int,
  )

  private data class TextFields(
    val label: String?,
    val title: String?,
    val value: String?,
    val placeholder: String?,
  )

  private class ReleaseRegistry {
    private val released = Collections.newSetFromMap(IdentityHashMap<RunnerAccessibilityNodeSource, Boolean>())

    fun release(source: RunnerAccessibilityNodeSource) {
      if (released.add(source)) source.release()
    }
  }

}

/** One canonical Android role mapping shared by Perception and fresh Input resolution. */
internal object RunnerAndroidRoleMapper {
  val canonicalRoles = setOf(
    "application", "window", "button", "text", "textField", "secureTextField", "textArea",
    "switch", "slider", "link", "image", "list", "listItem", "scrollView", "navigationBar",
    "tabBar", "tab", "searchField", "picker", "progressIndicator", "keyboard", "key", "menu",
    "menuItem", "other",
  )

  fun canonical(platformRole: String, isPassword: Boolean): String {
    if (isPassword) return "secureTextField"
    return when {
      platformRole.endsWith("Button") || platformRole.endsWith("ImageButton") -> "button"
      platformRole.endsWith("EditText") -> "textField"
      platformRole.endsWith("AutoCompleteTextView") || platformRole.contains("SearchView") -> "searchField"
      platformRole.endsWith("TextView") -> "text"
      platformRole.endsWith("Switch") || platformRole.endsWith("CheckBox") ||
        platformRole.endsWith("RadioButton") || platformRole.endsWith("ToggleButton") -> "switch"
      platformRole.endsWith("SeekBar") || platformRole.endsWith("RatingBar") -> "slider"
      platformRole.endsWith("ImageView") -> "image"
      platformRole.endsWith("ListView") || platformRole.endsWith("RecyclerView") ||
        platformRole.endsWith("GridView") -> "list"
      platformRole.endsWith("ScrollView") || platformRole.endsWith("NestedScrollView") -> "scrollView"
      platformRole.endsWith("ProgressBar") -> "progressIndicator"
      platformRole.endsWith("TabWidget") || platformRole.endsWith("TabLayout") -> "tabBar"
      platformRole.endsWith("TabView") -> "tab"
      platformRole.endsWith("Toolbar") || platformRole.endsWith("ActionBarContainer") -> "navigationBar"
      platformRole.endsWith("KeyboardView") -> "keyboard"
      else -> "other"
    }
  }
}

/** Returns a UTF-8-valid prefix without splitting a surrogate pair. */
internal fun truncateUTF8(value: String, maximumBytes: Int): String {
  if (maximumBytes <= 0 || value.isEmpty()) return ""
  if (value.toByteArray(Charsets.UTF_8).size <= maximumBytes) return value
  var index = 0
  var usedBytes = 0
  while (index < value.length) {
    val codePoint = value.codePointAt(index)
    val nextIndex = index + Character.charCount(codePoint)
    val codePointBytes = value.substring(index, nextIndex).toByteArray(Charsets.UTF_8).size
    if (usedBytes + codePointBytes > maximumBytes) break
    usedBytes += codePointBytes
    index = nextIndex
  }
  return value.substring(0, index)
}
