package app.vivaz.trail.runner

import android.view.accessibility.AccessibilityNodeInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class RunnerAccessibilityFetchTest {
  @Test
  fun `Android 13 and later walk with an uninterruptible depth first prefetch`() {
    val strategy = requireNotNull(runnerTraversalPrefetchStrategy(33))
    assertEquals(strategy, runnerTraversalPrefetchStrategy(36))
    // Without UNINTERRUPTIBLE the next getChild interrupts the prefetch: one round trip per node.
    assertEquals(
      AccessibilityNodeInfo.FLAG_PREFETCH_UNINTERRUPTIBLE,
      strategy and AccessibilityNodeInfo.FLAG_PREFETCH_UNINTERRUPTIBLE,
    )
    // Android accepts exactly one descendant strategy per request.
    assertEquals(
      AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_DEPTH_FIRST,
      strategy and DESCENDANT_STRATEGIES,
    )
    assertEquals(AccessibilityNodeInfo.FLAG_PREFETCH_SIBLINGS, strategy and AccessibilityNodeInfo.FLAG_PREFETCH_SIBLINGS)
    assertEquals(0, strategy and AccessibilityNodeInfo.FLAG_PREFETCH_ANCESTORS)
    assertEquals("depthFirst+siblings+uninterruptible", runnerTraversalPrefetchLabel(strategy))
  }

  @Test
  fun `A node read that the platform's integrity check breaks is a failed capture, not a dead Runner`() {
    // Turning TalkBack off mid-read, getChild threw this NullPointerException from
    // AccessibilityInteractionClient.checkFindAccessibilityNodeInfoResultIntegrity; escaping the
    // request, it ended the instrumentation and with it the whole Session.
    val platformFailure = NullPointerException()

    val error = assertThrows(RunnerAccessibilityCaptureException::class.java) {
      runnerPlatformChild<Unit> { throw platformFailure }
    }

    assertSame(platformFailure, error.cause)
  }

  @Test
  fun `A child fetch passes its node through`() {
    assertEquals(3, runnerPlatformChild { 3 })
  }

  private companion object {
    // AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_MASK is hidden API.
    const val DESCENDANT_STRATEGIES = AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_HYBRID or
      AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_DEPTH_FIRST or
      AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_BREADTH_FIRST
  }

  @Test
  fun `before Android 13 the walk keeps the platform default request`() {
    assertNull(runnerTraversalPrefetchStrategy(26))
    assertNull(runnerTraversalPrefetchStrategy(32))
    assertEquals("platformDefault", runnerTraversalPrefetchLabel(null))
  }

  @Test
  fun `fetch stats separate cache hits from estimated round trips`() {
    val stats = RunnerAccessibilityFetchStats()
    stats.recordRootFetch(2_000_000)
    stats.recordChildFetch(30_000) // cache hit
    stats.recordChildFetch(RunnerAccessibilityFetchStats.SLOW_FETCH_NANOS) // round trip
    stats.recordChildFetch(4_500_000) // round trip on a busy UI thread

    assertEquals(3, stats.childFetches)
    assertEquals(2, stats.slowChildFetches)
    assertEquals(4_500_000L, stats.maxChildFetchNanos)
    assertEquals(
      "rootFetches=1 rootMs=2.0 childFetches=3 childFetchesSlow=2 childFetchMs=4.8 childFetchMaxMs=4.5",
      stats.logFields(),
    )
  }
}
