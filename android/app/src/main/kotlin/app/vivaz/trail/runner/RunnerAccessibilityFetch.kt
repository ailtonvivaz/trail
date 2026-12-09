package app.vivaz.trail.runner

import android.os.Build
import android.view.accessibility.AccessibilityNodeInfo
import java.util.Locale

/**
 * How the Runner asks Android for a child while walking an accessibility tree.
 *
 * Every `getChild` that misses the UiAutomation node cache is one binder round trip that the
 * app answers on its UI thread. Since Android 13 the default request (`getChild(index)` =
 * `FLAG_PREFETCH_DESCENDANTS_HYBRID`, interruptible) returns the requested node at once and
 * sends the prefetched descendants in a second callback, and the app stops prefetching as soon
 * as another accessibility request is queued (`AccessibilityInteractionController
 * .shouldStopPrefetching`). A tight walk sends that next request immediately, so it interrupts
 * its own prefetch, and the client only caches the prefetch of the latest interaction: the walk
 * degrades to one round trip per node. On a React Native screen in transition the UI thread is
 * busy, each round trip waits for it, and a 300-1400 node read took 5-8 s (a production React Native app, API 36).
 *
 * `FLAG_PREFETCH_UNINTERRUPTIBLE` makes the app return the node and its prefetch (up to
 * `MAX_NUMBER_OF_PREFETCHED_NODES` = 50) in one answer, cached before `getChild` returns.
 * Depth-first descendants match the Runner's preorder walk; siblings cover the case where the
 * miss is a leaf, whose next preorder nodes are its siblings. The nodes are the same nodes the
 * per-node requests would have returned, taken in one UI-thread turn instead of many.
 *
 * `null` = platform default (`getChild(index)`): before Android 13 there is no strategy API and
 * the prefetch already arrives with the requested node.
 */
internal fun runnerTraversalPrefetchStrategy(sdkInt: Int): Int? =
  if (sdkInt >= Build.VERSION_CODES.TIRAMISU) {
    AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_DEPTH_FIRST or
      AccessibilityNodeInfo.FLAG_PREFETCH_SIBLINGS or
      AccessibilityNodeInfo.FLAG_PREFETCH_UNINTERRUPTIBLE
  } else {
    null
  }

/** Log label of [runnerTraversalPrefetchStrategy], so a trace says which path ran. */
internal fun runnerTraversalPrefetchLabel(strategy: Int?): String =
  if (strategy == null) "platformDefault" else "depthFirst+siblings+uninterruptible"

private val TRAVERSAL_PREFETCH_STRATEGY: Int? = runnerTraversalPrefetchStrategy(Build.VERSION.SDK_INT)

/** The child at [index], requested with the Runner's traversal prefetch strategy. */
internal fun AccessibilityNodeInfo.traversalChild(index: Int): AccessibilityNodeInfo? {
  val strategy = TRAVERSAL_PREFETCH_STRATEGY
  return if (strategy != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
    getChild(index, strategy)
  } else {
    getChild(index)
  }
}

/** Label of the strategy this device uses. */
internal fun activeRunnerTraversalPrefetchLabel(): String =
  runnerTraversalPrefetchLabel(TRAVERSAL_PREFETCH_STRATEGY)

/**
 * Cost counters of one accessibility read, logged permanently (repo rule: diagnostic logs stay).
 *
 * A child fetch served from the node cache is a local copy (tens of microseconds); a miss is a
 * binder round trip answered on the app's UI thread. Fetches at or above [SLOW_FETCH_NANOS] are
 * counted as `childFetchesSlow`, an estimate of the round trips: if it stays close to
 * `childFetches`, the prefetch is not reaching the cache (e.g. Android disables prefetch for
 * 150 ms after a scroll event in that window).
 */
internal class RunnerAccessibilityFetchStats {
  var childFetches = 0
    private set
  var slowChildFetches = 0
    private set
  var childFetchNanos = 0L
    private set
  var maxChildFetchNanos = 0L
    private set
  var rootFetches = 0
    private set
  var rootFetchNanos = 0L
    private set

  fun recordChildFetch(nanos: Long) {
    childFetches += 1
    childFetchNanos += nanos
    if (nanos >= SLOW_FETCH_NANOS) slowChildFetches += 1
    if (nanos > maxChildFetchNanos) maxChildFetchNanos = nanos
  }

  fun recordRootFetch(nanos: Long) {
    rootFetches += 1
    rootFetchNanos += nanos
  }

  /** `key=value` fields appended to a read's log line. */
  fun logFields(): String =
    "rootFetches=$rootFetches rootMs=${milliseconds(rootFetchNanos)} " +
      "childFetches=$childFetches childFetchesSlow=$slowChildFetches " +
      "childFetchMs=${milliseconds(childFetchNanos)} childFetchMaxMs=${milliseconds(maxChildFetchNanos)}"

  companion object {
    const val SLOW_FETCH_NANOS = 250_000L
  }
}

internal fun milliseconds(nanos: Long): String = String.format(Locale.ROOT, "%.1f", nanos / 1_000_000.0)
