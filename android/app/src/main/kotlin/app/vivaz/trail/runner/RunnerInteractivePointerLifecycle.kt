package app.vivaz.trail.runner

internal enum class RunnerPointerInjectionAction {
  DOWN,
  MOVE,
  UP,
  CANCEL,
}

internal data class RunnerPointerInjection(
  val action: RunnerPointerInjectionAction,
  val downTimeMilliseconds: Long,
  val eventTimeMilliseconds: Long,
  val point: RunnerPixelPoint,
)

/**
 * Connection-scoped state machine for one continuous pointer gesture.
 *
 * The Runner service is deliberately single-in-flight, so this lifecycle is confined to its
 * authenticated connection thread. State is installed before DOWN and retained until a terminal
 * phase is known to have dispatched; an uncertain mutation therefore remains cancellable by
 * [close].
 */
internal class RunnerInteractivePointerLifecycle(
  private val screenGeometry: () -> RunnerScreenGeometryPayload,
  private val nowMilliseconds: () -> Long,
  private val sleepMilliseconds: (Long) -> Unit,
  private val inject: (RunnerPointerInjection) -> Unit,
  private val logCleanupFailure: (gestureID: String, error: Throwable) -> Unit,
) {
  private data class ActiveGesture(
    val gestureID: String,
    var sequence: Long,
    val downTimeMilliseconds: Long,
    var point: RunnerPixelPoint,
    val geometry: RunnerScreenGeometryPayload,
    var hasMoved: Boolean = false,
  )

  private var activeGesture: ActiveGesture? = null

  fun perform(request: RunnerPointerRequestPayload): RunnerPointerPerformedPayload {
    when (request.phase) {
      RunnerPointerPhase.BEGAN -> begin(request)
      RunnerPointerPhase.MOVED -> continueGesture(request, RunnerPointerInjectionAction.MOVE)
      RunnerPointerPhase.ENDED -> continueGesture(request, RunnerPointerInjectionAction.UP)
      RunnerPointerPhase.CANCELLED -> continueGesture(request, RunnerPointerInjectionAction.CANCEL)
    }
    return RunnerPointerPerformedPayload(
      gestureID = request.gestureID,
      sequence = request.sequence,
      phase = request.phase,
    )
  }

  fun requireIdleForFiniteAction() {
    if (activeGesture != null) {
      throw RunnerCommandError.invalidArgument(
        "A continuous Android pointer gesture is already active.",
      )
    }
  }

  fun close() {
    val active = activeGesture ?: return
    try {
      inject(
        RunnerPointerInjection(
          action = RunnerPointerInjectionAction.CANCEL,
          downTimeMilliseconds = active.downTimeMilliseconds,
          eventTimeMilliseconds = eventTime(active.downTimeMilliseconds),
          point = active.point,
        ),
      )
    } catch (error: Throwable) {
      logCleanupFailure(active.gestureID, error)
    } finally {
      activeGesture = null
    }
  }

  private fun begin(request: RunnerPointerRequestPayload) {
    if (activeGesture != null) {
      throw RunnerCommandError.invalidArgument(
        "A continuous Android pointer gesture is already active.",
      )
    }
    if (request.sequence != 1L) {
      throw RunnerCommandError.invalidArgument(
        "A continuous Android pointer gesture must begin at sequence one.",
      )
    }
    val geometry = screenGeometry()
    val point = normalizedPointInPixels(request.point, geometry)
    val downTime = nowMilliseconds()
    val active = ActiveGesture(
      gestureID = request.gestureID,
      sequence = request.sequence,
      downTimeMilliseconds = downTime,
      point = point,
      geometry = geometry,
    )
    activeGesture = active
    try {
      inject(
        RunnerPointerInjection(
          action = RunnerPointerInjectionAction.DOWN,
          downTimeMilliseconds = downTime,
          eventTimeMilliseconds = downTime,
          point = point,
        ),
      )
    } catch (error: RunnerCommandError) {
      // AndroidInputDispatcher emits semantic errors only before injectInputEvent. Once mutation
      // begins it structurally upgrades failures to RunnerInputOutcomeUnknownException.
      activeGesture = null
      throw error
    }
  }

  private fun continueGesture(
    request: RunnerPointerRequestPayload,
    action: RunnerPointerInjectionAction,
  ) {
    val active = activeGesture ?: throw RunnerCommandError.invalidArgument(
      "A continuous Android pointer gesture has not begun.",
    )
    if (request.gestureID != active.gestureID) {
      throw RunnerCommandError.invalidArgument(
        "The continuous Android pointer gesture ID does not match the active gesture.",
      )
    }
    if (active.sequence == Long.MAX_VALUE || request.sequence != active.sequence + 1) {
      throw RunnerCommandError.invalidArgument(
        "The continuous Android pointer sequence is stale or out of order.",
      )
    }
    val point = normalizedPointInPixels(request.point, active.geometry)
    val eventTime = terminalEventTime(active, action)
    inject(
      RunnerPointerInjection(
        action = action,
        downTimeMilliseconds = active.downTimeMilliseconds,
        eventTimeMilliseconds = eventTime,
        point = point,
      ),
    )
    if (action == RunnerPointerInjectionAction.MOVE) {
      active.sequence = request.sequence
      active.point = point
      active.hasMoved = true
    } else {
      activeGesture = null
    }
  }

  private fun terminalEventTime(
    active: ActiveGesture,
    action: RunnerPointerInjectionAction,
  ): Long {
    if (action != RunnerPointerInjectionAction.UP || active.hasMoved) {
      return eventTime(active.downTimeMilliseconds)
    }

    val minimumHold = RunnerMotionEventContract.MINIMUM_TAP_HOLD_MILLISECONDS
    val earliestUpTime = if (active.downTimeMilliseconds > Long.MAX_VALUE - minimumHold) {
      Long.MAX_VALUE
    } else {
      active.downTimeMilliseconds + minimumHold
    }
    val beforeSleep = nowMilliseconds()
    if (beforeSleep < earliestUpTime) {
      sleepMilliseconds(earliestUpTime - beforeSleep)
    }
    return maxOf(earliestUpTime, nowMilliseconds())
  }

  private fun eventTime(downTimeMilliseconds: Long): Long =
    maxOf(downTimeMilliseconds, nowMilliseconds())
}
