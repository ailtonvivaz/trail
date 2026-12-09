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
// Origin: utils/src/main/java/com/google/android/accessibility/utils/traversal/WorkingTree.java
// Trail changes: AccessibilityNodeInfoCompat -> raw android.view.accessibility.AccessibilityNodeInfo;
//   Guava Iterables.getLast inlined; LogUtils calls dropped. Logic unchanged.
package app.vivaz.trail.runner.vendor.talkback;

import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/** Tree that represents Accessibility node hierarchy. It lets reorder the structure of the tree. */
public class WorkingTree {

  private final AccessibilityNodeInfo node;
  private WorkingTree parent;
  private final List<WorkingTree> children = new ArrayList<>();

  public WorkingTree(AccessibilityNodeInfo node, WorkingTree parent) {
    this.node = node;
    this.parent = parent;
  }

  public AccessibilityNodeInfo getNode() {
    return node;
  }

  public WorkingTree getParent() {
    return parent;
  }

  public void setParent(WorkingTree parent) {
    this.parent = parent;
  }

  public void addChild(WorkingTree node) {
    children.add(node);
  }

  public boolean removeChild(WorkingTree child) {
    return children.remove(child);
  }

  /** Checks whether subTree is a descendant of this WorkingTree node. */
  public boolean hasDescendant(WorkingTree tree) {

    if (ancestorsHaveLoop()) {
      return false;
    }

    // For each ancestor of target descendant node...
    WorkingTree subTree = tree;
    while (subTree != null) {
      AccessibilityNodeInfo node = subTree.getNode();

      // If ancestor is this working tree node... target is descendant of this node.
      if (this.node.equals(node)) {
        return true;
      }

      subTree = subTree.getParent();
    }

    return false;
  }

  /** Checks whether subTree is a descendant of this WorkingTree node. */
  public boolean ancestorsHaveLoop() {
    Set<AccessibilityNodeInfo> visitedNodes = new HashSet<>();

    // For each ancestor node...
    for (WorkingTree workNode = this; workNode != null; workNode = workNode.getParent()) {
      AccessibilityNodeInfo accessNode = workNode.getNode();
      if (visitedNodes.contains(accessNode)) {
        return true;
      }
      visitedNodes.add(accessNode);
    }
    return false;
  }

  public void swapChild(WorkingTree swappedChild, WorkingTree newChild) {
    int position = children.indexOf(swappedChild);
    if (position < 0) {
      return;
    }

    children.set(position, newChild);
  }

  public WorkingTree getNext() {
    if (!children.isEmpty()) {
      return children.get(0);
    }

    WorkingTree startNode = this;
    while (startNode != null) {
      WorkingTree nextSibling = startNode.getNextSibling();
      if (nextSibling != null) {
        return nextSibling;
      }

      startNode = startNode.getParent();
    }

    return null;
  }

  public WorkingTree getNextSibling() {
    WorkingTree parent = getParent();
    if (parent == null) {
      return null;
    }

    int currentIndex = parent.children.indexOf(this);
    if (currentIndex < 0) {
      return null;
    }

    currentIndex++;

    if (currentIndex >= parent.children.size()) {
      // it was last child
      return null;
    }

    return parent.children.get(currentIndex);
  }

  public WorkingTree getPrevious() {
    WorkingTree previousSibling = getPreviousSibling();
    if (previousSibling != null) {
      return previousSibling.getLastNode();
    }

    return getParent();
  }

  public WorkingTree getPreviousSibling() {
    WorkingTree parent = getParent();
    if (parent == null) {
      return null;
    }

    int currentIndex = parent.children.indexOf(this);
    if (currentIndex < 0) {
      return null;
    }

    currentIndex--;

    if (currentIndex < 0) {
      // it was first child
      return null;
    }

    return parent.children.get(currentIndex);
  }

  public WorkingTree getLastNode() {
    WorkingTree node = this;
    while (!node.children.isEmpty()) {
      node = node.children.get(node.children.size() - 1); // Guava Iterables.getLast inlined
    }

    return node;
  }

  public WorkingTree getRoot() {
    WorkingTree root = this;
    WorkingTree parent;
    while ((parent = root.getParent()) != null) {
      root = parent;
    }

    return root;
  }
}
