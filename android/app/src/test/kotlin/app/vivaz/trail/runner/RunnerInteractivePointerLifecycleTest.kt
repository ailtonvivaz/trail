package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerInteractivePointerLifecycleTest {
  @Test
  fun `continuous gesture injects down move and up immediately with stable geometry`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    var geometryReads = 0
    var now = 1_000L
    val lifecycle = lifecycle(
      screenGeometry = {
        geometryReads += 1
        geometry
      },
      nowMilliseconds = { now },
      inject = injections::add,
    )

    val began = lifecycle.perform(request("gesture-1", 1, RunnerPointerPhase.BEGAN, 0.25, 0.4))
    now = 1_016
    val moved = lifecycle.perform(request("gesture-1", 2, RunnerPointerPhase.MOVED, 0.5, 0.6))
    now = 1_032
    val ended = lifecycle.perform(request("gesture-1", 3, RunnerPointerPhase.ENDED, 0.75, 0.8))

    assertEquals(
      listOf(
        RunnerPointerInjectionAction.DOWN,
        RunnerPointerInjectionAction.MOVE,
        RunnerPointerInjectionAction.UP,
      ),
      injections.map(RunnerPointerInjection::action),
    )
    assertEquals(listOf(1_000L, 1_000L, 1_000L), injections.map { it.downTimeMilliseconds })
    assertEquals(listOf(1_000L, 1_016L, 1_032L), injections.map { it.eventTimeMilliseconds })
    assertEquals(1, geometryReads)
    assertEquals("gesture-1", began.gestureID)
    assertEquals(2L, moved.sequence)
    assertEquals(RunnerPointerPhase.ENDED, ended.phase)

    // The terminal phase cleared the slot, so a new gesture may begin immediately.
    lifecycle.perform(request("gesture-2", 1, RunnerPointerPhase.BEGAN, 0.1, 0.2))
    assertEquals(2, geometryReads)
  }

  @Test
  fun `tap without move preserves the minimum real hold before up`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    val sleeps = mutableListOf<Long>()
    var now = 1_000L
    val lifecycle = lifecycle(
      nowMilliseconds = { now },
      sleepMilliseconds = { duration ->
        sleeps += duration
        now += duration
      },
      inject = injections::add,
    )

    lifecycle.perform(request("gesture-tap", 1, RunnerPointerPhase.BEGAN))
    lifecycle.perform(request("gesture-tap", 2, RunnerPointerPhase.ENDED))

    assertEquals(
      listOf(RunnerPointerInjectionAction.DOWN, RunnerPointerInjectionAction.UP),
      injections.map(RunnerPointerInjection::action),
    )
    assertEquals(listOf(1_000L, 1_008L), injections.map { it.eventTimeMilliseconds })
    assertEquals(listOf(8L), sleeps)
  }

  @Test
  fun `cancelled injects cancel and strict active identity sequence reject before injection`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    val lifecycle = lifecycle(inject = injections::add)
    lifecycle.perform(request("gesture-a", 1, RunnerPointerPhase.BEGAN))

    listOf(
      request("gesture-b", 1, RunnerPointerPhase.BEGAN),
      request("gesture-b", 2, RunnerPointerPhase.MOVED),
      request("gesture-a", 3, RunnerPointerPhase.MOVED),
    ).forEach { invalid ->
      val error = assertThrows(RunnerCommandError::class.java) {
        lifecycle.perform(invalid)
      }
      assertEquals(RunnerCommandError.INVALID_ARGUMENT, error.code)
      assertEquals(1, injections.size)
    }

    lifecycle.perform(request("gesture-a", 2, RunnerPointerPhase.CANCELLED))
    assertEquals(
      listOf(RunnerPointerInjectionAction.DOWN, RunnerPointerInjectionAction.CANCEL),
      injections.map(RunnerPointerInjection::action),
    )
  }

  @Test
  fun `finite actions cannot interleave and teardown cancels exactly once`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    val lifecycle = lifecycle(inject = injections::add)
    lifecycle.requireIdleForFiniteAction()
    lifecycle.perform(request("gesture-teardown", 1, RunnerPointerPhase.BEGAN))

    val conflict = assertThrows(RunnerCommandError::class.java) {
      lifecycle.requireIdleForFiniteAction()
    }
    assertEquals(RunnerCommandError.INVALID_ARGUMENT, conflict.code)

    lifecycle.close()
    lifecycle.close()
    assertEquals(
      listOf(RunnerPointerInjectionAction.DOWN, RunnerPointerInjectionAction.CANCEL),
      injections.map(RunnerPointerInjection::action),
    )
    lifecycle.requireIdleForFiniteAction()
  }

  @Test
  fun `uncertain down remains cancellable and cleanup failure is logged then cleared`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    val cleanupFailures = mutableListOf<Pair<String, Throwable>>()
    val downFailure = RunnerInputOutcomeUnknownException("down outcome unknown")
    val cancelFailure = RunnerInputOutcomeUnknownException("cancel outcome unknown")
    val lifecycle = lifecycle(
      inject = { injection ->
        injections += injection
        when (injection.action) {
          RunnerPointerInjectionAction.DOWN -> throw downFailure
          RunnerPointerInjectionAction.CANCEL -> throw cancelFailure
          else -> Unit
        }
      },
      logCleanupFailure = { gestureID, error -> cleanupFailures += gestureID to error },
    )

    val thrown = assertThrows(RunnerInputOutcomeUnknownException::class.java) {
      lifecycle.perform(request("gesture-unknown", 1, RunnerPointerPhase.BEGAN))
    }
    assertTrue(thrown === downFailure)
    lifecycle.close()

    assertEquals(
      listOf(RunnerPointerInjectionAction.DOWN, RunnerPointerInjectionAction.CANCEL),
      injections.map(RunnerPointerInjection::action),
    )
    assertEquals(listOf("gesture-unknown"), cleanupFailures.map { it.first })
    assertTrue(cleanupFailures.single().second === cancelFailure)
    lifecycle.requireIdleForFiniteAction()
  }

  @Test
  fun `known pre mutation down rejection clears state without synthetic cancel`() {
    val injections = mutableListOf<RunnerPointerInjection>()
    val rejection = RunnerCommandError.inputUnsupported("touchscreen unavailable")
    val lifecycle = lifecycle(
      inject = { injection ->
        injections += injection
        throw rejection
      },
    )

    val thrown = assertThrows(RunnerCommandError::class.java) {
      lifecycle.perform(request("gesture-rejected", 1, RunnerPointerPhase.BEGAN))
    }
    assertTrue(thrown === rejection)
    lifecycle.close()

    assertEquals(listOf(RunnerPointerInjectionAction.DOWN), injections.map { it.action })
    lifecycle.requireIdleForFiniteAction()
  }

  private fun lifecycle(
    screenGeometry: () -> RunnerScreenGeometryPayload = { geometry },
    nowMilliseconds: () -> Long = { 1_000L },
    sleepMilliseconds: (Long) -> Unit = {},
    inject: (RunnerPointerInjection) -> Unit,
    logCleanupFailure: (String, Throwable) -> Unit = { _, _ -> },
  ): RunnerInteractivePointerLifecycle = RunnerInteractivePointerLifecycle(
    screenGeometry = screenGeometry,
    nowMilliseconds = nowMilliseconds,
    sleepMilliseconds = sleepMilliseconds,
    inject = inject,
    logCleanupFailure = logCleanupFailure,
  )

  private fun request(
    gestureID: String,
    sequence: Long,
    phase: RunnerPointerPhase,
    x: Double = 0.5,
    y: Double = 0.5,
  ): RunnerPointerRequestPayload = RunnerPointerRequestPayload(
    gestureID = gestureID,
    sequence = sequence,
    phase = phase,
    point = RunnerNormalizedPointPayload(x, y),
  )

  private companion object {
    val geometry = RunnerScreenGeometryPayload(
      viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 50.0, 100.0),
      pixelSize = RunnerScreenPixelSizePayload(100, 200),
      scale = 2.0,
      orientation = "portrait",
    )
  }
}
