/*
 * Copyright (C) 2015 The Android Open Source Project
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
// Origin: utils/.../traversal/OrderedTraversalController.java (+ the thin
//   OrderedTraversalStrategy wrapper, folded in as computeOrder()).
// Trail changes: AccessibilityNodeInfoCompat -> raw AccessibilityNodeInfo; LogUtils dropped;
//   live-navigation entry points (findPrevious/findLast/findInitial, TraversalStrategy
//   interface, SearchDirection) removed — the Runner only needs the full reading-order list
//   via dumpTree(). Reordering logic (traversalBefore/After, FAB) unchanged.
package app.vivaz.trail.runner.vendor.talkback;

import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public class OrderedTraversalController {

  private Map<AccessibilityNodeInfo, Boolean> speakingNodesCache;
  private WorkingTree tree;
  private final Map<AccessibilityNodeInfo, WorkingTree> nodeTreeMap;
  private AccessibilityNodeInfo initialFocusNode;
  private final boolean makeFabFirst;

  public OrderedTraversalController() {
    this(false);
  }

  public OrderedTraversalController(boolean makeFabFirst) {
    nodeTreeMap = new LinkedHashMap<>();
    this.makeFabFirst = makeFabFirst;
  }

  public void setSpeakingNodesCache(Map<AccessibilityNodeInfo, Boolean> speakingNodesCache) {
    this.speakingNodesCache = speakingNodesCache;
  }

  /**
   * Trail entry point: build the ordered tree for {@code root} and return the full traversal-order
   * node list. Mirrors {@code new OrderedTraversalStrategy(root)} then {@code dumpTree()}.
   */
  public static List<AccessibilityNodeInfo> computeOrder(
      AccessibilityNodeInfo root, Map<AccessibilityNodeInfo, Boolean> speakingNodesCache) {
    OrderedTraversalController controller = new OrderedTraversalController(false);
    controller.setSpeakingNodesCache(
        speakingNodesCache == null ? new HashMap<>() : speakingNodesCache);
    controller.initOrder(root, false);
    return controller.dumpTree();
  }

  public void initOrder(
      AccessibilityNodeInfo compatRoot, boolean includeChildrenOfNodesWithWebActions) {
    if (compatRoot == null) {
      return;
    }

    NodeCachedBoundsCalculator boundsCalculator = new NodeCachedBoundsCalculator();
    boundsCalculator.setSpeakingNodesCache(speakingNodesCache);
    tree =
        createWorkingTree(compatRoot, null, boundsCalculator, includeChildrenOfNodesWithWebActions);
    reorderTree(compatRoot);
  }

  private WorkingTree createWorkingTree(
      AccessibilityNodeInfo rootNode,
      WorkingTree parent,
      NodeCachedBoundsCalculator boundsCalculator,
      boolean includeChildrenOfNodesWithWebActions) {
    if (nodeTreeMap.containsKey(rootNode)) {
      // creating node tree with looped nodes - break the loop edge
      return null;
    }

    WorkingTree tree = new WorkingTree(rootNode, parent);
    nodeTreeMap.put(rootNode, tree);

    // When we reach a node that supports web navigation, we traverse using the web navigation
    // actions, so we should not try to determine the ordering of its descendants.
    if (!includeChildrenOfNodesWithWebActions && WebInterfaceUtils.supportsWebActions(rootNode)) {
      return tree;
    }

    ReorderedChildrenIterator iterator =
        ReorderedChildrenIterator.createAscendingIterator(rootNode, boundsCalculator);
    while (iterator.hasNext()) {
      AccessibilityNodeInfo child = iterator.next();
      WorkingTree childSubTree =
          createWorkingTree(child, tree, boundsCalculator, includeChildrenOfNodesWithWebActions);
      if (childSubTree != null) {
        tree.addChild(childSubTree);
      }
    }
    return tree;
  }

  private void reorderTree(AccessibilityNodeInfo compatRoot) {
    for (WorkingTree subtree : nodeTreeMap.values()) {
      AccessibilityNodeInfo node = subtree.getNode();
      if (makeFabFirst && isFab(node)) {
        WorkingTree targetTree = nodeTreeMap.get(compatRoot).getNext();
        moveNodeBefore(subtree, targetTree);
      }
      if (AccessibilityNodeInfoUtils.hasRequestInitialAccessibilityFocus(node)) {
        initialFocusNode = node;
      }
      AccessibilityNodeInfo beforeNode = node.getTraversalBefore();
      if (beforeNode != null) {
        WorkingTree targetTree = nodeTreeMap.get(beforeNode);
        moveNodeBefore(subtree, targetTree);
      } else {
        AccessibilityNodeInfo afterNode = node.getTraversalAfter();
        if (afterNode != null) {
          WorkingTree targetTree = nodeTreeMap.get(afterNode);
          moveNodeAfter(subtree, targetTree);
        }
      }
    }
  }

  /** Moves movingTree before targetTree. */
  private void moveNodeBefore(WorkingTree movingTree, WorkingTree targetTree) {
    if (movingTree == null || targetTree == null) {
      return;
    }

    if (movingTree.hasDescendant(targetTree)) {
      // no operation if move child before parent
      return;
    }

    // Find subtree to move.
    WorkingTree movingTreeRoot = getParentsThatAreMovedBeforeOrSameNode(movingTree);

    // Find destination for movingTreeRoot.
    WorkingTree parent = targetTree.getParent();
    if (movingTreeRoot.hasDescendant(parent)) {
      return; // Moving movingTreeRoot under its own descendant would create a loop.
    }

    // Unlink moving subtree from tree.
    detachSubtreeFromItsParent(movingTreeRoot);

    // swap target node with moving node on targets node parent children list
    if (parent != null) {
      parent.swapChild(targetTree, movingTreeRoot);
    }

    movingTreeRoot.setParent(parent);

    // add target node as last child of moving node
    movingTree.addChild(targetTree);
    targetTree.setParent(movingTree);
  }

  private WorkingTree getParentsThatAreMovedBeforeOrSameNode(WorkingTree movingTree) {
    WorkingTree parent = movingTree.getParent();
    if (parent == null) {
      return movingTree;
    }

    AccessibilityNodeInfo parentNode = parent.getNode();
    AccessibilityNodeInfo parentNodeBefore = parentNode.getTraversalBefore();
    if (parentNodeBefore == null) {
      return movingTree;
    }

    if (parentNodeBefore.equals(movingTree.getNode())) {
      return getParentsThatAreMovedBeforeOrSameNode(parent);
    }

    return movingTree;
  }

  private void detachSubtreeFromItsParent(WorkingTree subtree) {
    WorkingTree movingTreeParent = subtree.getParent();
    if (movingTreeParent != null) {
      movingTreeParent.removeChild(subtree);
    }
    subtree.setParent(null);
  }

  private void moveNodeAfter(WorkingTree movingTree, WorkingTree targetTree) {
    if (movingTree == null || targetTree == null) {
      return;
    }

    if (movingTree.hasDescendant(targetTree)) {
      return; // Moving movingTree under its own descendant would create a loop.
    }
    movingTree = getParentsThatAreMovedBeforeOrSameNode(movingTree);
    if (movingTree.hasDescendant(targetTree)) {
      return; // Moving movingTree under its own descendant would create a loop.
    }
    detachSubtreeFromItsParent(movingTree);
    targetTree.addChild(movingTree);
    movingTree.setParent(targetTree);
  }

  public AccessibilityNodeInfo findNext(AccessibilityNodeInfo node) {
    WorkingTree tree = nodeTreeMap.get(node);
    if (tree == null) {
      return null;
    }

    WorkingTree nextTree = tree.getNext();
    if (nextTree != null) {
      return nextTree.getNode();
    }

    return null;
  }

  /** Searches first node to be focused */
  public AccessibilityNodeInfo findFirst() {
    if (tree == null) {
      return null;
    }

    return tree.getRoot().getNode();
  }

  /**
   * Checks for the resource id and package name of specific apps. We do not check for calendar or
   * dialer since they both force accessibility focus and disrupt reordering for FABs.
   */
  private boolean isFab(AccessibilityNodeInfo node) {
    if (Role.getRole(node) == Role.ROLE_FLOATING_ACTION_BUTTON) {
      return true;
    }
    if (node.getViewIdResourceName() == null || node.getPackageName() == null) {
      return false;
    }

    String resourceName = node.getViewIdResourceName();
    CharSequence packageName = node.getPackageName();
    // Clock and Drive
    if (resourceName.contains("fab")
        && (packageName.toString().equals("com.google.android.deskclock")
            || packageName.toString().equals("com.google.android.apps.docs"))) {
      return true;
    }
    // Calendar and Contacts
    if (resourceName.contains("floating_action_button")
        && (packageName.toString().equals("com.google.android.calendar")
            || packageName.toString().equals("com.google.android.contacts"))) {
      return true;
    }

    // Gmail
    if (resourceName.contains("compose_button")
        && packageName.toString().equals("com.google.android.gm")) {
      return true;
    }

    return false;
  }

  /** Dumps the traversal order tree. */
  public List<AccessibilityNodeInfo> dumpTree() {
    List<AccessibilityNodeInfo> result = new ArrayList<>();
    AccessibilityNodeInfo node = findFirst();
    while (node != null) {
      result.add(node);
      node = findNext(node);
    }
    return result;
  }
}
