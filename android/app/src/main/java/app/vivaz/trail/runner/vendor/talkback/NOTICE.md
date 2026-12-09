# Vendored TalkBack subset

Portions vendored from TalkBack (https://github.com/google/talkback), Apache License 2.0,
Copyright The Android Open Source Project / Google.

- **Scope:** the accessibility-focus algorithm (`AccessibilityNodeInfoUtils.shouldFocusNode` and its
  reachable helpers) and the reading-order traversal (`OrderedTraversalController`, `WorkingTree`,
  `ReorderedChildrenIterator`, `NodeCachedBoundsCalculator`), plus the reachable parts of `Role`,
  `Filter`, `ClassLoadingCache` and `WebInterfaceUtils`. Extracted method by method; each file header
  names its upstream origin and the Trail changes.
- **Upstream reference:** vendored on 2026-07-11 without a pinned commit. Compared on 2026-11-07 against
  `google/talkback` HEAD `229212f` (push of 2026-03-18, before the vendoring): `shouldFocusNode`,
  `isFocusableOrClickable`, `isActionableForAccessibility`, `hasMatchingAncestor`, `isSpeakingNode`
  and `isTopLevelScrollItem` match. Diff future upstream changes against that commit.
- **Trail-authored, not vendored:** `AccessibilityServiceTree.java` (the tree an accessibility service
  receives, mirroring AOSP `View#getParentForAccessibility` / `ViewGroup#addChildrenForAccessibility`).
- The legacy JS helper (`packages/driver-android-ax/android-helper`) carries the same subset.
