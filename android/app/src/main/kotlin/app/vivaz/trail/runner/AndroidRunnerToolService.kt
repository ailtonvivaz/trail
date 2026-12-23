package app.vivaz.trail.runner

import android.app.UiAutomation
import android.content.Context
import android.graphics.Rect
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.util.Log
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeInfoUtils
import app.vivaz.trail.runner.vendor.talkback.OrderedTraversalController
import java.io.IOException
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import java.util.Base64

internal interface RunnerToolService {
  @Throws(RunnerCommandError::class)
  fun accessibilityTree(limits: RunnerAccessibilityLimitsPayload): RunnerProjectedAccessibilityTree

  /**
   * Puts the screen reader's cursor where a finger at [point] would: accessibility focus on the
   * deepest node TalkBack focuses under the point, topmost window first. TalkBack speaks the
   * focus event. On a phone, a finger injected through scrcpy skips TalkBack's touch
   * exploration and activates the element instead. False when no such node is under the point.
   */
  @Throws(RunnerCommandError::class)
  fun focusScreenReader(point: RunnerNormalizedPointPayload): Boolean = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android tool access.",
  )

  /** Pure capability projection; must not inspect or mutate clipboard contents. */
  fun clipboardSupport(sdkInt: Int): RunnerClipboardSupportPayload

  @Throws(RunnerCommandError::class)
  fun readClipboard(): String

  @Throws(RunnerCommandError::class)
  fun writeClipboard(text: String): Int

  /** System locales, BCP 47, in preference order. */
  @Throws(RunnerCommandError::class)
  fun readLocales(): List<String>

  /** Sets the system locales; returns them as the device reads them back. */
  @Throws(RunnerCommandError::class)
  fun writeLocales(languages: List<String>): List<String>

  /** Languages and time zones the device offers in Settings. */
  @Throws(RunnerCommandError::class)
  fun readSupportedRegional(): RunnerRegionalSupported

  /** Puts the Play Services fused provider in mock mode at this place, or moves it. */
  fun setFusedMockLocation(latitude: Double, longitude: Double): RunnerFusedMockResult

  /** Takes the fused provider out of mock mode; idempotent. */
  fun clearFusedMockLocation(): RunnerFusedMockResult
}

internal object UnavailableRunnerToolService : RunnerToolService {
  override fun accessibilityTree(
    limits: RunnerAccessibilityLimitsPayload,
  ): RunnerProjectedAccessibilityTree = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android tool access.",
  )

  override fun clipboardSupport(sdkInt: Int): RunnerClipboardSupportPayload =
    RunnerClipboardSupportPayload(read = false, write = false)

  override fun readClipboard(): String = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android clipboard access.",
  )

  override fun writeClipboard(text: String): Int = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android clipboard access.",
  )

  override fun readLocales(): List<String> = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android shell access.",
  )

  override fun readSupportedRegional(): RunnerRegionalSupported =
    throw RunnerCommandError.capabilityUnavailable(
      "This Runner was launched without Android tool access.",
    )

  override fun writeLocales(languages: List<String>): List<String> =
    throw RunnerCommandError.capabilityUnavailable(
      "This Runner was launched without Android shell access.",
    )

  override fun setFusedMockLocation(latitude: Double, longitude: Double): RunnerFusedMockResult =
    throw RunnerCommandError.capabilityUnavailable(
      "This Runner was launched without Android shell access.",
    )

  override fun clearFusedMockLocation(): RunnerFusedMockResult = RunnerFusedMockResult(active = false)
}

/**
 * Android device tools backed by the same UiAutomation instance as perception and input.
 * Accessibility projection and clipboard transport remain independent product capabilities;
 * they only share the authenticated, session-scoped framework connection.
 */
internal class AndroidRunnerToolService(
  private val context: Context,
  private val automation: UiAutomation,
  private val projection: RunnerAccessibilityProjection = RunnerAccessibilityProjection(),
  private val gravity: RunnerGravityObserver? = null,
  private val fusedMock: RunnerFusedMockLocation = RunnerFusedMockLocation(context, automation),
) : RunnerToolService {
  override fun setFusedMockLocation(latitude: Double, longitude: Double): RunnerFusedMockResult =
    fusedMock.set(latitude, longitude)

  override fun clearFusedMockLocation(): RunnerFusedMockResult = fusedMock.clear()

  override fun focusScreenReader(point: RunnerNormalizedPointPayload): Boolean {
    val screen = screenBounds()
    val x = screen.left + (point.x * screen.width()).toInt().coerceIn(0, screen.width() - 1)
    val y = screen.top + (point.y * screen.height()).toInt().coerceIn(0, screen.height() - 1)
    val windows = try {
      automation.windows
    } catch (error: RuntimeException) {
      throw RunnerCommandError.capabilityUnavailable("Android UiAutomation could not read windows.", error)
    }
    try {
      // The list runs from the topmost window down: what a finger touches first.
      for (window in windows) {
        val root = try {
          window.root
        } catch (error: RuntimeException) {
          Log.d(LOG_TAG, "A window disappeared while placing the screen reader focus.", error)
          null
        } ?: continue
        try {
          val bounds = Rect()
          root.getBoundsInScreen(bounds)
          if (!bounds.contains(x, y)) continue
          val talkBack = TalkBackCaptureContext()
          talkBack.index(root)
          val target = deepestFocusable(root, x, y, talkBack) ?: continue
          try {
            // A finger on the focused node makes TalkBack say it again. A focus action does not: Android
            // ignores it on the node that has the focus, and TalkBack on the last node it said, even after
            // the focus was cleared. The window's own node, which has no text, takes it in between.
            val wasFocused = target.isAccessibilityFocused
            if (wasFocused && target !== root) root.performAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS)
            return target.performAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS) || wasFocused
          } finally {
            if (target !== root) recycle(target)
          }
        } finally {
          recycle(root)
        }
      }
      return false
    } finally {
      windows.forEach(::recycle)
    }
  }

  /** The deepest node containing (x, y) that TalkBack would focus, children first. */
  private fun deepestFocusable(
    node: AccessibilityNodeInfo,
    x: Int,
    y: Int,
    talkBack: TalkBackCaptureContext,
  ): AccessibilityNodeInfo? {
    val bounds = Rect()
    node.getBoundsInScreen(bounds)
    if (!bounds.contains(x, y) || !node.isVisibleToUser) return null
    for (index in node.childCount - 1 downTo 0) {
      val child = node.getChild(index) ?: continue
      val found = deepestFocusable(child, x, y, talkBack)
      if (found == null) {
        recycle(child)
      } else {
        if (found !== child) recycle(child)
        return found
      }
    }
    return if (talkBack.shouldFocus(node) == true) node else null
  }

  private fun screenBounds(): Rect {
    val windowManager = context.getSystemService(android.view.WindowManager::class.java)
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && windowManager != null) {
      windowManager.maximumWindowMetrics.bounds
    } else {
      val metrics = context.resources.displayMetrics
      Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
    }
  }

  override fun accessibilityTree(
    limits: RunnerAccessibilityLimitsPayload,
  ): RunnerProjectedAccessibilityTree {
    val startedAt = SystemClock.elapsedRealtimeNanos()
    refreshAccessibilityCache()
    val geometry = displayGeometry(context)
      .copy(devicePhysicalOrientation = gravity?.heldOrientation())
    val capture = captureAccessibilityRoots(geometry.scale, limits)
    val roots = capture.roots
    val capturedAt = SystemClock.elapsedRealtimeNanos()
    val tree = projection.project(
      geometry,
      roots,
      limits,
      applicationID = capture.activePackage,
      captureTruncation = capture.truncationReason,
    )
    logAccessibilityTreeCost(roots, tree, startedAt, capturedAt)
    return tree
  }

  /**
   * Permanent cost trace of one assistive read:
   * capture includes the cache refresh, the rich-tree walk and the TalkBack focus/order projection;
   * hidden counts Views that accessibility services never receive.
   */
  private fun logAccessibilityTreeCost(
    roots: List<RunnerRawAccessibilityNode>,
    tree: RunnerProjectedAccessibilityTree,
    startedAt: Long,
    capturedAt: Long,
  ) {
    var raw = 0
    var hidden = 0
    var focusStops = 0
    fun visit(node: RunnerRawAccessibilityNode) {
      raw += 1
      if (node.importantForAccessibility == false) hidden += 1
      if (node.accessibilityFocus == true) focusStops += 1
      node.children.forEach(::visit)
    }
    roots.forEach(::visit)
    val finishedAt = SystemClock.elapsedRealtimeNanos()
    Log.d(
      LOG_TAG,
      "Accessibility tree read: roots=${roots.size} rawNodes=$raw notImportant=$hidden " +
        "focusStops=$focusStops emitted=${tree.payload.nodes.size} " +
        "captureMs=${(capturedAt - startedAt) / 1_000_000.0} " +
        "projectMs=${(finishedAt - capturedAt) / 1_000_000.0}",
    )
  }

  override fun clipboardSupport(sdkInt: Int): RunnerClipboardSupportPayload =
    RunnerClipboardSupportPayload(
      read = true,
      write = RunnerClipboardCommandLine.supportsStreamingWrite(sdkInt),
    )

  override fun readClipboard(): String {
    val text = RunnerClipboardBridge.read(automation, context.applicationInfo.sourceDir)
    return try {
      RunnerClipboardCodec.byteCount(text)
      text
    } catch (error: RunnerProtocolException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android clipboard text exceeds the 4 MiB Trail contract.",
        error,
      )
    }
  }

  override fun writeClipboard(text: String): Int {
    val byteCount = try {
      RunnerClipboardCodec.byteCount(text)
    } catch (error: RunnerProtocolException) {
      throw RunnerCommandError.invalidArgument(error.message ?: "Clipboard text is invalid.")
    }
    RunnerClipboardBridge.write(automation, context.applicationInfo.sourceDir, text)
    return byteCount
  }

  override fun readLocales(): List<String> =
    RunnerLocaleBridge.run(automation, context.applicationInfo.sourceDir, listOf("get"))

  override fun readSupportedRegional(): RunnerRegionalSupported = RunnerRegionalSupportSource.read()

  override fun writeLocales(languages: List<String>): List<String> {
    val valid = try {
      RunnerLocaleCodec.validate(languages)
    } catch (error: RunnerProtocolException) {
      throw RunnerCommandError.invalidArgument(error.message ?: "Locale list is invalid.")
    }
    return RunnerLocaleBridge.run(
      automation,
      context.applicationInfo.sourceDir,
      listOf("set", valid.joinToString(",")),
    )
  }

  /** Raw roots of one assistive read, with the active window's package and any capture cut. */
  private data class AccessibilityCapture(
    val roots: List<RunnerRawAccessibilityNode>,
    val activePackage: String?,
    val truncationReason: String?,
  )

  private fun captureAccessibilityRoots(
    scale: Double,
    limits: RunnerAccessibilityLimitsPayload,
  ): AccessibilityCapture {
    val context = TalkBackCaptureContext()
    val budget = RunnerAccessibilityCaptureBudget(limits.maximumNodeCount, limits.maximumDepth)
    val roots = ArrayList<RunnerRawAccessibilityNode>()
    var activePackage: String? = null
    val windows = try {
      automation.windows
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Interactive accessibility windows are unavailable; trying active root.", error)
      emptyList()
    }
    windows.forEachIndexed { index, window ->
      if (!budget.hasCapacity) {
        budget.markTruncated(RunnerAccessibilityCaptureBudget.NODE_LIMIT)
        recycle(window)
        return@forEachIndexed
      }
      var root: AccessibilityNodeInfo? = null
      val windowBudget = budget.copy()
      try {
        root = window.root
        if (root != null) {
          if (window.isActive && activePackage == null) {
            activePackage = root.packageName?.toString()
          }
          context.index(root)
          captureNode(root, scale, depth = 0, windowBudget, context)?.let { capturedRoot ->
            roots += if (window.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD) {
              capturedRoot.copy(inputMethodWindow = true)
            } else {
              capturedRoot
            }
            budget.copyFrom(windowBudget)
          }
        }
      } catch (error: RunnerCommandError) {
        windows.drop(index + 1).forEach(::recycle)
        throw error
      } catch (error: RuntimeException) {
        Log.d(LOG_TAG, "Accessibility window $index disappeared during tool capture.", error)
      } finally {
        recycle(root)
        recycle(window)
      }
    }
    if (roots.isNotEmpty()) {
      return AccessibilityCapture(roots, activePackage, budget.truncationReason)
    }

    val activeRoot = try {
      automation.rootInActiveWindow
    } catch (error: RuntimeException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android UiAutomation could not read an active accessibility root.",
        error,
      )
    } ?: throw RunnerCommandError.capabilityUnavailable(
      "Android UiAutomation exposed no interactive or active accessibility root.",
    )
    return try {
      val activeContext = TalkBackCaptureContext()
      activeContext.index(activeRoot)
      val activeBudget = RunnerAccessibilityCaptureBudget(limits.maximumNodeCount, limits.maximumDepth)
      val capturedRoot = captureNode(
          activeRoot,
          scale,
          depth = 0,
          activeBudget,
          activeContext,
        ) ?: throw RunnerCommandError.capabilityUnavailable(
          "Android accessibility bounds excluded the observed active root.",
        )
      AccessibilityCapture(
        listOf(capturedRoot),
        activeRoot.packageName?.toString(),
        activeBudget.truncationReason,
      )
    } catch (error: RunnerCommandError) {
      throw error
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Active accessibility root disappeared during tool capture.", error)
      throw RunnerCommandError.capabilityUnavailable(
        "Android UiAutomation could not capture the active accessibility root.",
        error,
      )
    } finally {
      recycle(activeRoot)
    }
  }

  private fun captureNode(
    node: AccessibilityNodeInfo,
    scale: Double,
    depth: Int,
    budget: RunnerAccessibilityCaptureBudget,
    talkBack: TalkBackCaptureContext,
  ): RunnerRawAccessibilityNode? {
    if (!budget.tryConsume(depth)) return null
    val secure = node.isPassword
    val childCount = node.childCount
    val children = ArrayList<RunnerRawAccessibilityNode>(childCount)
    if (depth >= budget.maximumDepth && childCount > 0) {
      budget.markTruncated(RunnerAccessibilityCaptureBudget.DEPTH_LIMIT)
    }
    if (depth < budget.maximumDepth) {
      for (index in 0 until childCount) {
        if (!budget.hasCapacity) {
          budget.markTruncated(RunnerAccessibilityCaptureBudget.NODE_LIMIT)
          break
        }
        val child = node.traversalChild(index) ?: continue
        try {
          captureNode(child, scale, depth + 1, budget, talkBack)?.let(children::add)
        } finally {
          recycle(child)
        }
      }
    }
    return RunnerRawAccessibilityNode(
      className = node.className?.toString(),
      contentDescription = node.contentDescription?.toString(),
      text = if (secure) null else node.text?.toString(),
      stateDescription = if (!secure && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        node.stateDescription?.toString()
      } else {
        null
      },
      identifier = node.viewIdResourceName,
      help = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) node.tooltipText?.toString() else null,
      placeholder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        node.hintText?.toString()
      } else {
        null
      },
      roleDescription = node.extras.getCharSequence(ROLE_DESCRIPTION_KEY)?.toString(),
      frameInScreenPoints = Rect().also(node::getBoundsInScreen).payload(scale),
      enabled = node.isEnabled,
      focused = node.isFocused,
      selected = node.isSelected,
      secure = secure,
      semantics = RunnerSemanticFlags.of(
        heading = node.headingOrNull(),
        checkable = node.isCheckable,
        checked = node.isChecked,
      ),
      clickable = node.isClickable,
      screenReaderFocusable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        node.isScreenReaderFocusable
      } else {
        null
      },
      importantForAccessibility = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        node.isImportantForAccessibility
      } else {
        null
      },
      visibleToUser = node.isVisibleToUser,
      accessibilityFocus = talkBack.shouldFocus(node),
      accessibilityOrder = talkBack.order(node),
      packageName = node.packageName?.toString(),
      children = children,
    )
  }

  private fun refreshAccessibilityCache() {
    val serviceInfo = try {
      automation.serviceInfo
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Unable to read UiAutomation flags before accessibility tool capture.", error)
      return
    }
    if (serviceInfo == null) {
      Log.d(LOG_TAG, "UiAutomation returned no service info before accessibility tool capture.")
      return
    }
    serviceInfo.flags = runnerAccessibilityServiceFlags(serviceInfo.flags)
    try {
      // Reapply even when flags are unchanged. UiAutomation clears its interaction cache here,
      // which avoids returning a stale Compose tree immediately after navigation.
      automation.serviceInfo = serviceInfo
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Unable to refresh UiAutomation cache before accessibility capture.", error)
    }
  }

  private class TalkBackCaptureContext {
    private val speakingNodes = HashMap<AccessibilityNodeInfo, Boolean>()
    private val readingOrder = HashMap<AccessibilityNodeInfo, Int>()
    private var nextOrder = 0

    fun index(root: AccessibilityNodeInfo) {
      try {
        OrderedTraversalController.computeOrder(root, speakingNodes).forEach { node ->
          if (!readingOrder.containsKey(node)) readingOrder[node] = nextOrder++
        }
      } catch (error: RuntimeException) {
        Log.d(LOG_TAG, "TalkBack reading-order projection failed for one accessibility root.", error)
      }
    }

    fun shouldFocus(node: AccessibilityNodeInfo): Boolean? {
      return try {
        AccessibilityNodeInfoUtils.shouldFocusNode(node, speakingNodes)
      } catch (error: RuntimeException) {
        Log.d(LOG_TAG, "TalkBack focus projection failed for one accessibility node.", error)
        null
      }
    }

    fun order(node: AccessibilityNodeInfo): Int? = readingOrder[node]
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerTools"
    private const val ROLE_DESCRIPTION_KEY = "AccessibilityNodeInfo.roleDescription"
  }
}

/** Clipboard bridge preserved from the proven Node helper oracle, now inside the Runner APK. */
private object RunnerClipboardBridge {
  private const val LOG_TAG = "TrailRunnerClipboard"
  private const val OK_MARKER = "TRAIL_CLIPBOARD_OK:"
  private const val ERROR_MARKER = "TRAIL_CLIPBOARD_ERROR:"
  private const val MAXIMUM_BASE64_TEXT_CHARS =
    ((RunnerProtocol.MAXIMUM_CLIPBOARD_TEXT_BYTES + 2) / 3) * 4
  private const val MAXIMUM_SHELL_OUTPUT_CHARS = MAXIMUM_BASE64_TEXT_CHARS + (64 * 1_024)

  fun read(automation: UiAutomation, runnerAPKPath: String): String {
    val encoded = runReadOnly(automation, runnerAPKPath, "get")
    val bytes = try {
      Base64.getDecoder().decode(encoded)
    } catch (error: IllegalArgumentException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android clipboard shell bridge returned invalid base64.",
        error,
      )
    }
    if (Base64.getEncoder().encodeToString(bytes) != encoded) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android clipboard shell bridge returned non-canonical base64.",
      )
    }
    return try {
      StandardCharsets.UTF_8.newDecoder()
        .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
        .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        .decode(java.nio.ByteBuffer.wrap(bytes))
        .toString()
    } catch (error: java.nio.charset.CharacterCodingException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android clipboard shell bridge returned invalid UTF-8.",
        error,
      )
    }
  }

  fun write(automation: UiAutomation, runnerAPKPath: String, text: String) {
    RunnerClipboardCommandLine.requireStreamingWrite(Build.VERSION.SDK_INT)
    val bytes = text.toByteArray(Charsets.UTF_8)
    runReadWrite(automation, runnerAPKPath, "set-stdin", bytes)
  }

  private fun runReadOnly(
    automation: UiAutomation,
    runnerAPKPath: String,
    operation: String,
  ): String {
    val command = RunnerClipboardCommandLine.command(runnerAPKPath, operation)
    val output = try {
      readCommandOutput(automation.executeShellCommand(command))
    } catch (error: IOException) {
      throw bridgeUnavailable(operation, error)
    } catch (error: RuntimeException) {
      throw bridgeUnavailable(operation, error)
    }
    return parseOutput(operation, output)
  }

  @android.annotation.TargetApi(Build.VERSION_CODES.S)
  private fun runReadWrite(
    automation: UiAutomation,
    runnerAPKPath: String,
    operation: String,
    input: ByteArray,
  ): String {
    val descriptors = try {
      automation.executeShellCommandRw(
        RunnerClipboardCommandLine.command(runnerAPKPath, operation),
      )
    } catch (error: RuntimeException) {
      throw bridgeUnavailable(operation, error)
    }
    if (descriptors.size != 2) {
      descriptors.forEach(::closeQuietly)
      throw RunnerCommandError.capabilityUnavailable(
        "Android clipboard shell bridge returned an invalid pipe set.",
      )
    }
    val outputDescriptor = descriptors[0]
    val inputDescriptor = descriptors[1]
    try {
      ParcelFileDescriptor.AutoCloseOutputStream(inputDescriptor).use { output ->
        output.write(input)
        output.flush()
      }
      return parseOutput(operation, readCommandOutput(outputDescriptor))
    } catch (error: IOException) {
      closeQuietly(inputDescriptor)
      closeQuietly(outputDescriptor)
      throw bridgeUnavailable(operation, error)
    } catch (error: RuntimeException) {
      closeQuietly(inputDescriptor)
      closeQuietly(outputDescriptor)
      throw bridgeUnavailable(operation, error)
    }
  }

  private fun parseOutput(operation: String, output: String): String {
    output.lineSequence().forEach { line ->
      when {
        line.startsWith(OK_MARKER) -> return line.removePrefix(OK_MARKER)
        line.startsWith(ERROR_MARKER) -> {
          val message = decodeError(line.removePrefix(ERROR_MARKER))
          Log.d(LOG_TAG, "Clipboard $operation rejected by shell bridge: $message")
          throw RunnerCommandError.capabilityUnavailable(
            "Android clipboard $operation failed: $message",
          )
        }
      }
    }
    Log.d(LOG_TAG, "Clipboard $operation returned no marker (output bytes=${output.length}).")
    throw RunnerCommandError.capabilityUnavailable(
      "Android clipboard $operation shell bridge returned no protocol marker.",
    )
  }

  private fun readCommandOutput(descriptor: ParcelFileDescriptor): String =
    ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
      InputStreamReader(input, StandardCharsets.UTF_8).use { reader ->
        val output = StringBuilder()
        val buffer = CharArray(DEFAULT_BUFFER_SIZE)
        while (true) {
          val count = reader.read(buffer)
          if (count < 0) break
          if (output.length + count > MAXIMUM_SHELL_OUTPUT_CHARS) {
            throw RunnerCommandError.capabilityUnavailable(
              "Android clipboard shell output exceeds its bounded response limit.",
            )
          }
          output.append(buffer, 0, count)
        }
        output.toString()
      }
    }

  private fun decodeError(encoded: String): String = try {
    String(Base64.getDecoder().decode(encoded), StandardCharsets.UTF_8)
  } catch (error: IllegalArgumentException) {
    Log.d(LOG_TAG, "Clipboard shell bridge returned an invalid encoded error.", error)
    "invalid encoded error response"
  }

  private fun bridgeUnavailable(operation: String, cause: Throwable): RunnerCommandError {
    Log.d(LOG_TAG, "Clipboard $operation shell bridge failed.", cause)
    return RunnerCommandError.capabilityUnavailable(
      "Android clipboard $operation shell bridge failed.",
      cause,
    )
  }

  private fun closeQuietly(descriptor: ParcelFileDescriptor) {
    try {
      descriptor.close()
    } catch (error: IOException) {
      Log.d(LOG_TAG, "Unable to close an Android clipboard pipe after failure.", error)
    }
  }
}

/** Builds payload-free app_process argv and owns the Android streaming support probe. */
internal object RunnerClipboardCommandLine {
  private const val SHELL_MAIN = "app.vivaz.trail.runner.RunnerClipboardShell"
  private val operations = setOf("get", "set-stdin")

  fun supportsStreamingWrite(sdkInt: Int): Boolean = sdkInt >= Build.VERSION_CODES.S

  fun requireStreamingWrite(sdkInt: Int) {
    if (!supportsStreamingWrite(sdkInt)) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android API $sdkInt does not support streaming clipboard writes; Android 12 or newer " +
          "is required.",
      )
    }
  }

  fun command(runnerAPKPath: String, operation: String): String {
    if (!runnerAPKPath.matches(Regex("^/[A-Za-z0-9_./=+~:-]+$"))) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android Runner APK path contains unsupported shell characters.",
      )
    }
    if (operation !in operations) {
      throw RunnerCommandError.capabilityUnavailable("Android clipboard operation is invalid.")
    }
    return buildString {
      append("/system/bin/env CLASSPATH=")
      append(runnerAPKPath)
      append(" /system/bin/app_process / ")
      append(SHELL_MAIN)
      append(' ')
      append(operation)
    }
  }
}

/** Locale bridge: same one-shot app_process model as the clipboard bridge, text-only payloads. */
private object RunnerLocaleBridge {
  private const val LOG_TAG = "TrailRunnerLocale"
  private const val OK_MARKER = "TRAIL_LOCALE_OK:"
  private const val ERROR_MARKER = "TRAIL_LOCALE_ERROR:"
  private const val MAXIMUM_SHELL_OUTPUT_CHARS = 64 * 1_024

  fun run(automation: UiAutomation, runnerAPKPath: String, arguments: List<String>): List<String> {
    val operation = arguments.first()
    val command = RunnerLocaleCommandLine.command(runnerAPKPath, arguments)
    val output = try {
      readCommandOutput(automation.executeShellCommand(command))
    } catch (error: IOException) {
      throw bridgeUnavailable(operation, error)
    } catch (error: RuntimeException) {
      throw bridgeUnavailable(operation, error)
    }
    return parseTags(operation, parseOutput(operation, output))
  }

  private fun parseTags(operation: String, encoded: String): List<String> {
    val text = try {
      String(Base64.getDecoder().decode(encoded), StandardCharsets.UTF_8)
    } catch (error: IllegalArgumentException) {
      Log.d(LOG_TAG, "Locale $operation returned invalid base64.", error)
      throw RunnerCommandError.capabilityUnavailable(
        "Android locale shell bridge returned invalid base64.",
        error,
      )
    }
    val tags = if (text.isEmpty()) emptyList() else text.split(',')
    try {
      // The reply is bounded like a request, so a misbehaving shell cannot flood the protocol.
      if (tags.size > RunnerLocaleCodec.MAXIMUM_LANGUAGES) {
        throw RunnerProtocolException("locale shell returned too many tags")
      }
      tags.forEach { RunnerLocaleCodec.validate(listOf(it)) }
    } catch (error: RunnerProtocolException) {
      Log.d(LOG_TAG, "Locale $operation returned an invalid tag list.", error)
      throw RunnerCommandError.capabilityUnavailable(
        "Android locale shell bridge returned an invalid tag list.",
        error,
      )
    }
    return tags
  }

  private fun parseOutput(operation: String, output: String): String {
    output.lineSequence().forEach { line ->
      when {
        line.startsWith(OK_MARKER) -> return line.removePrefix(OK_MARKER)
        line.startsWith(ERROR_MARKER) -> {
          val message = decodeError(line.removePrefix(ERROR_MARKER))
          Log.d(LOG_TAG, "Locale $operation rejected by shell bridge: $message")
          throw RunnerCommandError.capabilityUnavailable(
            "Android locale $operation failed: $message",
          )
        }
      }
    }
    Log.d(LOG_TAG, "Locale $operation returned no marker (output bytes=${output.length}).")
    throw RunnerCommandError.capabilityUnavailable(
      "Android locale $operation shell bridge returned no protocol marker.",
    )
  }

  private fun readCommandOutput(descriptor: ParcelFileDescriptor): String =
    ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
      InputStreamReader(input, StandardCharsets.UTF_8).use { reader ->
        val output = StringBuilder()
        val buffer = CharArray(DEFAULT_BUFFER_SIZE)
        while (true) {
          val count = reader.read(buffer)
          if (count < 0) break
          if (output.length + count > MAXIMUM_SHELL_OUTPUT_CHARS) {
            throw RunnerCommandError.capabilityUnavailable(
              "Android locale shell output exceeds its bounded response limit.",
            )
          }
          output.append(buffer, 0, count)
        }
        output.toString()
      }
    }

  private fun decodeError(encoded: String): String = try {
    String(Base64.getDecoder().decode(encoded), StandardCharsets.UTF_8)
  } catch (error: IllegalArgumentException) {
    Log.d(LOG_TAG, "Locale shell bridge returned an invalid encoded error.", error)
    "invalid encoded error response"
  }

  private fun bridgeUnavailable(operation: String, cause: Throwable): RunnerCommandError {
    Log.d(LOG_TAG, "Locale $operation shell bridge failed.", cause)
    return RunnerCommandError.capabilityUnavailable(
      "Android locale $operation shell bridge failed.",
      cause,
    )
  }
}

/** Builds the locale app_process argv; tags are validated here, before anything reaches a shell. */
internal object RunnerLocaleCommandLine {
  private const val SHELL_MAIN = "app.vivaz.trail.runner.RunnerLocaleShell"
  private val apkPath = Regex("^/[A-Za-z0-9_./=+~:-]+$")
  private val tagList = Regex("^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$")

  fun command(runnerAPKPath: String, arguments: List<String>): String {
    if (!runnerAPKPath.matches(apkPath)) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android Runner APK path contains unsupported shell characters.",
      )
    }
    val valid = when (arguments.firstOrNull()) {
      "get" -> arguments.size == 1
      "set" -> arguments.size == 2 &&
        tagList.matches(arguments[1]) &&
        arguments[1].split(',').size <= RunnerLocaleCodec.MAXIMUM_LANGUAGES
      else -> false
    }
    if (!valid) {
      throw RunnerCommandError.capabilityUnavailable("Android locale operation is invalid.")
    }
    return buildString {
      append("/system/bin/env CLASSPATH=")
      append(runnerAPKPath)
      append(" /system/bin/app_process / ")
      append(SHELL_MAIN)
      arguments.forEach {
        append(' ')
        append(it)
      }
    }
  }
}

@Suppress("DEPRECATION")
private fun recycle(node: AccessibilityNodeInfo?) {
  node?.recycle()
}

@Suppress("DEPRECATION")
private fun recycle(window: AccessibilityWindowInfo) {
  window.recycle()
}

private fun Rect.payload(scale: Double): RunnerScreenRectPayload = screenRectFromPixels(
  left = left,
  top = top,
  width = width(),
  height = height(),
  density = scale,
)
