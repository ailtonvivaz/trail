package app.vivaz.trail.runner

import android.os.Build
import android.view.accessibility.AccessibilityNodeInfo

/**
 * `AccessibilityNodeInfo.isHeading` exists from API 28 (P); the runner supports API 26. Below P
 * the platform cannot say, so the answer is `null` (not observed), never `false`.
 */
internal fun AccessibilityNodeInfo.headingOrNull(): Boolean? =
  if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) isHeading else null

/**
 * Whether the node offers to scroll toward the end of its content now (J3). Android drops the
 * action at the end of a list, which is the end-of-list signal the scroll uses. Directional
 * actions (API 23) count for the axis they name.
 */
internal fun AccessibilityNodeInfo.offersScrollForward(): Boolean = actionList.any {
  it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_FORWARD.id ||
    it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_DOWN.id ||
    it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_RIGHT.id
}

/** Whether the node offers to scroll toward the start of its content now. */
internal fun AccessibilityNodeInfo.offersScrollBackward(): Boolean = actionList.any {
  it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_BACKWARD.id ||
    it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_UP.id ||
    it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_LEFT.id
}
