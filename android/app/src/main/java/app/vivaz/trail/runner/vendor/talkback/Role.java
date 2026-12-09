/*
 * Copyright (C) 2016 The Android Open Source Project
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
// Origin: utils/.../Role.java — the node-based getRole(node) path only (the
//   AccessibilityEvent-based getSourceRole/roleToString/isAdjustableRole are omitted).
// Trail changes: Compat -> raw AccessibilityNodeInfo; CollectionInfoCompat -> raw
//   CollectionInfo; version-gated branches (isTextEntryKey API29, ACTION_PAGE_* API29,
//   accessibilityActionSetProgress API24) guarded on Build.VERSION.SDK_INT (Runner minSdk 26).
package app.vivaz.trail.runner.vendor.talkback;

import android.os.Build;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.accessibility.AccessibilityNodeInfo.CollectionInfo;
import android.widget.ProgressBar;
import android.widget.SeekBar;

public class Role {

  public static final int ROLE_NONE = 0;
  public static final int ROLE_BUTTON = 1;
  public static final int ROLE_CHECK_BOX = 2;
  public static final int ROLE_DROP_DOWN_LIST = 3;
  public static final int ROLE_EDIT_TEXT = 4;
  public static final int ROLE_GRID = 5;
  public static final int ROLE_IMAGE = 6;
  public static final int ROLE_IMAGE_BUTTON = 7;
  public static final int ROLE_LIST = 8;
  public static final int ROLE_RADIO_BUTTON = 9;
  public static final int ROLE_SEEK_CONTROL = 10;
  public static final int ROLE_SWITCH = 11;
  public static final int ROLE_TAB_BAR = 12;
  public static final int ROLE_TOGGLE_BUTTON = 13;
  public static final int ROLE_VIEW_GROUP = 14;
  public static final int ROLE_WEB_VIEW = 15;
  public static final int ROLE_PAGER = 16;
  public static final int ROLE_CHECKED_TEXT_VIEW = 17;
  public static final int ROLE_PROGRESS_BAR = 18;
  public static final int ROLE_ACTION_BAR_TAB = 19;
  public static final int ROLE_DRAWER_LAYOUT = 20;
  public static final int ROLE_SLIDING_DRAWER = 21;
  public static final int ROLE_ICON_MENU = 22;
  public static final int ROLE_TOAST = 23;
  public static final int ROLE_ALERT_DIALOG = 24;
  public static final int ROLE_DATE_PICKER_DIALOG = 25;
  public static final int ROLE_TIME_PICKER_DIALOG = 26;
  public static final int ROLE_DATE_PICKER = 27;
  public static final int ROLE_TIME_PICKER = 28;
  public static final int ROLE_NUMBER_PICKER = 29;
  public static final int ROLE_SCROLL_VIEW = 30;
  public static final int ROLE_HORIZONTAL_SCROLL_VIEW = 31;
  public static final int ROLE_KEYBOARD_KEY = 32;
  public static final int ROLE_TALKBACK_EDIT_TEXT_OVERLAY = 33;
  public static final int ROLE_TEXT_ENTRY_KEY = 34;
  public static final int ROLE_STAGGERED_GRID = 35;
  public static final int ROLE_FLOATING_ACTION_BUTTON = 36;
  public static final int ROLE_NON_MODAL_ALERT = 37;
  public static final int ROLE_SNACKBAR = 38;
  public static final int ROLE_AUDIO_CAPTION = 39;
  public static final int ROLE_DIALOG = 40;
  public static final int ROLE_NAVIGATION = 41;
  public static final int ROLE_SEARCH = 42;
  public static final int ROLE_VOICE_DICTATION_BUTTON = 43;

  public static final String VOICE_DICTATION_CLASSNAME =
      "android.speech.SpeechRecognizer.VoiceDictationButton";
  public static final String TALKBACK_EDIT_TEXT_OVERLAY_CLASSNAME = "TalkbackEditTextOverlay";
  public static final String TALKBACK_LIST_CLASSNAME = "android.widget.listview";
  public static final String TALKBACK_GRID_CLASSNAME = "android.widget.gridview";
  public static final String TALKBACK_STAGGERED_GRID_CLASSNAME =
      "androidx.recyclerview.widget.StaggeredGridLayoutManager";
  public static final String TALKBACK_FLOATING_ACTION_BUTTON_CLASSNAME =
      "com.google.android.material.floatingactionbutton.FloatingActionButton";
  public static final String NON_MODAL_ALERT_CLASSNAME =
      "com.google.android.material.snackbar.BaseTransientBottomBar";
  public static final String SNACKBAR_CLASSNAME = "com.google.android.material.snackbar.SnackBar";
  public static final String AUDIO_CAPTION_CLASSNAME = "androidx.media3.ui.SubtitleView";
  public static final String DIALOG_CLASSNAME = "android.app.Dialog";
  public static final String ALERT_DIALOG_CLASSNAME = "android.app.AlertDialog";
  public static final String MATERIAL_NAVIGATION_VIEW_CLASSNAME =
      "com.google.android.material.navigation.NavigationView";
  public static final String MATERIAL_NAVIGATION_BAR_CLASSNAME =
      "com.google.android.material.navigation.NavigationBarView";
  public static final String MATERIAL_NAVIGATION_RAIL_CLASSNAME =
      "com.google.android.material.navigationrail.NavigationRailView";
  public static final String SEARCH_CLASSNAME = "android.widget.SearchView";

  public static int getRole(AccessibilityNodeInfo node) {
    if (node == null) {
      return ROLE_NONE;
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && node.isTextEntryKey()) {
      return ROLE_TEXT_ENTRY_KEY;
    }
    CharSequence className = node.getClassName();

    if (ClassLoadingCache.checkInstanceOf(className, TALKBACK_EDIT_TEXT_OVERLAY_CLASSNAME)) {
      return ROLE_TALKBACK_EDIT_TEXT_OVERLAY;
    }
    if (ClassLoadingCache.checkInstanceOf(className, TALKBACK_FLOATING_ACTION_BUTTON_CLASSNAME)) {
      return ROLE_FLOATING_ACTION_BUTTON;
    }
    if (className != null && className.toString().equals(VOICE_DICTATION_CLASSNAME)) {
      return ROLE_VOICE_DICTATION_BUTTON;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.ImageView.class)) {
      return node.isClickable() ? ROLE_IMAGE_BUTTON : ROLE_IMAGE;
    }
    if (className != null && className.toString().equals("android.widget.Image")) {
      return node.isClickable() ? ROLE_IMAGE_BUTTON : ROLE_IMAGE;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.Switch.class)) {
      return ROLE_SWITCH;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.ToggleButton.class)) {
      return ROLE_TOGGLE_BUTTON;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.RadioButton.class)) {
      return ROLE_RADIO_BUTTON;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.CompoundButton.class)) {
      return ROLE_CHECK_BOX;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.Button.class)) {
      return ROLE_BUTTON;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.CheckedTextView.class)) {
      return ROLE_CHECKED_TEXT_VIEW;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.EditText.class)) {
      return ROLE_EDIT_TEXT;
    }
    if (ClassLoadingCache.checkInstanceOf(className, SeekBar.class)
        || (AccessibilityNodeInfoUtils.hasValidRangeInfo(node)
            && supportsSetProgress(node))) {
      return ROLE_SEEK_CONTROL;
    }
    if (ClassLoadingCache.checkInstanceOf(className, ProgressBar.class)
        || (AccessibilityNodeInfoUtils.hasValidRangeInfo(node)
            && !supportsSetProgress(node))) {
      return ROLE_PROGRESS_BAR;
    }
    if (ClassLoadingCache.checkInstanceOf(
        className, android.inputmethodservice.Keyboard.Key.class)) {
      return ROLE_KEYBOARD_KEY;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.webkit.WebView.class)) {
      return ROLE_WEB_VIEW;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.TabWidget.class)) {
      return ROLE_TAB_BAR;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.HorizontalScrollView.class)
        && node.getCollectionInfo() == null) {
      return ROLE_HORIZONTAL_SCROLL_VIEW;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.ScrollView.class)) {
      return ROLE_SCROLL_VIEW;
    }
    if (ClassLoadingCache.checkInstanceOf(className, "androidx.viewpager.widget.ViewPager")
        || ClassLoadingCache.checkInstanceOf(className, "android.support.v4.view.ViewPager")
        || ClassLoadingCache.checkInstanceOf(className, "androidx.core.view.ViewPager")
        || ClassLoadingCache.checkInstanceOf(className, "com.android.internal.widget.ViewPager")) {
      return ROLE_PAGER;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.NumberPicker.class)) {
      return ROLE_NUMBER_PICKER;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.Spinner.class)) {
      return ROLE_DROP_DOWN_LIST;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.GridView.class)) {
      return ROLE_GRID;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.widget.AbsListView.class)) {
      return ROLE_LIST;
    }
    if (supportsPageAction(node)) {
      return ROLE_PAGER;
    }
    CollectionInfo collection = node.getCollectionInfo();
    if (collection != null) {
      if (ClassLoadingCache.checkInstanceOf(className, TALKBACK_LIST_CLASSNAME)) {
        return ROLE_LIST;
      }
      if (ClassLoadingCache.checkInstanceOf(className, TALKBACK_GRID_CLASSNAME)) {
        return ROLE_GRID;
      }
      if (ClassLoadingCache.checkInstanceOf(className, TALKBACK_STAGGERED_GRID_CLASSNAME)) {
        return ROLE_STAGGERED_GRID;
      }
      if (collection.getRowCount() > 1 && collection.getColumnCount() > 1) {
        return ROLE_GRID;
      } else {
        return ROLE_LIST;
      }
    }
    if (ClassLoadingCache.checkInstanceOf(className, NON_MODAL_ALERT_CLASSNAME)) {
      return ROLE_NON_MODAL_ALERT;
    }
    if (ClassLoadingCache.checkInstanceOf(className, SNACKBAR_CLASSNAME)) {
      return ROLE_SNACKBAR;
    }
    if (ClassLoadingCache.checkInstanceOf(className, AUDIO_CAPTION_CLASSNAME)) {
      return ROLE_AUDIO_CAPTION;
    }
    if (ClassLoadingCache.checkInstanceOf(className, MATERIAL_NAVIGATION_VIEW_CLASSNAME)
        || ClassLoadingCache.checkInstanceOf(className, MATERIAL_NAVIGATION_RAIL_CLASSNAME)
        || ClassLoadingCache.checkInstanceOf(className, MATERIAL_NAVIGATION_BAR_CLASSNAME)) {
      return ROLE_NAVIGATION;
    }
    if (ClassLoadingCache.checkInstanceOf(className, SEARCH_CLASSNAME)) {
      return ROLE_SEARCH;
    }
    if (ClassLoadingCache.checkInstanceOf(className, android.view.ViewGroup.class)) {
      return ROLE_VIEW_GROUP;
    }
    if (ClassLoadingCache.checkInstanceOf(className, ALERT_DIALOG_CLASSNAME)) {
      return ROLE_ALERT_DIALOG;
    }
    if (ClassLoadingCache.checkInstanceOf(className, DIALOG_CLASSNAME)) {
      return ROLE_DIALOG;
    }
    return ROLE_NONE;
  }

  // android.R.id.accessibilityActionSetProgress is API 24. Below that the branch is inert.
  private static boolean supportsSetProgress(AccessibilityNodeInfo node) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
      return false;
    }
    return AccessibilityNodeInfoUtils.supportsAction(
        node, android.R.id.accessibilityActionSetProgress);
  }

  // AccessibilityAction.ACTION_PAGE_* are API 29. Below that, no page-action ViewPager detection.
  private static boolean supportsPageAction(AccessibilityNodeInfo node) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
      return false;
    }
    return AccessibilityNodeInfoUtils.supportsAction(node, AccessibilityAction.ACTION_PAGE_UP.getId())
        || AccessibilityNodeInfoUtils.supportsAction(node, AccessibilityAction.ACTION_PAGE_DOWN.getId())
        || AccessibilityNodeInfoUtils.supportsAction(node, AccessibilityAction.ACTION_PAGE_LEFT.getId())
        || AccessibilityNodeInfoUtils.supportsAction(
            node, AccessibilityAction.ACTION_PAGE_RIGHT.getId());
  }
}
