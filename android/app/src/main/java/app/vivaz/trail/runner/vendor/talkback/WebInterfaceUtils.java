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
// Origin: utils/.../WebInterfaceUtils.java — reachable subset only (web-detection helpers
//   used by shouldFocusNode / ordered traversal). Trail changes: Compat -> raw
//   AccessibilityNodeInfo; HTML-navigation/url-bar machinery omitted. Parent lookup goes through
//   AccessibilityServiceTree (the tree TalkBack sees; see that class).
package app.vivaz.trail.runner.vendor.talkback;

import android.view.accessibility.AccessibilityNodeInfo;

public class WebInterfaceUtils {

  private static final Filter<AccessibilityNodeInfo> FILTER_WEB_VIEW_CONTAINER =
      new Filter<AccessibilityNodeInfo>() {
        @Override
        public boolean accept(AccessibilityNodeInfo node) {
          if (node == null) {
            return false;
          }
          return Role.getRole(node) == Role.ROLE_WEB_VIEW
              && Role.getRole(AccessibilityServiceTree.getParent(node)) != Role.ROLE_WEB_VIEW;
        }
      };

  public static AccessibilityNodeInfo ascendToWebViewContainer(AccessibilityNodeInfo node) {
    if (!WebInterfaceUtils.supportsWebActions(node)) {
      return null;
    }
    return AccessibilityNodeInfoUtils.getSelfOrMatchingAncestor(node, FILTER_WEB_VIEW_CONTAINER);
  }

  public static boolean supportsWebActions(AccessibilityNodeInfo node) {
    return AccessibilityNodeInfoUtils.supportsAnyAction(
        node,
        AccessibilityNodeInfo.ACTION_NEXT_HTML_ELEMENT,
        AccessibilityNodeInfo.ACTION_PREVIOUS_HTML_ELEMENT);
  }

  public static boolean hasNativeWebContent(AccessibilityNodeInfo node) {
    return supportsWebActions(node);
  }

  public static boolean isWebContainer(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    return hasNativeWebContent(node) || isNodeFromFirefox(node);
  }

  private static boolean isNodeFromFirefox(AccessibilityNodeInfo node) {
    if (node == null) {
      return false;
    }
    final String packageName =
        node.getPackageName() != null ? node.getPackageName().toString() : "";
    return packageName.startsWith("org.mozilla.");
  }
}
