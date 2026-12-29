package app.vivaz.trail.runner

import android.app.UiAutomation
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.InputDevice
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import java.util.ArrayDeque
import java.util.Collections
import java.util.IdentityHashMap
import java.util.concurrent.TimeoutException
import kotlin.math.max

internal interface RunnerInputService {
  @Throws(RunnerCommandError::class, RunnerInputOutcomeUnknownException::class)
  fun perform(request: RunnerActionRequestPayload): RunnerActionPerformedPayload

  @Throws(RunnerCommandError::class, RunnerInputOutcomeUnknownException::class)
  fun performInteractivePointer(
    request: RunnerPointerRequestPayload,
  ): RunnerPointerPerformedPayload = throw RunnerCommandError.capabilityUnavailable(
    "This Runner was launched without Android pointer dispatch.",
  )

  fun close() = Unit
}

internal object UnavailableRunnerInputService : RunnerInputService {
  override fun perform(request: RunnerActionRequestPayload): RunnerActionPerformedPayload =
    throw RunnerCommandError.capabilityUnavailable(
      "This Runner was launched without Android input dispatch.",
    )
}

/** Android input on the same warmed UiAutomation owned by this Runner generation. */
internal class AndroidRunnerInputService(
  private val automation: UiAutomation,
  private val outputService: RunnerOutputService,
  private val monotonicNanoseconds: () -> Long = System::nanoTime,
) : RunnerInputService {
  private val characterMap = KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD)
  private val touchscreenDeviceID = RunnerMotionEventContract.VIRTUAL_DEVICE_ID
  private val interactivePointerLifecycle = RunnerInteractivePointerLifecycle(
    screenGeometry = outputService::screenGeometry,
    nowMilliseconds = SystemClock::uptimeMillis,
    sleepMilliseconds = SystemClock::sleep,
    inject = { injection -> dispatcher().dispatchInteractivePointer(injection) },
    logCleanupFailure = { gestureID, error ->
      val safeGestureID = gestureID
        .replace('\n', ' ')
        .replace('\r', ' ')
        .take(128)
      Log.d(
        LOG_TAG,
        "Best-effort pointer cancellation failed for gestureID=$safeGestureID.",
        error,
      )
    },
  )

  override fun perform(request: RunnerActionRequestPayload): RunnerActionPerformedPayload {
    interactivePointerLifecycle.requireIdleForFiniteAction()
    val resolutionStarted = monotonicNanoseconds()
    val prepared = prepare(request)
    val resolved: ResolvedInput
    try {
      resolved = try {
        prepared.resolve()
      } catch (error: RunnerAccessibilityCaptureException) {
        throw RunnerCommandError.capabilityUnavailable(
          "Android accessibility became unavailable before input dispatch.",
          error,
        )
      }
      val resolutionFinished = monotonicNanoseconds()
      val dispatchStarted = monotonicNanoseconds()
      Log.d(LOG_TAG, "Dispatching Runner input kind=${request.kind} scope=${request.scope}")
      val touchLog = RunnerTouchLog(SystemClock.uptimeMillis())
      activeTouchLog = touchLog
      try {
        resolved.dispatch()
      } finally {
        activeTouchLog = null
      }
      val dispatchFinished = monotonicNanoseconds()
      Log.d(LOG_TAG, "Runner input acknowledged kind=${request.kind} scope=${request.scope}")
      val pixelTouches = touchLog.touches
      val touches = if (pixelTouches.isEmpty()) {
        emptyList()
      } else {
        val geometry = resolved.resolution?.geometry ?: outputService.screenGeometry()
        pixelTouches.map { it.normalized(geometry) }
      }
      return RunnerActionPerformedPayload(
        actionID = request.actionID,
        scope = request.scope,
        kind = request.kind,
        resolution = resolved.resolution,
        resolutionNanoseconds = nonNegativeDelta(resolutionStarted, resolutionFinished),
        dispatchNanoseconds = nonNegativeDelta(dispatchStarted, dispatchFinished),
        touches = touches,
      )
    } finally {
      prepared.close()
    }
  }

  override fun performInteractivePointer(
    request: RunnerPointerRequestPayload,
  ): RunnerPointerPerformedPayload = interactivePointerLifecycle.perform(request)

  override fun close() = interactivePointerLifecycle.close()

  private fun prepare(request: RunnerActionRequestPayload): PreparedInput = when (request.scope) {
    "physical" -> preparePhysical(request)
    "element" -> prepareElement(request)
    else -> throw RunnerCommandError.invalidArgument("Input scope is invalid.")
  }

  private fun preparePhysical(request: RunnerActionRequestPayload): PreparedInput = when (request.kind) {
    "tap", "doubleTap", "longPress", "swipe", "drag" -> {
      PreparedInput {
        val geometry = outputService.screenGeometry()
        val point = normalizedPointInPixels(requireNotNull(request.point), geometry)
        val endPoint = request.endPoint?.let { normalizedPointInPixels(it, geometry) }
        ResolvedInput(
          resolution = RunnerActionResolutionPayload(
            method = "explicitPoint",
            point = request.point,
            endPoint = request.endPoint,
            geometry = geometry,
          ),
        ) { dispatcher().dispatchMotion(request, point, endPoint) }
      }
    }
    "type" -> {
      val focused = resolveFocusedInput()
      val text = requireNotNull(request.text)
      val keyEvents = characterMap.getEvents(text.toCharArray())
      if (keyEvents == null && !focused.supportsSetText) {
        focused.close()
        throw RunnerCommandError.inputUnsupported(
          "The focused Android field cannot accept the requested Unicode text.",
        )
      }
      PreparedInput(closeOperation = focused::close) {
        focused.requireFocusedEditable()
        ResolvedInput(resolution = null) {
          val dispatch = dispatcher()
          when {
            keyEvents == null -> dispatch.dispatchSetText(focused, text)
            text.length > 1 && !focused.password && focused.supportsSetText ->
              dispatch.dispatchFocusedText(focused, text, keyEvents)
            else -> dispatch.dispatchCharacterEvents(keyEvents)
          }
        }
      }
    }
    "pressKey" -> PreparedInput {
      ResolvedInput(resolution = null) {
        dispatcher().dispatchKeyCode(keyCode(requireNotNull(request.key)))
      }
    }
    "home" -> PreparedInput {
      ResolvedInput(resolution = null) {
        dispatcher().dispatchKeyCode(KeyEvent.KEYCODE_HOME)
      }
    }
    "back" -> PreparedInput {
      ResolvedInput(resolution = null) {
        dispatcher().dispatchKeyCode(KeyEvent.KEYCODE_BACK)
      }
    }
    "appSwitcher" -> PreparedInput {
      ResolvedInput(resolution = null) {
        dispatcher().dispatchKeyCode(KeyEvent.KEYCODE_APP_SWITCH)
      }
    }
    else -> throw RunnerCommandError.invalidArgument("Physical input kind is invalid.")
  }

  private fun prepareElement(request: RunnerActionRequestPayload): PreparedInput {
    val applicationID = requireNotNull(request.applicationID)
    val target = requireNotNull(request.target)
    if (target.role != null && target.role !in RunnerAndroidRoleMapper.canonicalRoles) {
      throw RunnerCommandError.invalidArgument("Element target role is invalid.")
    }
    val resolved = resolveElement(applicationID, target)
    val node = resolved.node
    // The window that owns the target: the application, or a system dialog covering it (C2).
    val owner = resolved.ownerPackage
    try {
      return PreparedInput(
        closeOperation = node::close,
      ) {
        requireInputOwnerUnchanged(applicationID, owner)
        node.revalidate(owner, target)
        val geometry = outputService.screenGeometry()
        val bounds = node.requireActionableBounds(geometry, ::keyboardBounds)
        if ((request.kind == "type" || request.kind == "fill") && !node.editable) {
          throw RunnerCommandError.targetNotActionable(
            "The selected Android element cannot accept text input.",
          )
        }
        val text = request.text
        if (request.kind == "type" || request.kind == "fill") {
          requireDirectedTextAction(target, node.supportsSetText)
          requireInsertableField(node.password, replaces = request.kind == "fill")
        }
        val point = bounds.center()
        val resolution = nativeElementResolution(target, bounds, geometry.scale)
        val focusedAtResolution = node.focused
        ResolvedInput(resolution) {
          requireInputOwnerUnchanged(applicationID, owner)
          val dispatch = dispatcher()
          when (request.kind) {
            "tap", "doubleTap", "longPress" -> dispatch.dispatchMotion(request, point, null)
            "type", "fill" -> dispatch.dispatchElementText(
              node, point, owner, target, focusedAtResolution, requireNotNull(text),
              replace = request.kind == "fill",
            )
            else -> throw RunnerCommandError.invalidArgument("Element input kind is invalid.")
          }
        }
      }
    } catch (error: Throwable) {
      node.close()
      throw error
    }
  }

  /**
   * Native fence at the final synchronous boundary before the first input mutation. A target in a
   * system dialog is fenced on that dialog's window still being there: the covered application has
   * no window in the accessibility list while the dialog is up.
   */
  private fun requireInputOwnerUnchanged(applicationID: String, owner: String) {
    if (owner == applicationID) {
      requireApplicationContextUnchanged(applicationID)
      return
    }
    val dialogs = systemDialogRootEntries(applicationID)
    try {
      if (dialogs.none { it.root.packageName == owner }) {
        throw RunnerCommandError.applicationContextChanged(
          "The system dialog from $owner closed before Android input dispatch.",
        )
      }
    } finally {
      dialogs.forEach { it.root.close() }
    }
  }

  private fun requireApplicationContextUnchanged(applicationID: String) {
    val roots = applicationRootEntries(applicationID)
    try {
      val foreground = roots.any { entry ->
        RunnerInputWindowSnapshot(
          kind = RunnerObservedWindowKind.APPLICATION,
          applicationID = entry.root.packageName,
          active = entry.active,
          focused = entry.focused,
        ).provesForeground(applicationID)
      }
      if (!foreground) {
        throw RunnerCommandError.applicationContextChanged(
          "Application $applicationID changed before Android input dispatch.",
        )
      }
    } finally {
      roots.forEach { it.root.close() }
    }
  }

  private fun resolveFocusedInput(): AndroidInputNode {
    val roots = applicationRootEntries(applicationID = null).map(RootEntry::root)
    try {
      // Platform focus lookup is the hot path. Compose can expose `isFocused`
      // while returning nil here, so a bounded ownership-safe DFS follows only on miss.
      for (root in roots.asReversed()) {
        val focused = readNode { root.node.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) }
        if (focused != null) {
          val result = AndroidInputNode(focused)
          try {
            if (result.focusState().isFocusedEditable) return result
          } catch (error: Throwable) {
            result.close()
            throw error
          }
          result.close()
        }
      }
      return resolveFocusedInputByTraversal(roots)
    } catch (error: RunnerAccessibilityCaptureException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android accessibility became unavailable while resolving focused input.",
        error,
      )
    } finally {
      roots.forEach(AndroidInputNode::close)
    }
  }

  private fun resolveFocusedInputByTraversal(roots: List<AndroidInputNode>): AndroidInputNode {
    val pending = ArrayDeque<AndroidInputNode>()
    val selection = RunnerFocusedInputSelection()
    var selected: AndroidInputNode? = null
    try {
      roots.asReversed().forEach { root -> pending.addLast(root.copy()) }
      while (pending.isNotEmpty()) {
        val node = pending.removeLast()
        try {
          if (selection.observe(node.focusState())) selected = node.copy()
          val children = node.children()
          children.asReversed().forEach(pending::addLast)
        } finally {
          node.close()
        }
      }
      return selected ?: throw RunnerCommandError.targetNotActionable(
        "Android has no focused editable field.",
      )
    } catch (error: Throwable) {
      selected?.close()
      throw error
    } finally {
      while (pending.isNotEmpty()) pending.removeLast().close()
    }
  }

  private data class ResolvedElement(val node: AndroidInputNode, val ownerPackage: String)

  /**
   * Resolves an element target. While a system dialog covers the application (C2) only that dialog
   * can take input: a target in it resolves there, anything else is `system_overlay_present` (the
   * application below is covered, and Android does not even list its window).
   */
  private fun resolveElement(
    applicationID: String,
    target: RunnerElementTargetPayload,
  ): ResolvedElement {
    val dialogRoots = systemDialogRootEntries(applicationID).map(RootEntry::root)
    if (dialogRoots.isNotEmpty()) {
      val owners = dialogRoots.mapNotNull(AndroidInputNode::packageName).toSet()
      val node = searchElement(dialogRoots, target) { packageName -> packageName in owners }
        ?: throw RunnerCommandError.systemOverlayPresent(
          "A system dialog from ${owners.sorted().joinToString()} covers $applicationID and the " +
            "target is not in it.",
        )
      val owner = node.packageName
      if (owner == null) {
        node.close()
        throw RunnerCommandError.targetNotFound("The Android input target moved or disappeared before dispatch.")
      }
      return ResolvedElement(node, owner)
    }
    val roots = applicationRootEntries(applicationID).map(RootEntry::root)
    if (roots.isEmpty()) {
      throw RunnerCommandError.applicationNotForeground(
        "Application $applicationID is not in the foreground accessibility windows.",
      )
    }
    val node = searchElement(roots, target) { packageName -> packageName == applicationID }
      ?: throw RunnerCommandError.targetNotFound(
        if (target.ordinal == null) "No Android element matched the target."
        else "No Android element matched the target at the requested ordinal.",
      )
    return ResolvedElement(node, applicationID)
  }

  /** Depth-first over [roots] (which it closes); returns the match or `null`. */
  private fun searchElement(
    roots: List<AndroidInputNode>,
    target: RunnerElementTargetPayload,
    acceptsPackage: (String?) -> Boolean,
  ): AndroidInputNode? {
    val pending = ArrayDeque<AndroidInputNode>()
    roots.asReversed().forEach(pending::addLast)
    var matchCount = 0
    var selected: AndroidInputNode? = null
    try {
      while (pending.isNotEmpty()) {
        val node = pending.removeLast()
        try {
          val matches = acceptsPackage(node.packageName) && node.snapshot().matches(target)
          if (matches) {
            if (target.ordinal == null) {
              if (selected != null) {
                throw RunnerCommandError.targetAmbiguous(
                  "More than one Android element matched the target; provide an ordinal.",
                )
              }
              selected = node.copy()
            } else if (matchCount == target.ordinal) {
              selected = node.copy()
              break
            }
            matchCount += 1
          }
          val children = node.children()
          children.asReversed().forEach(pending::addLast)
        } finally {
          node.close()
        }
      }
      return selected
    } catch (error: RunnerAccessibilityCaptureException) {
      selected?.close()
      throw RunnerCommandError.capabilityUnavailable(
        "Android accessibility became unavailable while resolving the input target.",
        error,
      )
    } catch (error: Throwable) {
      selected?.close()
      throw error
    } finally {
      while (pending.isNotEmpty()) pending.removeLast().close()
    }
  }

  private fun applicationRootEntries(applicationID: String?): List<RootEntry> =
    rootEntries { kind, packageName ->
      kind == RunnerObservedWindowKind.APPLICATION &&
        (applicationID == null || packageName == applicationID)
    }

  /** Windows of system dialogs covering [applicationID] (C2). */
  private fun systemDialogRootEntries(applicationID: String): List<RootEntry> =
    rootEntries { kind, packageName -> RunnerSystemDialogs.isSystemDialog(kind, packageName, applicationID) }

  private fun rootEntries(accepts: (RunnerObservedWindowKind, String?) -> Boolean): List<RootEntry> {
    val roots = ArrayList<RootEntry>()
    val windows = try {
      automation.windows
    } catch (error: SecurityException) {
      throw RunnerCommandError.capabilityUnavailable("Android input cannot read accessibility windows.", error)
    } catch (error: IllegalStateException) {
      throw RunnerCommandError.capabilityUnavailable("Android UiAutomation is no longer available.", error)
    }
    val remainingWindows = Collections.newSetFromMap(
      IdentityHashMap<AccessibilityWindowInfo, Boolean>(),
    ).apply { addAll(windows) }
    try {
      windows.forEachIndexed { order, window ->
        try {
          val kind = windowKind(readNode { window.type })
          if (kind != RunnerObservedWindowKind.APPLICATION && kind != RunnerObservedWindowKind.SYSTEM) {
            return@forEachIndexed
          }
          val root = readNode { window.root } ?: return@forEachIndexed
          val wrapped = AndroidInputNode(root)
          try {
            if (accepts(kind, wrapped.packageName)) {
              roots += RootEntry(
                layer = readNode { window.layer },
                order = order,
                active = readNode { window.isActive },
                focused = readNode { window.isFocused },
                root = wrapped,
              )
            } else {
              wrapped.close()
            }
          } catch (error: Throwable) {
            wrapped.close()
            throw error
          }
        } finally {
          remainingWindows.remove(window)
          recycleWindow(window)
        }
      }
    } catch (error: RunnerAccessibilityCaptureException) {
      roots.forEach { it.root.close() }
      throw RunnerCommandError.capabilityUnavailable(
        "Android accessibility became unavailable while reading input roots.",
        error,
      )
    } finally {
      remainingWindows.forEach(::recycleWindow)
    }
    return roots.sortedWith(compareBy<RootEntry> { it.layer }.thenBy { it.order })
  }

  /** Where the on-screen keyboard is. Only words a refusal, so a failed read answers none. */
  private fun keyboardBounds(): List<RunnerPixelRect> {
    var windows = emptyList<AccessibilityWindowInfo>()
    return try {
      windows = automation.windows
      windows
        .filter { windowKind(it.type) == RunnerObservedWindowKind.INPUT_METHOD }
        .map { window ->
          val bounds = Rect().also(window::getBoundsInScreen)
          RunnerPixelRect(bounds.left, bounds.top, bounds.right, bounds.bottom)
        }
        .filter(RunnerPixelRect::isNonEmpty)
    } catch (error: SecurityException) {
      Log.d(LOG_TAG, "The keyboard's window could not be read for a refused target.", error)
      emptyList()
    } catch (error: IllegalStateException) {
      Log.d(LOG_TAG, "The keyboard's window could not be read for a refused target.", error)
      emptyList()
    } finally {
      for (window in windows) recycleWindow(window)
    }
  }

  /** The touches of the action being dispatched; set by `perform` around its dispatch. */
  private var activeTouchLog: RunnerTouchLog? = null

  private fun dispatcher(): AndroidInputDispatcher = AndroidInputDispatcher(
    automation = automation,
    characterMap = characterMap,
    focusedInputResolver = ::resolveFocusedInput,
    touchscreenDeviceID = { touchscreenDeviceID },
    touchLog = activeTouchLog,
  )

  private fun keyCode(key: String): Int = when (key) {
    "return" -> KeyEvent.KEYCODE_ENTER
    "deleteBackward" -> KeyEvent.KEYCODE_DEL
    "tab" -> KeyEvent.KEYCODE_TAB
    "escape" -> KeyEvent.KEYCODE_ESCAPE
    "space" -> KeyEvent.KEYCODE_SPACE
    "arrowUp" -> KeyEvent.KEYCODE_DPAD_UP
    "arrowDown" -> KeyEvent.KEYCODE_DPAD_DOWN
    "arrowLeft" -> KeyEvent.KEYCODE_DPAD_LEFT
    "arrowRight" -> KeyEvent.KEYCODE_DPAD_RIGHT
    else -> throw RunnerCommandError.invalidArgument("Input key is invalid.")
  }

  private fun windowKind(type: Int): RunnerObservedWindowKind = when (type) {
    AccessibilityWindowInfo.TYPE_APPLICATION -> RunnerObservedWindowKind.APPLICATION
    AccessibilityWindowInfo.TYPE_INPUT_METHOD -> RunnerObservedWindowKind.INPUT_METHOD
    AccessibilityWindowInfo.TYPE_SYSTEM -> RunnerObservedWindowKind.SYSTEM
    else -> RunnerObservedWindowKind.OTHER
  }

  private data class RootEntry(
    val layer: Int,
    val order: Int,
    val active: Boolean,
    val focused: Boolean,
    val root: AndroidInputNode,
  )

  private class PreparedInput(
    private val closeOperation: () -> Unit = {},
    val resolve: () -> ResolvedInput,
  ) {
    fun close() = closeOperation()
  }

  private class ResolvedInput(
    val resolution: RunnerActionResolutionPayload?,
    val dispatch: () -> Unit,
  )

  private companion object {
    fun nonNegativeDelta(start: Long, end: Long): Long = max(0, end - start)
  }
}

private class AndroidInputDispatcher(
  private val automation: UiAutomation,
  private val characterMap: KeyCharacterMap,
  private val focusedInputResolver: () -> AndroidInputNode,
  private val touchscreenDeviceID: () -> Int,
  private val touchLog: RunnerTouchLog?,
) {
  private var mutationAttempted = false

  fun dispatchMotion(
    request: RunnerActionRequestPayload,
    point: RunnerPixelPoint,
    endPoint: RunnerPixelPoint?,
  ) {
    when (request.kind) {
      "tap" -> tap(point)
      "doubleTap" -> {
        tap(point)
        SystemClock.sleep(DOUBLE_TAP_GAP_MILLISECONDS)
        tap(point)
      }
      "longPress" -> press(point, requireNotNull(request.durationMilliseconds))
      "swipe" -> move(point, requireNotNull(endPoint), holdMilliseconds = 0, requireNotNull(request.durationMilliseconds))
      "drag" -> move(
        point,
        requireNotNull(endPoint),
        requireNotNull(request.holdDurationMilliseconds),
        requireNotNull(request.durationMilliseconds),
      )
      else -> throw RunnerCommandError.invalidArgument("Motion input kind is invalid.")
    }
  }

  fun dispatchInteractivePointer(injection: RunnerPointerInjection) {
    val action = when (injection.action) {
      RunnerPointerInjectionAction.DOWN -> MotionEvent.ACTION_DOWN
      RunnerPointerInjectionAction.MOVE -> MotionEvent.ACTION_MOVE
      RunnerPointerInjectionAction.UP -> MotionEvent.ACTION_UP
      RunnerPointerInjectionAction.CANCEL -> MotionEvent.ACTION_CANCEL
    }
    inject(
      motion(
        downTime = injection.downTimeMilliseconds,
        eventTime = injection.eventTimeMilliseconds,
        action = action,
        point = injection.point,
      ),
      RunnerMotionEventContract.waitForDispatch(action),
    )
  }

  fun dispatchCharacterEvents(events: Array<KeyEvent>) {
    events.forEach { event ->
      val current = KeyEvent.changeTimeRepeat(
        event,
        SystemClock.uptimeMillis(),
        event.repeatCount,
      ).withKeyboardSource()
      inject(current)
    }
  }

  fun dispatchKeyCode(keyCode: Int) {
    val characterEvents = RunnerKeyEventContract.textCharacter(keyCode)?.let { character ->
      characterMap.getEvents(charArrayOf(character))
    }
    if (characterEvents != null) {
      dispatchCharacterEvents(characterEvents)
      return
    }
    val downTime = SystemClock.uptimeMillis()
    inject(KeyEvent(downTime, downTime, KeyEvent.ACTION_DOWN, keyCode, 0).withKeyboardSource())
    val upTime = pacedMotionEventTimeMilliseconds(
      targetMilliseconds = downTime + RunnerMotionEventContract.MINIMUM_KEY_HOLD_MILLISECONDS,
      nowMilliseconds = SystemClock::uptimeMillis,
      sleepMilliseconds = SystemClock::sleep,
    )
    inject(KeyEvent(downTime, upTime, KeyEvent.ACTION_UP, keyCode, 0).withKeyboardSource())
  }

  /** Global key events follow focus even if it moves during injection. One node action also
   * removes the interval between clearing the field and inserting the requested value. */
  fun dispatchElementText(
    node: AndroidInputNode,
    point: RunnerPixelPoint,
    applicationID: String,
    target: RunnerElementTargetPayload,
    focusedAtResolution: Boolean,
    text: String,
    replace: Boolean,
  ) = withFocusedElement(node, point, applicationID, target, focusedAtResolution) { focused ->
    val initial = focused.editingState()
    val replacement = editResolvedField(
      resolved = node.node,
      focused = focused.node,
      refresh = { node.refresh() },
      ready = {
        node.focusState().isFocusedEditable && node.packageName == applicationID &&
          node.snapshot().matches(target) && node.supportsSetText && (replace || !node.password)
      },
      write = {
        val value = if (replace) text else initial.inserting(text, node.editingState())
        if (Thread.currentThread().isInterrupted) throw targetDivergence(false)
        setWholeText(node, value)
        value
      },
    )
    // A password's text is never read, so nothing tells whether it holds what was written: the host
    // reports the field as secure, without a value.
    if (node.password) return@withFocusedElement
    val observed = awaitWrittenText(
      before = initial.text,
      written = replacement,
      timeoutMilliseconds = WRITE_SETTLE_TIMEOUT_MILLISECONDS,
      pollMilliseconds = WRITE_SETTLE_POLL_MILLISECONDS,
      nowMilliseconds = SystemClock::uptimeMillis,
      sleepMilliseconds = SystemClock::sleep,
    ) { if (node.refresh()) node.editingState().text else null }
    if (Thread.currentThread().isInterrupted || observed == null ||
      (observed == initial.text && !showsWrittenText(observed, replacement))
    ) {
      Log.d(LOG_TAG, "Field still showed its previous text after ACTION_SET_TEXT; outcome unknown. read=${observed != null}")
      throw targetDivergence(true)
    }
  }

  private fun withFocusedElement(
    node: AndroidInputNode,
    point: RunnerPixelPoint,
    applicationID: String,
    target: RunnerElementTargetPayload,
    focusedAtResolution: Boolean,
    operation: (AndroidInputNode) -> Unit,
  ) {
    try {
      val focused = acquireTextEntryFocus(
        resolvedNode = node,
        focusedAtResolution = focusedAtResolution,
        isFocused = { candidate ->
          candidate.refresh() && candidate.focusState().isFocusedEditable
        },
        focusByTap = {
          tap(point)
          // The tap may change focus without invalidating Compose's cached accessibility nodes.
          // Refresh before the outcome fence so the acknowledgement is based on the live target.
          refreshRunnerAccessibilityCache(automation)
          awaitFocusedTarget(applicationID, target, node)
        },
        awaitInputIdle = { awaitInputIdle("focus") },
        release = AndroidInputNode::close,
        // Only a tap has gone out, on a field the request already proved editable: no text was
        // typed, so a field that loses or never takes focus is a refusal the caller can retry,
        // not an unknown outcome.
        lostFocus = { throw targetDivergence(mutationAttempted = false) },
        neverFocused = {
          throw RunnerCommandError.targetNotActionable(
            "The field was tapped but did not take input focus within " +
              "${FOCUS_HANDOFF_TIMEOUT_MILLISECONDS / 1_000} s, so nothing was typed.",
          )
        },
        onInputNotIdle = { logInputNotIdle("focus") },
      )
      try {
        // Even when the original node still claims focus, ask the input service for
        // the receiver. A cached flag alone cannot identify a keyboard destination.
        val receiver = focusedInputResolver()
        try {
          if (receiver.node != focused.node || !receiver.refresh() || !receiver.focusState().isFocusedEditable) {
            throw targetDivergence(false)
          }
          operation(receiver)
        } finally {
          receiver.close()
        }
      } finally {
        if (focused !== node) focused.close()
      }
    } catch (error: RunnerAccessibilityCaptureException) {
      throw accessibilityFailure(error)
    }
  }

  fun dispatchFocusedText(node: AndroidInputNode, text: String, events: Array<KeyEvent>) {
    try {
      val before = node.editingState()
      if (!before.canCommitText(text)) {
        dispatchCharacterEvents(events)
        return
      }
      // Synchronous key dispatch can time out after a prefix. Commit the complete
      // edit once, with the selection and existing value verified immediately beforehand.
      node.requireFocusedEditable()
      if (node.password) throw targetDivergence(mutationAttempted = false)
      setWholeText(node, before.inserting(text, node.editingState()))
    } catch (error: RunnerAccessibilityCaptureException) {
      throw accessibilityFailure(error)
    }
  }

  fun dispatchSetText(node: AndroidInputNode, text: String) {
    try {
      setWholeText(node, node.insertion(text))
    } catch (error: RunnerAccessibilityCaptureException) {
      throw accessibilityFailure(error)
    }
  }

  private fun setWholeText(node: AndroidInputNode, replacement: String) {
    try {
      if (!node.supportsSetText) unsupportedOrUnknown(
        "The focused Android field does not support ACTION_SET_TEXT.",
      )
      mutationAttempted = true
      val arguments = Bundle().apply {
        putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, replacement)
      }
      val accepted = try {
        node.node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)
      } catch (error: RuntimeException) {
        throw RunnerInputOutcomeUnknownException("Android text dispatch failed after mutation began.", error)
      }
      if (!accepted) unknown("Android rejected ACTION_SET_TEXT after mutation dispatch began.")
    } catch (error: RunnerAccessibilityCaptureException) {
      throw accessibilityFailure(error)
    }
  }

  /**
   * `UiAutomation.waitForIdle` measures quiet from the last accessibility event this connection
   * received, so a screen that settled before the call returns at once. `false` when the stream
   * kept posting past the bound.
   */
  private fun awaitInputIdle(phase: String): Boolean {
    val started = SystemClock.uptimeMillis()
    val idle = try {
      automation.waitForIdle(INPUT_IDLE_MILLISECONDS, INPUT_IDLE_TIMEOUT_MILLISECONDS)
      true
    } catch (error: TimeoutException) {
      false
    } catch (error: IllegalStateException) {
      if (mutationAttempted) {
        throw RunnerInputOutcomeUnknownException("Android accessibility disconnected during text input.", error)
      }
      throw RunnerCommandError.capabilityUnavailable(
        "Android accessibility disconnected before text input.",
        error,
      )
    }
    // Diagnostic kept on purpose: tells a device run which gate held the keys and for how long.
    Log.d(LOG_TAG, "Text input readiness after $phase: idle=$idle waited=${SystemClock.uptimeMillis() - started} ms")
    return idle
  }

  private fun logInputNotIdle(phase: String) = Log.d(
    LOG_TAG,
    "Accessibility events did not go quiet within $INPUT_IDLE_TIMEOUT_MILLISECONDS ms after $phase; typing anyway.",
  )

  private fun awaitFocusedTarget(
    applicationID: String,
    target: RunnerElementTargetPayload,
    resolved: AndroidInputNode,
  ): AndroidInputNode? = acquireBounded(
    timeoutMilliseconds = FOCUS_HANDOFF_TIMEOUT_MILLISECONDS,
    pollMilliseconds = FOCUS_HANDOFF_POLL_MILLISECONDS,
    nowMilliseconds = SystemClock::uptimeMillis,
    sleepMilliseconds = SystemClock::sleep,
    discardLateValue = AndroidInputNode::close,
  ) {
    val focused = try {
      focusedInputResolver()
    } catch (error: RunnerCommandError) {
      if (error.code == RunnerCommandError.TARGET_NOT_ACTIONABLE) return@acquireBounded null
      unknown("Android input focus became ambiguous after target dispatch.", error)
    } catch (error: RunnerAccessibilityCaptureException) {
      unknown("Android input focus became unavailable after target dispatch.", error)
    }
    var accepted = false
    try {
      accepted = focused.node == resolved.node && focused.refresh() && focused.focusState().isFocusedEditable &&
        focused.packageName == applicationID && focused.snapshot().matches(target)
      if (accepted) focused else null
    } finally {
      if (!accepted) focused.close()
    }
  }

  private fun tap(point: RunnerPixelPoint) = press(
    point,
    RunnerMotionEventContract.MINIMUM_TAP_HOLD_MILLISECONDS,
  )

  private fun press(point: RunnerPixelPoint, durationMilliseconds: Long) {
    val downTime = SystemClock.uptimeMillis()
    inject(
      motion(downTime, downTime, MotionEvent.ACTION_DOWN, point),
      RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_DOWN),
    )
    // Recorded once the finger is down: a press that never landed shows nothing.
    if (durationMilliseconds <= RunnerMotionEventContract.MINIMUM_TAP_HOLD_MILLISECONDS) {
      touchLog?.record("tap", listOf(RunnerTouchPixelPoint(point, 0)), 0, downTime)
    } else {
      touchLog?.record(
        "longPress",
        listOf(RunnerTouchPixelPoint(point, 0), RunnerTouchPixelPoint(point, durationMilliseconds)),
        durationMilliseconds,
        downTime,
      )
    }
    SystemClock.sleep(durationMilliseconds)
    inject(
      motion(downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, point),
      RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_UP),
    )
  }

  private fun move(
    from: RunnerPixelPoint,
    to: RunnerPixelPoint,
    holdMilliseconds: Long,
    durationMilliseconds: Long,
  ) {
    val downTime = SystemClock.uptimeMillis()
    inject(
      motion(downTime, downTime, MotionEvent.ACTION_DOWN, from),
      RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_DOWN),
    )
    val total = holdMilliseconds + durationMilliseconds
    touchLog?.record(
      if (holdMilliseconds > 0) "drag" else "swipe",
      buildList {
        add(RunnerTouchPixelPoint(from, 0))
        if (holdMilliseconds > 0) add(RunnerTouchPixelPoint(from, holdMilliseconds))
        add(RunnerTouchPixelPoint(to, total))
      },
      total,
      downTime,
    )
    if (holdMilliseconds > 0) SystemClock.sleep(holdMilliseconds)
    val movementBase = movementStart(downTime, holdMilliseconds, SystemClock.uptimeMillis())
    val frames = syntheticMoveFrames(movementBase, durationMilliseconds)
    var next = 0
    while (next < frames.size) {
      val due = dueMoveFrame(frames, next, SystemClock.uptimeMillis())
      val frame = frames[due]
      next = due + 1
      val eventTime = pacedMotionEventTimeMilliseconds(
        targetMilliseconds = frame.eventTimeMilliseconds,
        nowMilliseconds = SystemClock::uptimeMillis,
        sleepMilliseconds = SystemClock::sleep,
      )
      val progress = moveProgress(movementBase, durationMilliseconds, eventTime)
      val point = RunnerPixelPoint(
        x = (from.x.toDouble() + (to.x - from.x) * progress).toFloat(),
        y = (from.y.toDouble() + (to.y - from.y) * progress).toFloat(),
      )
      inject(
        motion(downTime, eventTime, MotionEvent.ACTION_MOVE, point),
        frame.waitForDispatch,
      )
    }
    val upTime = pacedMotionEventTimeMilliseconds(
      targetMilliseconds = movementBase + durationMilliseconds,
      nowMilliseconds = SystemClock::uptimeMillis,
      sleepMilliseconds = SystemClock::sleep,
    )
    inject(
      motion(downTime, upTime, MotionEvent.ACTION_UP, to),
      RunnerMotionEventContract.waitForDispatch(MotionEvent.ACTION_UP),
    )
  }

  private fun motion(
    downTime: Long,
    eventTime: Long,
    action: Int,
    point: RunnerPixelPoint,
  ): MotionEvent {
    val properties = arrayOf(MotionEvent.PointerProperties().apply {
      id = RunnerMotionEventContract.POINTER_ID
      toolType = RunnerMotionEventContract.TOOL_TYPE
    })
    val coordinates = arrayOf(MotionEvent.PointerCoords().apply {
      size = RunnerMotionEventContract.SIZE
      setAxisValue(MotionEvent.AXIS_X, point.x)
      setAxisValue(MotionEvent.AXIS_Y, point.y)
      setAxisValue(MotionEvent.AXIS_PRESSURE, RunnerMotionEventContract.pressure(action))
    })
    val deviceID = touchscreenDeviceID()
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
      MotionEvent.obtain(
        downTime,
        eventTime,
        action,
        RunnerMotionEventContract.POINTER_COUNT,
        properties,
        coordinates,
        0,
        0,
        1.0f,
        1.0f,
        deviceID,
        0,
        RunnerMotionEventContract.SOURCE,
        Display.DEFAULT_DISPLAY,
        0,
        MotionEvent.CLASSIFICATION_NONE,
      ) ?: throw RunnerCommandError.inputUnsupported(
        "Android could not construct a touchscreen MotionEvent.",
      )
    } else {
      @Suppress("DEPRECATION")
      MotionEvent.obtain(
        downTime,
        eventTime,
        action,
        RunnerMotionEventContract.POINTER_COUNT,
        properties,
        coordinates,
        0,
        0,
        1.0f,
        1.0f,
        deviceID,
        0,
        RunnerMotionEventContract.SOURCE,
        0,
      ).apply { source = RunnerMotionEventContract.SOURCE }
    }
  }

  private fun inject(event: android.view.InputEvent, waitForDispatch: Boolean = true) {
    mutationAttempted = true
    val accepted = try {
      automation.injectInputEvent(event, waitForDispatch)
    } catch (error: RuntimeException) {
      recycleInputEvent(event)
      throw RunnerInputOutcomeUnknownException("Android input dispatch failed after mutation began.", error)
    }
    recycleInputEvent(event)
    if (!accepted) {
      Log.d(LOG_TAG, "Android rejected injected event type=${event.javaClass.simpleName}")
      unknown("Android rejected an input event after mutation dispatch began.")
    }
  }

  private fun unsupportedOrUnknown(message: String): Nothing {
    if (mutationAttempted) unknown(message)
    throw RunnerCommandError.inputUnsupported(message)
  }

  private fun accessibilityFailure(error: RunnerAccessibilityCaptureException): Exception =
    if (mutationAttempted) {
      RunnerInputOutcomeUnknownException(
        "Android accessibility failed after input mutation began.",
        error,
      )
    } else {
      RunnerCommandError.capabilityUnavailable(
        "Android accessibility became unavailable before input dispatch.",
        error,
      )
    }

  private fun unknown(message: String, cause: Throwable? = null): Nothing =
    throw RunnerInputOutcomeUnknownException(message, cause)

  private companion object {
    // Jetpack Compose shows a written value a frame or two after ACTION_SET_TEXT; a field that
    // took the write and still shows the old text after this long did not take it.
    const val WRITE_SETTLE_TIMEOUT_MILLISECONDS = 1_000L
    const val WRITE_SETTLE_POLL_MILLISECONDS = 16L
    const val DOUBLE_TAP_GAP_MILLISECONDS = 40L
    // Generous on purpose: on a loaded host (low RAM, a cold app) a tapped field took longer
    // than 500 ms to take focus and the action failed with an unknown outcome.
    const val FOCUS_HANDOFF_TIMEOUT_MILLISECONDS = 5_000L
    const val FOCUS_HANDOFF_POLL_MILLISECONDS = 10L
    // Quiet needed after focus before the first key: longer than the gap between the focus
    // event and a React Native focus re-render on a loaded emulator.
    const val INPUT_IDLE_MILLISECONDS = 300L
    const val INPUT_IDLE_TIMEOUT_MILLISECONDS = 2_000L
  }
}

internal object RunnerKeyEventContract {
  fun textCharacter(keyCode: Int): Char? = when (keyCode) {
    KeyEvent.KEYCODE_SPACE -> ' '
    KeyEvent.KEYCODE_TAB -> '\t'
    KeyEvent.KEYCODE_ENTER -> '\n'
    else -> null
  }
}

internal object RunnerMotionEventContract {
  const val MINIMUM_KEY_HOLD_MILLISECONDS = 8L
  const val MINIMUM_TAP_HOLD_MILLISECONDS = 8L
  const val VIRTUAL_DEVICE_ID = 0
  const val POINTER_COUNT = 1
  const val POINTER_ID = 0
  const val TOOL_TYPE = MotionEvent.TOOL_TYPE_FINGER
  const val PRESSURE = 1.0f
  const val RELEASE_PRESSURE = 0.0f
  const val SIZE = 1.0f
  const val SOURCE = InputDevice.SOURCE_TOUCHSCREEN

  fun pressure(action: Int): Float =
    if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
      RELEASE_PRESSURE
    } else {
      PRESSURE
    }

  fun waitForDispatch(action: Int): Boolean = when (action) {
    MotionEvent.ACTION_DOWN,
    MotionEvent.ACTION_UP,
    MotionEvent.ACTION_CANCEL,
    -> true
    MotionEvent.ACTION_MOVE -> false
    else -> false
  }
}

private class AndroidInputNode(val node: AccessibilityNodeInfo) : AutoCloseable {
  val packageName: String? get() = readNode { node.packageName?.toString() }
  val enabled: Boolean get() = readNode { node.isEnabled }
  val editable: Boolean get() = readNode { node.isEditable }
  val focused: Boolean get() = readNode { node.isFocused }
  val password: Boolean get() = readNode { node.isPassword }
  val isShowingHintText: Boolean
    get() = readNode {
      Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText
    }
  val supportsSetText: Boolean
    get() = readNode { node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT } }
  fun refresh(): Boolean = readNode { node.refresh() }

  fun editingState(): RunnerEditingState {
    val shown = text
    val hint = isShowingHintText
    return RunnerEditingState(
      text = accessibilityTextForReplacement(shown, hint).orEmpty(),
      start = selectionStart,
      end = selectionEnd,
      empty = isEmptyField(shown, hint, password),
    )
  }

  fun insertion(inserted: String): String = replacementText(
    existing = accessibilityTextForReplacement(text, isShowingHintText),
    selectionStart = selectionStart,
    selectionEnd = selectionEnd,
    inserted = inserted,
    password = password,
  )

  val text: String? get() = readNode { if (node.isPassword) null else node.text?.toString() }
  val selectionStart: Int get() = readNode { node.textSelectionStart }
  val selectionEnd: Int get() = readNode { node.textSelectionEnd }

  fun focusState(): RunnerInputFocusState = readNode {
    RunnerInputFocusState(
      focused = node.isFocused,
      editable = node.isEditable,
      enabled = node.isEnabled,
    )
  }

  fun snapshot(): RunnerInputNodeSnapshot = readNode {
    val isPassword = node.isPassword
    val bounds = Rect().also(node::getBoundsInScreen)
    RunnerInputNodeSnapshot(
      accessibilityIdentifier = node.viewIdResourceName,
      label = if (isPassword) null else node.contentDescription?.toString(),
      title = null,
      text = if (isPassword) null else node.text?.toString(),
      role = RunnerAndroidRoleMapper.canonical(node.className?.toString().orEmpty(), isPassword),
      password = isPassword,
      enabled = node.isEnabled,
      visibleBoundsInPixels = RunnerPixelRect(bounds.left, bounds.top, bounds.right, bounds.bottom),
      placeholder = if (isPassword) null else node.fieldHint(),
    )
  }

  fun children(): List<AndroidInputNode> = readNode {
    val children = ArrayList<AndroidInputNode>(node.childCount)
    try {
      for (index in 0 until node.childCount) {
        node.traversalChild(index)?.let { children += AndroidInputNode(it) }
      }
      children
    } catch (error: Throwable) {
      children.forEach(AndroidInputNode::close)
      throw error
    }
  }

  fun copy(): AndroidInputNode = readNode {
    @Suppress("DEPRECATION")
    AndroidInputNode(AccessibilityNodeInfo.obtain(node))
  }

  fun revalidate(applicationID: String, target: RunnerElementTargetPayload) {
    val refreshed = readNode { node.refresh() }
    if (!refreshed) {
      throw RunnerCommandError.targetNotFound("The Android input target moved or disappeared before dispatch.")
    }
    if (packageName != applicationID) {
      throw RunnerCommandError.applicationContextChanged(
        "The Android application package changed before input dispatch.",
      )
    }
    if (!snapshot().matches(target)) {
      throw RunnerCommandError.targetNotFound("The Android input target moved or disappeared before dispatch.")
    }
  }

  /** [keyboardBounds] is asked only when the target has nothing to touch, to say why. */
  fun requireActionableBounds(
    geometry: RunnerScreenGeometryPayload,
    keyboardBounds: () -> List<RunnerPixelRect>,
  ): RunnerPixelRect {
    val snapshot = snapshot()
    val display = RunnerPixelRect(0, 0, geometry.pixelSize.width, geometry.pixelSize.height)
    val visible = snapshot.visibleBoundsInPixels?.intersect(display)
    if (!snapshot.enabled) {
      throw RunnerCommandError.targetNotActionable("The Android input target is disabled.")
    }
    if (!readNode { node.isVisibleToUser } || visible == null) {
      throw RunnerCommandError.targetNotActionable(invisibleTargetMessage(visible, keyboardBounds()))
    }
    return visible
  }

  fun requireFocusedEditable() {
    val refreshed = readNode { node.refresh() }
    if (!refreshed || !enabled || !editable || !focused) {
      throw RunnerCommandError.targetNotActionable(
        "Android no longer has the requested focused editable field.",
      )
    }
  }

  override fun close() = recycleNode(node)
}

private inline fun <T> readNode(operation: () -> T): T = try {
  operation()
} catch (error: SecurityException) {
  throw RunnerAccessibilityCaptureException(error)
} catch (error: IllegalStateException) {
  throw RunnerAccessibilityCaptureException(error)
}

private fun KeyEvent.withKeyboardSource(): KeyEvent = apply { source = InputDevice.SOURCE_KEYBOARD }

private fun recycleInputEvent(event: android.view.InputEvent) {
  if (event is MotionEvent) event.recycle()
}

private fun recycleNode(node: AccessibilityNodeInfo) {
  try {
    @Suppress("DEPRECATION")
    node.recycle()
  } catch (error: RuntimeException) {
    Log.d(LOG_TAG, "Ignoring AccessibilityNodeInfo recycle failure during Runner input cleanup.", error)
  }
}

private fun recycleWindow(window: AccessibilityWindowInfo) {
  try {
    @Suppress("DEPRECATION")
    window.recycle()
  } catch (error: RuntimeException) {
    Log.d(LOG_TAG, "Ignoring AccessibilityWindowInfo recycle failure during Runner input cleanup.", error)
  }
}

private const val LOG_TAG = "TrailRunnerInput"
