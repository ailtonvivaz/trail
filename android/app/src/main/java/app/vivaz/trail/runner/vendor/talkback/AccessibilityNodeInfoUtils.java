/*
 * Copyright (C) 2013 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License"); you may not
 * use this file except in compliance with the License. You may obtain a copy of
 * the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
 * WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 * License for the specific language governing permissions and limitations under
 * the License.
 */

// Vendored from TalkBack (https://github.com/google/talkback), Apache-2.0.
// Origin: utils/.../AccessibilityNodeInfoUtils.java — the shouldFocusNode closure only.
//   Folded in (single reachable member each): BuildVersionUtils.isAtLeastO/isAtLeastU,
//   compat/CompatUtils.getClass, AccessibilityWindowInfoUtils.isPictureInPicture.
// Trail changes: AccessibilityNodeInfoCompat -> raw android.view.accessibility.AccessibilityNodeInfo
//   (and AccessibilityWindowInfoCompat/RangeInfoCompat -> raw); logging (LogUtils /
//   DiagnosticOverlayUtils) dropped; version-gated node APIs guarded on Build.VERSION.SDK_INT
//   (Runner minSdk 26): isScreenReaderFocusable (P/28), getHintText (O/26),
//   getStateDescription (R/30), hasRequestInitialAccessibilityFocus (U/34).
//   Tree navigation (getParent/getChild/getChildCount) goes through AccessibilityServiceTree, so
//   the algorithm sees the tree TalkBack sees (non-important Views absent, their children hoisted)
//   even though the Runner reads with FLAG_INCLUDE_NOT_IMPORTANT_VIEWS. Nodes hidden from
//   services are never focused. Upstream logic is otherwise unchanged.
package app.vivaz.trail.runner.vendor.talkback;

import android.graphics.Rect;
import android.os.Build;
import android.text.TextUtils;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.accessibility.AccessibilityNodeInfo.RangeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

public class AccessibilityNodeInfoUtils {

  /**
   * Class for Samsung's TouchWiz implementation of AdapterView. May be {@code null} on non-Samsung
   * devices (and always null in the Runner process — the fallback is exact class-name equality).
   */
  private static final Class<?> CLASS_TOUCHWIZ_TWADAPTERVIEW =
      loadClassOrNull("com.sec.android.touchwiz.widget.TwAdapterView");

  /** Returns text from an accessibility-node. */
  public static CharSequence getText(AccessibilityNodeInfo node) {
    return (node == null) ? null : node.getText();
  }

  /** Filter that defines which types of views should be auto-scrolled. */
  public static final Filter<AccessibilityNodeInfo> FILTER_AUTO_SCROLL =
      new Filter<AccessibilityNodeInfo>() {
        @Override
        public boolean accept(AccessibilityNodeInfo node) {
          if (!isScrollable(node) || !isVisible(node)) {
            return false;
          }
          int role = Role.getRole(node);
          return role == Role.ROLE_DROP_DOWN_LIST
              || role == Role.ROLE_LIST
              || role == Role.ROLE_GRID
              || role == Role.ROLE_SCROLL_VIEW
              || role == Role.ROLE_HORIZONTAL_SCROLL_VIEW
              || nodeMatchesAnyClassByType(node, CLASS_TOUCHWIZ_TWADAPTERVIEW);
        }
      };

  public static boolean shouldFocusNode(AccessibilityNodeInfo node) {
    return shouldFocusNode(node, null, true);
  }

  public static boolean shouldFocusNode(
      final AccessibilityNodeInfo node, final Map<AccessibilityNodeInfo, Boolean> speakingNodesCache) {
    return shouldFocusNode(node, speakingNodesCache, true);
  }

  public static boolean shouldFocusNode(
      final AccessibilityNodeInfo node,
      final Map<AccessibilityNodeInfo, Boolean> speakingNodesCache,
      boolean checkChildren) {
    if (node == null) {
      return false;
    }
    // Trail: the Runner reads with FLAG_INCLUDE_NOT_IMPORTANT_VIEWS, so the rich tree carries
    // Views that TalkBack never receives. They cannot be focus stops; their children are judged
    // against the hoisted tree (AccessibilityServiceTree). Provider (virtual) nodes always reach
    // services and stay eligible, as upstream.
    if (!AccessibilityServiceTree.isExposedToServices(node)) {
      return false;
    }
    // Inside views that support web navigation, we delegate focus to the view itself and
    // assume that it navigates to and focuses the correct elements.
    if (WebInterfaceUtils.supportsWebActions(node)) {
      AccessibilityNodeInfo webViewContainer = WebInterfaceUtils.ascendToWebViewContainer(node);
      return webViewContainer != null && webViewContainer.isVisibleToUser();
    }

    if (!isVisible(node)) {
      return false;
    }

    if (isPictureInPicture(node)) {
      // For picture-in-picture, allow focusing the root node, and any app controls inside the
      // pic-in-pic window.
      return true;
    } else {
      // Reject all non-leaf nodes that are neither actionable nor focusable, and have the same
      // bounds as the window.
      if (areBoundsIdenticalToWindow(node)
          && AccessibilityServiceTree.getChildCount(node) > 0
          && !isFocusableOrClickable(node)) {
        return false;
      }
    }

    HashSet<AccessibilityNodeInfo> visitedNodes = new HashSet<>();
    // This checks if a node is clickable, focusable, screen reader focusable, or a direct
    // speaking child of a scrollable container.
    boolean accessibilityFocusable =
        isFocusableOrClickable(node)
            || (isTopLevelScrollItem(node) && isSpeakingNode(node, null, visitedNodes));

    if (!checkChildren) {
      // End of the line. Don't check children and don't allow any recursion.
      return accessibilityFocusable;
    }

    // A node that is deemed accessibility focusable shouldn't actually get focus if it has
    // nothing to speak. For example, a view may be focusable, but if it has no text and all of
    // its children are clickable, focus should go on each child individually and not on this view.
    if (accessibilityFocusable) {
      visitedNodes.clear();
      if (AccessibilityServiceTree.getChildCount(node) == 0) {
        return true;
      } else if (isSpeakingNode(node, speakingNodesCache, visitedNodes)) {
        return true;
      } else {
        return false;
      }
    }

    // At this point, the node is an unfocusable target. If it has no focusable ancestors, but it
    // still has text, then it should receive focus and be read aloud.
    Filter<AccessibilityNodeInfo> filter =
        new Filter<AccessibilityNodeInfo>() {
          @Override
          public boolean accept(AccessibilityNodeInfo node) {
            return shouldFocusNode(node, speakingNodesCache, false);
          }
        };

    if (!hasMatchingAncestor(node, filter) && (hasText(node) || hasStateDescription(node))) {
      return true;
    }

    return false;
  }

  public static boolean isPictureInPicture(AccessibilityNodeInfo node) {
    return node != null && windowIsPictureInPicture(getWindow(node));
  }

  // Folded from AccessibilityWindowInfoUtils.isPictureInPicture.
  private static boolean windowIsPictureInPicture(AccessibilityWindowInfo window) {
    return isAtLeastO() && (window != null) && window.isInPictureInPictureMode();
  }

  public static AccessibilityWindowInfo getWindow(AccessibilityNodeInfo node) {
    if (node == null) {
      return null;
    }
    try {
      return node.getWindow();
    } catch (SecurityException e) {
      return null;
    }
  }

  public static boolean isActionableForAccessibility(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    if (isClickable(node) || isLongClickable(node)) {
      return true;
    }
    if (node.isFocusable()) {
      return true;
    }
    // Sliders expose adjustment through RangeInfo/ACTION_SET_PROGRESS, not
    // necessarily click/focus. Without this, the TalkBack crop marks a valid
    // SeekBar as absent from the assistive surface.
    if (hasValidRangeInfo(node)
        || supportsAnyAction(node, AccessibilityAction.ACTION_SET_PROGRESS)) {
      return true;
    }
    if (WebInterfaceUtils.hasNativeWebContent(node)) {
      return supportsAnyAction(node, AccessibilityNodeInfo.ACTION_FOCUS);
    }
    return supportsAnyAction(
        node,
        AccessibilityNodeInfo.ACTION_FOCUS,
        AccessibilityNodeInfo.ACTION_NEXT_HTML_ELEMENT,
        AccessibilityNodeInfo.ACTION_PREVIOUS_HTML_ELEMENT);
  }

  public static boolean isClickable(AccessibilityNodeInfo node) {
    return node != null
        && (node.isClickable() || supportsAnyAction(node, AccessibilityNodeInfo.ACTION_CLICK));
  }

  public static boolean isLongClickable(AccessibilityNodeInfo node) {
    return node != null
        && (node.isLongClickable()
            || supportsAnyAction(node, AccessibilityNodeInfo.ACTION_LONG_CLICK));
  }

  public static boolean hasMatchingAncestor(
      AccessibilityNodeInfo node, Filter<AccessibilityNodeInfo> filter) {
    return (node != null) && (getMatchingAncestor(node, filter) != null);
  }

  public static AccessibilityNodeInfo getSelfOrMatchingAncestor(
      AccessibilityNodeInfo node, Filter<AccessibilityNodeInfo> filter) {
    if (node == null) {
      return null;
    }
    if (filter.accept(node)) {
      return node;
    }
    return getMatchingAncestor(node, filter);
  }

  public static AccessibilityNodeInfo getMatchingAncestor(
      AccessibilityNodeInfo node, Filter<AccessibilityNodeInfo> filter) {
    return getMatchingAncestor(node, null, filter);
  }

  private static AccessibilityNodeInfo getMatchingAncestor(
      AccessibilityNodeInfo node, AccessibilityNodeInfo end, Filter<AccessibilityNodeInfo> filter) {
    if (node == null) {
      return null;
    }
    final HashSet<AccessibilityNodeInfo> ancestors = new HashSet<>();
    ancestors.add(node);
    node = AccessibilityServiceTree.getParent(node);
    while (node != null) {
      if (!ancestors.add(node)) {
        return null;
      }
      if (end != null && node.equals(end)) {
        return null;
      }
      if (filter.accept(node)) {
        return node;
      }
      node = AccessibilityServiceTree.getParent(node);
    }
    return null;
  }

  private static boolean isSpeakingNode(
      AccessibilityNodeInfo node,
      Map<AccessibilityNodeInfo, Boolean> speakingNodesCache,
      Set<AccessibilityNodeInfo> visitedNodes) {
    if (speakingNodesCache != null && speakingNodesCache.containsKey(node)) {
      return speakingNodesCache.get(node);
    }

    boolean result = false;
    if (hasText(node)) {
      result = true;
    } else if (hasStateDescription(node)) {
      result = true;
    } else if (node.isCheckable()) { // Special case for check boxes.
      result = true;
    } else if (hasNonActionableSpeakingChildren(node, speakingNodesCache, visitedNodes)) {
      // Special case for containers with non-focusable content. In this case, the container
      // should speak its non-focusable yet speakable content.
      result = true;
    }

    if (speakingNodesCache != null) {
      speakingNodesCache.put(node, result);
    }

    return result;
  }

  private static boolean hasNonActionableSpeakingChildren(
      AccessibilityNodeInfo node,
      Map<AccessibilityNodeInfo, Boolean> speakingNodesCache,
      Set<AccessibilityNodeInfo> visitedNodes) {
    final List<AccessibilityNodeInfo> children = AccessibilityServiceTree.getChildren(node);

    for (AccessibilityNodeInfo child : children) {
      if (!visitedNodes.add(child)) {
        return false;
      }

      // Ignore invisible nodes.
      if (!isVisible(child)) {
        continue;
      }

      // Ignore focusable nodes.
      if (isFocusableOrClickable(child)) {
        continue;
      }

      // Ignore top level scroll items that 1) are speaking and 2) have non-clickable parents.
      if ((isTopLevelScrollItem(child) && isSpeakingNode(child, speakingNodesCache, visitedNodes))
          && !(isClickable(node) || isLongClickable(node))) {
        continue;
      }

      // Recursively check non-focusable child nodes.
      if (isSpeakingNode(child, speakingNodesCache, visitedNodes)) {
        return true;
      }
    }

    return hasInvisibleNonActionableSpeakingChildren(node, children);
  }

  private static boolean hasInvisibleNonActionableSpeakingChildren(
      AccessibilityNodeInfo node, List<AccessibilityNodeInfo> children) {
    // We don't want the presence of invisible children to lead to focus being set on a scrollable
    // parent that is capable of showing partially-visible data.
    if (FILTER_AUTO_SCROLL.accept(node)) {
      return false;
    }

    for (AccessibilityNodeInfo child : children) {
      if (!child.isVisibleToUser()
          && hasText(child)
          && !(isScreenReaderFocusable(child) || isActionableForAccessibility(child))) {
        return true;
      }
    }
    return false;
  }

  public static boolean supportsAnyAction(AccessibilityNodeInfo node, AccessibilityAction... actions) {
    if (node == null) {
      return false;
    }
    final List<AccessibilityAction> supportedActions = node.getActionList();
    for (AccessibilityAction action : actions) {
      if (supportedActions.contains(action)) {
        return true;
      }
    }
    return false;
  }

  public static boolean supportsAnyAction(AccessibilityNodeInfo node, int... actions) {
    if (node != null) {
      final int supportedActions = node.getActions();
      for (int action : actions) {
        if ((supportedActions & action) == action) {
          return true;
        }
      }
    }
    return false;
  }

  public static boolean supportsAction(AccessibilityNodeInfo node, int action) {
    List<AccessibilityAction> actions = node.getActionList();
    int size = actions.size();
    for (int i = 0; i < size; ++i) {
      AccessibilityAction actionCompat = actions.get(i);
      if (actionCompat.getId() == action) {
        return true;
      }
    }
    return false;
  }

  public static boolean isScrollable(AccessibilityNodeInfo node) {
    return supportsAnyAction(
        node,
        AccessibilityAction.ACTION_SCROLL_FORWARD,
        AccessibilityAction.ACTION_SCROLL_BACKWARD,
        AccessibilityAction.ACTION_SCROLL_DOWN,
        AccessibilityAction.ACTION_SCROLL_UP,
        AccessibilityAction.ACTION_SCROLL_RIGHT,
        AccessibilityAction.ACTION_SCROLL_LEFT);
  }

  private static boolean hasText(AccessibilityNodeInfo node) {
    return node != null
        && node.getCollectionInfo() == null
        && (!TextUtils.isEmpty(getText(node))
            || !TextUtils.isEmpty(node.getContentDescription())
            || !TextUtils.isEmpty(hintText(node)));
  }

  private static boolean hasStateDescription(AccessibilityNodeInfo node) {
    return node != null
        && (!TextUtils.isEmpty(stateDescription(node))
            || node.isCheckable()
            || hasValidRangeInfo(node));
  }

  private static boolean isFocusableOrClickable(AccessibilityNodeInfo node) {
    return (node != null)
        && isVisible(node)
        && (isScreenReaderFocusable(node) || isActionableForAccessibility(node));
  }

  public static boolean isTopLevelScrollItem(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    if (!isVisible(node)) {
      return false;
    }
    AccessibilityNodeInfo parent = AccessibilityServiceTree.getParent(node);
    return isScrollItem(parent);
  }

  private static boolean isScrollItem(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    if (Role.getRole(node) == Role.ROLE_DROP_DOWN_LIST) {
      return false;
    }
    if (isScrollable(node)) {
      return true;
    }
    int parentRole = Role.getRole(node);
    return parentRole == Role.ROLE_LIST
        || parentRole == Role.ROLE_GRID
        || parentRole == Role.ROLE_SCROLL_VIEW
        || parentRole == Role.ROLE_HORIZONTAL_SCROLL_VIEW
        || nodeMatchesAnyClassByType(node, CLASS_TOUCHWIZ_TWADAPTERVIEW);
  }

  public static boolean nodeMatchesAnyClassByType(
      AccessibilityNodeInfo node, Class<?>... referenceClasses) {
    if (node == null) {
      return false;
    }
    for (Class<?> referenceClass : referenceClasses) {
      if (ClassLoadingCache.checkInstanceOf(node.getClassName(), referenceClass)) {
        return true;
      }
    }
    return false;
  }

  public static boolean isVisible(AccessibilityNodeInfo node) {
    return node != null
        && (node.isVisibleToUser()
            || (WebInterfaceUtils.isWebContainer(node)
                && Role.getRole(node) != Role.ROLE_WEB_VIEW));
  }

  private static boolean areBoundsIdenticalToWindow(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    AccessibilityWindowInfo window = getWindow(node);
    if (window == null) {
      return false;
    }
    Rect windowBounds = new Rect();
    window.getBoundsInScreen(windowBounds);
    Rect nodeBounds = new Rect();
    node.getBoundsInScreen(nodeBounds);
    return windowBounds.equals(nodeBounds);
  }

  public static boolean hasValidRangeInfo(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    final RangeInfo rangeInfo = node.getRangeInfo();
    if (rangeInfo == null) {
      return false;
    }
    final float maxProgress = rangeInfo.getMax();
    final float minProgress = rangeInfo.getMin();
    final float currentProgress = rangeInfo.getCurrent();
    final float diffProgress = maxProgress - minProgress;
    return (diffProgress > 0.0f)
        && (currentProgress >= minProgress)
        && (currentProgress <= maxProgress);
  }

  // Reachable only from OrderedTraversalController.reorderTree(). Raw API is 34.
  public static boolean hasRequestInitialAccessibilityFocus(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      return node.hasRequestInitialAccessibilityFocus();
    }
    return false;
  }

  // ---- version-gated node accessors + folded helpers ----

  // AccessibilityNodeInfo.isScreenReaderFocusable() is API 28 (P). Below that, false-by-default.
  private static boolean isScreenReaderFocusable(AccessibilityNodeInfo node) {
    return node != null
        && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        && node.isScreenReaderFocusable();
  }

  // getHintText() is API 26 (O).
  private static CharSequence hintText(AccessibilityNodeInfo node) {
    if (node == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
      return null;
    }
    return node.getHintText();
  }

  // getStateDescription() is API 30 (R).
  private static CharSequence stateDescription(AccessibilityNodeInfo node) {
    if (node == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
      return null;
    }
    return node.getStateDescription();
  }

  // Folded from BuildVersionUtils.isAtLeastO.
  private static boolean isAtLeastO() {
    return Build.VERSION.SDK_INT >= Build.VERSION_CODES.O;
  }

  // Folded from compat/CompatUtils.getClass.
  private static Class<?> loadClassOrNull(String className) {
    if (TextUtils.isEmpty(className)) {
      return null;
    }
    try {
      return Class.forName(className);
    } catch (ClassNotFoundException e) {
      return null;
    }
  }
}
