// Trail-authored (NOT vendored from TalkBack). Lives next to the TalkBack port because the port
// navigates the tree only through it.
//
// Why: TalkBack runs as an accessibility service WITHOUT FLAG_INCLUDE_NOT_IMPORTANT_VIEWS, so the
// framework hands it a projected tree in which every View that is not important for
// accessibility is absent and its children are hoisted into the nearest important ancestor
// (AOSP View#getParentForAccessibility and ViewGroup#addChildrenForAccessibility, Apache-2.0).
// The Runner reads WITH that flag (Perception and the assistive surface share one rich tree, and
// UiAutomation's cache does not tolerate alternating the flag). Feeding that rich tree straight
// into shouldFocusNode changes the answers: a React Native ReactTextView whose real parent is a
// non-important ReactViewGroup wrapper is a direct child of the focusable ReactScrollView for
// TalkBack (a top-level scroll item, focused on its own), but for the raw rich tree its parent is
// the wrapper and the focusable scroll prunes it.
//
// This class reproduces the framework projection over the rich tree, so the vendored algorithm
// sees exactly the parent/children TalkBack would see:
//   - a node is exposed to services when it is important for accessibility, or when it is a
//     virtual node of an AccessibilityNodeProvider (Compose, WebView, ExploreByTouchHelper):
//     the framework never filters provider nodes by importance, with or without the flag;
//   - parent = first exposed ancestor (View#getParentForAccessibility);
//   - children = exposed children, with every non-exposed child replaced by its own children,
//     recursively, in order (ViewGroup#addChildrenForAccessibility).
// The window root is always delivered to services (AccessibilityInteractionController reads
// ROOT_NODE_ID without an importance check); callers start from it and never ask for its parent.
package app.vivaz.trail.runner.vendor.talkback;

import android.os.Build;
import android.util.Log;
import android.view.accessibility.AccessibilityNodeInfo;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

public final class AccessibilityServiceTree {

  private static final String LOG_TAG = "TrailServiceTree";

  // AccessibilityNodeInfo packs the source as (virtualDescendantId << 32) | accessibilityViewId.
  // A View-backed node uses AccessibilityNodeProvider.HOST_VIEW_ID (-1) since API 30 and
  // UNDEFINED_ITEM_ID (Integer.MAX_VALUE) before it; any other value is a provider's virtual node.
  private static final int VIRTUAL_DESCENDANT_ID_SHIFT = 32;
  private static final int HOST_VIEW_ID = -1;
  private static final int UNDEFINED_ITEM_ID = Integer.MAX_VALUE;

  // getSourceNodeId() is @hide @TestApi @UnsupportedAppUsage without maxTargetSdk: reachable by
  // reflection on every API level the Runner supports. When it is not, every node is treated as
  // View-backed (the importance rule the Runner applied before this class existed) and the
  // failure is logged once.
  private static final Method SOURCE_NODE_ID = sourceNodeIdMethod();
  private static boolean reportedSourceNodeIdFailure;

  private AccessibilityServiceTree() {}

  /** Whether an accessibility service that does not request not-important views receives it. */
  public static boolean isExposedToServices(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    // isImportantForAccessibility() exists since API 24. Below it the framework already pruned
    // the tree the same way for every client, so nothing here is hidden.
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
      return true;
    }
    return node.isImportantForAccessibility() || isVirtualDescendant(node);
  }

  /** {@code View#getParentForAccessibility}: the first ancestor exposed to services. */
  public static AccessibilityNodeInfo getParent(AccessibilityNodeInfo node) {
    if (node == null) {
      return null;
    }
    Set<AccessibilityNodeInfo> visited = new HashSet<>();
    visited.add(node);
    AccessibilityNodeInfo parent = node.getParent();
    while (parent != null && !isExposedToServices(parent)) {
      if (!visited.add(parent)) {
        Log.d(LOG_TAG, "Parent chain loops through a non-exposed node; stopping at no parent.");
        return null;
      }
      parent = parent.getParent();
    }
    return parent;
  }

  /** {@code ViewGroup#addChildrenForAccessibility}: children as an accessibility service sees them. */
  public static List<AccessibilityNodeInfo> getChildren(AccessibilityNodeInfo node) {
    List<AccessibilityNodeInfo> children = new ArrayList<>();
    if (node == null) {
      return children;
    }
    Set<AccessibilityNodeInfo> visited = new HashSet<>();
    visited.add(node);
    addChildren(node, children, visited);
    return children;
  }

  public static int getChildCount(AccessibilityNodeInfo node) {
    return getChildren(node).size();
  }

  private static void addChildren(
      AccessibilityNodeInfo node,
      List<AccessibilityNodeInfo> out,
      Set<AccessibilityNodeInfo> visited) {
    int count = node.getChildCount();
    for (int i = 0; i < count; i++) {
      AccessibilityNodeInfo child = node.getChild(i);
      if (child == null) {
        continue;
      }
      if (!visited.add(child)) {
        Log.d(LOG_TAG, "Child list loops back to an ancestor; skipping the repeated node.");
        continue;
      }
      if (isExposedToServices(child)) {
        out.add(child);
      } else {
        addChildren(child, out, visited);
      }
    }
  }

  static boolean isVirtualDescendant(AccessibilityNodeInfo node) {
    if (SOURCE_NODE_ID == null) {
      return false;
    }
    try {
      long sourceNodeId = (Long) SOURCE_NODE_ID.invoke(node);
      return isVirtualDescendantId((int) (sourceNodeId >> VIRTUAL_DESCENDANT_ID_SHIFT));
    } catch (ReflectiveOperationException | RuntimeException error) {
      reportSourceNodeIdFailure(error);
      return false;
    }
  }

  static boolean isVirtualDescendantId(int virtualDescendantId) {
    return virtualDescendantId != HOST_VIEW_ID && virtualDescendantId != UNDEFINED_ITEM_ID;
  }

  private static Method sourceNodeIdMethod() {
    try {
      Method method = AccessibilityNodeInfo.class.getDeclaredMethod("getSourceNodeId");
      method.setAccessible(true);
      return method;
    } catch (ReflectiveOperationException | RuntimeException error) {
      reportSourceNodeIdFailure(error);
      return null;
    }
  }

  private static synchronized void reportSourceNodeIdFailure(Throwable error) {
    if (reportedSourceNodeIdFailure) {
      return;
    }
    reportedSourceNodeIdFailure = true;
    Log.d(
        LOG_TAG,
        "AccessibilityNodeInfo.getSourceNodeId is unavailable; provider (virtual) nodes will be"
            + " treated as View-backed, so non-important virtual nodes are hidden like Views.",
        error);
  }
}
