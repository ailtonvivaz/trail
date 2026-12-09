package app.vivaz.trail.runner.vendor.talkback

import android.graphics.Rect
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf

/** Real (Robolectric-backed) AccessibilityNodeInfo trees shaped like Runner captures. */
internal object AccessibilityNodeTreeFixture {
  class ReactNativeScreen(
    val root: AccessibilityNodeInfo,
    val scroll: AccessibilityNodeInfo,
    val wrapper: AccessibilityNodeInfo,
    val title: AccessibilityNodeInfo,
    val section: AccessibilityNodeInfo,
    val button: AccessibilityNodeInfo,
  )

  /**
   * root (non-important decor) → ScrollView (focusable, scrollable) → ViewGroup wrapper →
   * [title TextView, section ViewGroup(non-important) → section TextView, Button].
   */
  fun reactNativeGoodScreen(wrapperImportant: Boolean): ReactNativeScreen {
    val root = viewNode("android.widget.FrameLayout", important = false, bounds = Rect(0, 0, 1080, 2400))
    val scroll = viewNode("android.widget.ScrollView", bounds = Rect(0, 200, 1080, 2400)) {
      isFocusable = true
      isScrollable = true
      addAction(AccessibilityAction.ACTION_SCROLL_FORWARD)
    }
    val wrapper = viewNode(
      "android.view.ViewGroup",
      important = wrapperImportant,
      bounds = Rect(0, 200, 1080, 2400),
    )
    val title = viewNode("android.widget.TextView", bounds = Rect(40, 240, 1040, 320)) {
      text = "Accessibility control fixtures"
    }
    val sectionWrapper = viewNode(
      "android.view.ViewGroup",
      important = false,
      bounds = Rect(40, 360, 1040, 600),
    )
    val section = viewNode("android.widget.TextView", bounds = Rect(40, 360, 1040, 420)) {
      text = "Buttons"
    }
    val button = viewNode("android.widget.Button", bounds = Rect(40, 440, 1040, 560)) {
      isClickable = true
      isFocusable = true
      addAction(AccessibilityAction.ACTION_CLICK)
      contentDescription = "Save"
    }
    root.add(scroll)
    scroll.add(wrapper)
    wrapper.add(title)
    wrapper.add(sectionWrapper)
    sectionWrapper.add(section)
    sectionWrapper.add(button)
    return ReactNativeScreen(root, scroll, wrapper, title, section, button)
  }

  fun viewNode(
    className: String,
    important: Boolean = true,
    bounds: Rect = Rect(0, 0, 100, 100),
    configure: AccessibilityNodeInfo.() -> Unit = {},
  ): AccessibilityNodeInfo = AccessibilityNodeInfo.obtain(View(RuntimeEnvironment.getApplication())).apply {
    describe(className, important, bounds)
    configure()
  }

  fun virtualNode(
    virtualID: Int,
    className: String,
    important: Boolean,
    configure: AccessibilityNodeInfo.() -> Unit = {},
  ): AccessibilityNodeInfo = AccessibilityNodeInfo.obtain(View(RuntimeEnvironment.getApplication()), virtualID).apply {
    describe(className, important, Rect(0, 0, 100, 100))
    configure()
  }

  private fun AccessibilityNodeInfo.describe(className: String, important: Boolean, bounds: Rect) {
    this.className = className
    isImportantForAccessibility = important
    isVisibleToUser = true
    isEnabled = true
    setBoundsInScreen(bounds)
  }

  fun AccessibilityNodeInfo.add(child: AccessibilityNodeInfo) {
    shadowOf(this).addChild(child)
  }
}
