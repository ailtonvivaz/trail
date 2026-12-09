package app.vivaz.trail.runner.vendor.talkback

import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.add
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.viewNode
import app.vivaz.trail.runner.vendor.talkback.AccessibilityNodeTreeFixture.virtualNode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** AOSP View#getParentForAccessibility / ViewGroup#addChildrenForAccessibility over the rich tree. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccessibilityServiceTreeTest {
  @Test
  fun serviceTreeHoistsChildrenOfHiddenViewsInOrder() {
    val root = viewNode("android.widget.FrameLayout")
    val hiddenA = viewNode("android.view.ViewGroup", important = false)
    val a1 = viewNode("android.widget.TextView") { text = "a1" }
    val hiddenA2 = viewNode("android.view.ViewGroup", important = false)
    val a21 = viewNode("android.widget.TextView") { text = "a21" }
    val b = viewNode("android.widget.Button") { isClickable = true }
    root.add(hiddenA)
    root.add(b)
    hiddenA.add(a1)
    hiddenA.add(hiddenA2)
    hiddenA2.add(a21)

    assertEquals(listOf(a1, a21, b), AccessibilityServiceTree.getChildren(root))
    assertEquals(3, AccessibilityServiceTree.getChildCount(root))
    assertEquals(root, AccessibilityServiceTree.getParent(a21))
    assertEquals(root, AccessibilityServiceTree.getParent(a1))
    assertNull(AccessibilityServiceTree.getParent(root))
  }

  @Test
  fun hostViewIdsAreNotVirtualDescendants() {
    assertFalse(AccessibilityServiceTree.isVirtualDescendantId(-1))
    assertFalse(AccessibilityServiceTree.isVirtualDescendantId(Int.MAX_VALUE))
    assertTrue(AccessibilityServiceTree.isVirtualDescendantId(0))
    assertTrue(AccessibilityServiceTree.isVirtualDescendantId(42))
    assertFalse(AccessibilityServiceTree.isVirtualDescendant(viewNode("android.view.View")))
  }

  @Test
  fun providerNodesAreExposedEvenWhenNotImportant() {
    val virtual = virtualNode(3, "android.widget.TextView", important = false)
    assertTrue(AccessibilityServiceTree.isExposedToServices(virtual))
    assertFalse(AccessibilityServiceTree.isExposedToServices(viewNode("android.view.View", important = false)))
  }
}
