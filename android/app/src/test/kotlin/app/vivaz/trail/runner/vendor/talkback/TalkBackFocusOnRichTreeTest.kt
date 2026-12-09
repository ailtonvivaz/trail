package app.vivaz.trail.runner.vendor.talkback

import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.add
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.reactNativeGoodScreen
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.viewNode
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.virtualNode
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The TalkBack port must judge focus on the tree an accessibility service receives without
 * FLAG_INCLUDE_NOT_IMPORTANT_VIEWS, even though the Runner reads the rich tree with that flag.
 *
 * Shapes mirror real captures: React Native exposes ReactScrollView as a focusable
 * android.widget.ScrollView whose content sits under non-important ReactViewGroup wrappers.
 *
 * SDK 34: Robolectric needs JDK 21 for SDK 35+, and the Runner toolchain is JDK 17. The node APIs
 * used here are stable since API 24.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TalkBackFocusOnRichTreeTest {
  @Test
  fun textUnderNonImportantWrapperInFocusableScrollIsFocusedLikeTalkBack() {
    val tree = reactNativeGoodScreen(wrapperImportant = false)

    assertTrue("title", AccessibilityNodeInfoUtils.shouldFocusNode(tree.title, HashMap()))
    assertTrue("section", AccessibilityNodeInfoUtils.shouldFocusNode(tree.section, HashMap()))
    assertFalse("scroll", AccessibilityNodeInfoUtils.shouldFocusNode(tree.scroll, HashMap()))
    assertFalse("wrapper", AccessibilityNodeInfoUtils.shouldFocusNode(tree.wrapper, HashMap()))
    assertTrue("button", AccessibilityNodeInfoUtils.shouldFocusNode(tree.button, HashMap()))

    val order = OrderedTraversalController.computeOrder(tree.root, HashMap())
    assertTrue("title is in the reading order", order.contains(tree.title))
    assertTrue("section is in the reading order", order.contains(tree.section))
    assertFalse("hidden wrapper is not a service node", order.contains(tree.wrapper))
    assertTrue(
      "title is read before the section",
      order.indexOf(tree.title) < order.indexOf(tree.section),
    )
  }

  @Test
  fun importantWrapperInScrollKeepsUpstreamGroupFocus() {
    // An important wrapper is a top-level scroll item for TalkBack too: it is focused as one
    // stop that speaks its non-focusable text, and the text itself is not a separate stop.
    val tree = reactNativeGoodScreen(wrapperImportant = true)

    assertTrue("wrapper", AccessibilityNodeInfoUtils.shouldFocusNode(tree.wrapper, HashMap()))
    assertFalse("title", AccessibilityNodeInfoUtils.shouldFocusNode(tree.title, HashMap()))
    assertTrue("button", AccessibilityNodeInfoUtils.shouldFocusNode(tree.button, HashMap()))
  }

  @Test
  fun nonImportantViewWithTextIsNeverAFocusStop() {
    val root = viewNode("android.widget.FrameLayout")
    val hiddenText = viewNode("android.widget.TextView", important = false) { text = "Hidden" }
    root.add(hiddenText)

    assertFalse(AccessibilityNodeInfoUtils.shouldFocusNode(hiddenText, HashMap()))
  }

  @Test
  fun providerNodesReachServicesRegardlessOfImportance() {
    // AccessibilityNodeProvider (Compose, WebView, ExploreByTouchHelper) trees are never filtered
    // by importance, so a virtual text without focusable ancestors is a stop, as upstream.
    val host = viewNode("android.view.View")
    val virtualText = virtualNode(7, "android.widget.TextView", important = false) {
      text = "Virtual title"
    }
    host.add(virtualText)

    assertTrue(AccessibilityNodeInfoUtils.shouldFocusNode(virtualText, HashMap()))
  }
}
