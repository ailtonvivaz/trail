package app.vivaz.trail.runner

import android.os.Build
import android.view.accessibility.AccessibilityNodeInfo

/** What an empty field shows: its hint, or where a current WebView puts a web field's placeholder. */
internal fun AccessibilityNodeInfo.fieldHint(): String? = fieldHint(
  hint = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) hintText else null,
  supplement = if (!isEditable) null else {
    (if (Build.VERSION.SDK_INT >= 36) supplementalDescription else null)
      ?: extras.getCharSequence(COMPAT_SUPPLEMENTAL_DESCRIPTION_KEY)
  },
)

/** Chromium leaves a web field's hint empty and gives its placeholder as the supplemental description. */
internal fun fieldHint(hint: CharSequence?, supplement: CharSequence?): String? =
  hint?.toString()?.takeIf(String::isNotEmpty) ?: supplement?.toString()?.takeIf(String::isNotEmpty)

/** Where AndroidX keeps the supplemental description before API 36. */
private const val COMPAT_SUPPLEMENTAL_DESCRIPTION_KEY =
  "androidx.view.accessibility.AccessibilityNodeInfoCompat.SUPPLEMENTAL_DESCRIPTION_KEY"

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
