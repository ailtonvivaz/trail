// Captured from the API 36 emulator with AndroidProtectedScreenReader.shellScript
// (long configuration lines cut at 120 characters; window headers kept whole).

enum AndroidProtectedScreenFixtures {
    static let unlocked = #"""
      Window #0 Window{9afaa72 u0 ScreenDecorOverlayBottom}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@8815e6
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #1 Window{3bfa332 u0 ScreenDecorOverlay}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@29c75e8
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #2 Window{aad3d21 u0 Taskbar}:
        mDisplayId=0 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@38a9f2b
        mOwnerUid=10185 showForAllUsers=true package=com.google.android.apps.nexuslauncher appop=NONE
          fl=NOT_FOCUSABLE FLAG_SLIPPERY
        isVisible=true
      Window #3 Window{7ea8bf5 u0 NotificationShade}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cd3d4df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE TOUCHABLE_WHEN_WAKING WATCH_OUTSIDE_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #4 Window{8b75c65 u0 StatusBar}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@ac99c2e
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #5 Window{ef535a4 u0 ShellDropTarget}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@dca0c6a
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED
        isVisible=false
      Window #6 Window{6a9a788 u0 InputMethod}:
        mDisplayId=0 mSession=Session{f2052e0 3033:u0a10164} mClient=android.os.BinderProxy@b78972b
        mOwnerUid=10164 showForAllUsers=false package=com.google.android.inputmethod.latin appop=NONE
          fl=NOT_FOCUSABLE LAYOUT_IN_SCREEN SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #7 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:
        mDisplayId=0 taskId=40 mSession=Session{d14b657 4579:u0a10214} mClient=android.os.BinderProxy@ecad8d9
        mOwnerUid=10214 showForAllUsers=false package=com.trail.sample appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #8 Window{9946fd1 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}:
        mDisplayId=0 taskId=2 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@2b59ef8
        mOwnerUid=10185 showForAllUsers=false package=com.google.android.apps.nexuslauncher appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SHOW_WALLPAPER SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUND
        isVisible=false
      Window #9 Window{f880b2a u0 com.android.systemui.wallpapers.ImageWallpaper}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cbd9c15
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE LAYOUT_IN_SCREEN LAYOUT_NO_LIMITS SCALED LAYOUT_INSET_DECOR
        isVisible=false
      mGlobalConfiguration={1.6 310mcc260mnc [en_US] ldltr sw411dp w411dp h914dp 420dpi nrml long port finger qwerty/v/v dpa
      mHasPermanentDpad=false
      mTopFocusedDisplayId=0
      imeLayeringTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      imeInputTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      imeControlTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      Minimum task size of display#0 220
      Minimum task size of display#2 220
      mBlurEnabled=true
      mDisableSecureWindows=false
      1 windows for accessibility observer(s):
      AccessibilityWindowsPopulator
      Display #0: [3bfa332 ScreenDecorOverlay, frame=[Rect(0, 0 - 1080, 132)], touchableRegion=SkRegion((479,0,601,132)), sc
      mInputMethodWindow=Window{6a9a788 u0 InputMethod}
      mTraversalScheduled=false
      mSystemBooted=true mDisplayEnabled=true
      mTransactionSequence=677
      mRotation=0
      mLastOrientation=1
      mWaitingForConfig=false
      mWindowsInsetsChanged=0
      mDisplayRotationWatchers: [ 10185->0]
      Animation settings: disabled=false window=1.0 transition=1.0 animator=1.0
    """#

    static let clockLockScreen = #"""
      Window #0 Window{9afaa72 u0 ScreenDecorOverlayBottom}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@8815e6
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #1 Window{3bfa332 u0 ScreenDecorOverlay}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@29c75e8
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #2 Window{aad3d21 u0 Taskbar}:
        mDisplayId=0 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@38a9f2b
        mOwnerUid=10185 showForAllUsers=true package=com.google.android.apps.nexuslauncher appop=NONE
          fl=NOT_FOCUSABLE FLAG_SLIPPERY
        isVisible=true
      Window #3 Window{7ea8bf5 u0 NotificationShade}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cd3d4df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=TOUCHABLE_WHEN_WAKING ALT_FOCUSABLE_IM WATCH_OUTSIDE_TOUCH SHOW_WALLPAPER HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR
        isVisible=true
      Window #4 Window{8b75c65 u0 StatusBar}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@ac99c2e
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #5 Window{6a9a788 u0 InputMethod}:
        mDisplayId=0 mSession=Session{f2052e0 3033:u0a10164} mClient=android.os.BinderProxy@b78972b
        mOwnerUid=10164 showForAllUsers=false package=com.google.android.inputmethod.latin appop=NONE
          fl=NOT_FOCUSABLE LAYOUT_IN_SCREEN SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #6 Window{ef535a4 u0 ShellDropTarget}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@dca0c6a
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED
        isVisible=false
      Window #7 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:
        mDisplayId=0 taskId=40 mSession=Session{d14b657 4579:u0a10214} mClient=android.os.BinderProxy@ecad8d9
        mOwnerUid=10214 showForAllUsers=false package=com.trail.sample appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #8 Window{9946fd1 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}:
        mDisplayId=0 taskId=2 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@2b59ef8
        mOwnerUid=10185 showForAllUsers=false package=com.google.android.apps.nexuslauncher appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SHOW_WALLPAPER SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUND
        isVisible=false
      Window #9 Window{f880b2a u0 com.android.systemui.wallpapers.ImageWallpaper}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cbd9c15
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE LAYOUT_IN_SCREEN LAYOUT_NO_LIMITS SCALED LAYOUT_INSET_DECOR
        isVisible=true
      mGlobalConfiguration={1.6 310mcc260mnc [en_US] ldltr sw411dp w411dp h914dp 420dpi nrml long port finger qwerty/v/v dpa
      mHasPermanentDpad=false
      mTopFocusedDisplayId=0
      imeInputTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      imeControlTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      Minimum task size of display#0 220
      Minimum task size of display#2 220
      mBlurEnabled=true
      mDisableSecureWindows=false
      1 windows for accessibility observer(s):
      AccessibilityWindowsPopulator
      Display #0: [3bfa332 ScreenDecorOverlay, frame=[Rect(0, 0 - 1080, 132)], touchableRegion=SkRegion((479,0,601,132)), sc
      mInputMethodWindow=Window{6a9a788 u0 InputMethod}
      mTraversalScheduled=false
      mSystemBooted=true mDisplayEnabled=true
      mTransactionSequence=700
      mRotation=0
      mLastOrientation=5
      mWaitingForConfig=false
      mWindowsInsetsChanged=0
      mDisplayRotationWatchers: [ 10185->0]
      Animation settings: disabled=false window=1.0 transition=1.0 animator=1.0
    """#

    static let bouncer = #"""
      Window #0 Window{9afaa72 u0 ScreenDecorOverlayBottom}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@8815e6
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #1 Window{3bfa332 u0 ScreenDecorOverlay}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@29c75e8
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #2 Window{aad3d21 u0 Taskbar}:
        mDisplayId=0 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@38a9f2b
        mOwnerUid=10185 showForAllUsers=true package=com.google.android.apps.nexuslauncher appop=NONE
          fl=NOT_FOCUSABLE FLAG_SLIPPERY
        isVisible=true
      Window #3 Window{7ea8bf5 u0 NotificationShade}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cd3d4df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=TOUCHABLE_WHEN_WAKING SECURE ALT_FOCUSABLE_IM WATCH_OUTSIDE_TOUCH SHOW_WALLPAPER HARDWARE_ACCELERATED DRAWS_SYS
        isVisible=true
      Window #4 Window{8b75c65 u0 StatusBar}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@ac99c2e
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #5 Window{6a9a788 u0 InputMethod}:
        mDisplayId=0 mSession=Session{f2052e0 3033:u0a10164} mClient=android.os.BinderProxy@b78972b
        mOwnerUid=10164 showForAllUsers=false package=com.google.android.inputmethod.latin appop=NONE
          fl=NOT_FOCUSABLE LAYOUT_IN_SCREEN SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #6 Window{ef535a4 u0 ShellDropTarget}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@dca0c6a
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED
        isVisible=false
      Window #7 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:
        mDisplayId=0 taskId=40 mSession=Session{d14b657 4579:u0a10214} mClient=android.os.BinderProxy@ecad8d9
        mOwnerUid=10214 showForAllUsers=false package=com.trail.sample appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #8 Window{9946fd1 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}:
        mDisplayId=0 taskId=2 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@2b59ef8
        mOwnerUid=10185 showForAllUsers=false package=com.google.android.apps.nexuslauncher appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SHOW_WALLPAPER SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUND
        isVisible=false
      Window #9 Window{f880b2a u0 com.android.systemui.wallpapers.ImageWallpaper}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cbd9c15
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE LAYOUT_IN_SCREEN LAYOUT_NO_LIMITS SCALED LAYOUT_INSET_DECOR
        isVisible=true
      mGlobalConfiguration={1.6 310mcc260mnc [en_US] ldltr sw411dp w411dp h914dp 420dpi nrml long port finger qwerty/v/v dpa
      mHasPermanentDpad=false
      mTopFocusedDisplayId=0
      imeInputTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      imeControlTarget in display# 0 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}
      Minimum task size of display#0 220
      Minimum task size of display#2 220
      mBlurEnabled=true
      mDisableSecureWindows=false
      1 windows for accessibility observer(s):
      AccessibilityWindowsPopulator
      Display #0: [3bfa332 ScreenDecorOverlay, frame=[Rect(0, 0 - 1080, 132)], touchableRegion=SkRegion((479,0,601,132)), sc
      mInputMethodWindow=Window{6a9a788 u0 InputMethod}
      mTraversalScheduled=false
      mSystemBooted=true mDisplayEnabled=true
      mTransactionSequence=701
      mRotation=0
      mLastOrientation=5
      mWaitingForConfig=false
      mWindowsInsetsChanged=0
      mDisplayRotationWatchers: [ 10185->0]
      Animation settings: disabled=false window=1.0 transition=1.0 animator=1.0
    @@trail-protected-screen:lock
        CredentialType: PIN
    """#

    static let biometricPrompt = #"""
      Window #0 Window{9afaa72 u0 ScreenDecorOverlayBottom}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@8815e6
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #1 Window{3bfa332 u0 ScreenDecorOverlay}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@29c75e8
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #2 Window{aad3d21 u0 Taskbar}:
        mDisplayId=0 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@38a9f2b
        mOwnerUid=10185 showForAllUsers=true package=com.google.android.apps.nexuslauncher appop=NONE
          fl=NOT_FOCUSABLE FLAG_SLIPPERY
        isVisible=true
      Window #3 Window{7ea8bf5 u0 NotificationShade}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cd3d4df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE TOUCHABLE_WHEN_WAKING WATCH_OUTSIDE_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #4 Window{8b75c65 u0 StatusBar}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@ac99c2e
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #5 Window{6a9a788 u0 InputMethod}:
        mDisplayId=0 mSession=Session{f2052e0 3033:u0a10164} mClient=android.os.BinderProxy@b78972b
        mOwnerUid=10164 showForAllUsers=false package=com.google.android.inputmethod.latin appop=NONE
          fl=NOT_FOCUSABLE LAYOUT_IN_SCREEN SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #6 Window{982d6f5 u0 BiometricPrompt}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@e9267df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=DIM_BEHIND SECURE SHOW_WHEN_LOCKED HARDWARE_ACCELERATED
        isVisible=true
      Window #7 Window{ef535a4 u0 ShellDropTarget}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@dca0c6a
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED
        isVisible=false
      Window #8 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:
        mDisplayId=0 taskId=40 mSession=Session{d14b657 4579:u0a10214} mClient=android.os.BinderProxy@ecad8d9
        mOwnerUid=10214 showForAllUsers=false package=com.trail.sample appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #9 Window{9946fd1 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}:
        mDisplayId=0 taskId=2 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@2b59ef8
        mOwnerUid=10185 showForAllUsers=false package=com.google.android.apps.nexuslauncher appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SHOW_WALLPAPER SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUND
        isVisible=false
      Window #10 Window{f880b2a u0 com.android.systemui.wallpapers.ImageWallpaper}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cbd9c15
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE LAYOUT_IN_SCREEN LAYOUT_NO_LIMITS SCALED LAYOUT_INSET_DECOR
        isVisible=false
      mGlobalConfiguration={1.6 310mcc260mnc [en_US] ldltr sw411dp w411dp h914dp 420dpi nrml long port finger qwerty/v/v dpa
      mHasPermanentDpad=false
      mTopFocusedDisplayId=0
      imeLayeringTarget in display# 0 Window{982d6f5 u0 BiometricPrompt}
      imeInputTarget in display# 0 Window{982d6f5 u0 BiometricPrompt}
      imeControlTarget in display# 0 Window{982d6f5 u0 BiometricPrompt}
      Minimum task size of display#0 220
      Minimum task size of display#2 220
      mBlurEnabled=true
      mDisableSecureWindows=false
      1 windows for accessibility observer(s):
      AccessibilityWindowsPopulator
      Display #0: [3bfa332 ScreenDecorOverlay, frame=[Rect(0, 0 - 1080, 132)], touchableRegion=SkRegion((479,0,601,132)), sc
      mInputMethodWindow=Window{6a9a788 u0 InputMethod}
      mTraversalScheduled=false
      mSystemBooted=true mDisplayEnabled=true
      mTransactionSequence=721
      mRotation=0
      mLastOrientation=1
      mWaitingForConfig=false
      mWindowsInsetsChanged=0
      mDisplayRotationWatchers: [ 10185->0]
      Animation settings: disabled=false window=1.0 transition=1.0 animator=1.0
    @@trail-protected-screen:biometric
    Current operation: {[25] com.android.server.biometrics.sensors.fingerprint.aidl.FingerprintAuthenticationClient, proto=3, owner=com.trail.sample, cookie=1072163609, requestId=6, userId=0}, State: 2
    """#

    static let settingsConfirmCredential = #"""
      Window #0 Window{9afaa72 u0 ScreenDecorOverlayBottom}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@8815e6
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #1 Window{3bfa332 u0 ScreenDecorOverlay}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@29c75e8
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE NOT_TOUCH_MODAL LAYOUT_IN_SCREEN FLAG_SLIPPERY
        isVisible=true
      Window #2 Window{aad3d21 u0 Taskbar}:
        mDisplayId=0 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@38a9f2b
        mOwnerUid=10185 showForAllUsers=true package=com.google.android.apps.nexuslauncher appop=NONE
          fl=NOT_FOCUSABLE FLAG_SLIPPERY
        isVisible=true
      Window #3 Window{7ea8bf5 u0 NotificationShade}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cd3d4df
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE TOUCHABLE_WHEN_WAKING WATCH_OUTSIDE_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #4 Window{8b75c65 u0 StatusBar}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@ac99c2e
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #5 Window{ef535a4 u0 ShellDropTarget}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@dca0c6a
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=SYSTEM_ALERT_WINDOW
          fl=NOT_FOCUSABLE HARDWARE_ACCELERATED
        isVisible=false
      Window #6 Window{6a9a788 u0 InputMethod}:
        mDisplayId=0 mSession=Session{f2052e0 3033:u0a10164} mClient=android.os.BinderProxy@b78972b
        mOwnerUid=10164 showForAllUsers=false package=com.google.android.inputmethod.latin appop=NONE
          fl=NOT_FOCUSABLE LAYOUT_IN_SCREEN SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #7 Window{aa5e7b4 u0 com.android.settings/com.android.settings.password.ConfirmLockPassword$InternalActivity}:
        mDisplayId=0 taskId=44 mSession=Session{20c0f23 20964:1000} mClient=android.os.BinderProxy@4b24c87
        mOwnerUid=1000 showForAllUsers=false package=com.android.settings appop=NONE
          fl=LAYOUT_IN_SCREEN SECURE LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      Window #8 Window{1fb05f0 u0 com.android.settings/com.google.android.settings.biometrics.fingerprint.ui.view.FingerprintEnrollmentActivity}:
        mDisplayId=0 taskId=44 mSession=Session{20c0f23 20964:1000} mClient=android.os.BinderProxy@d644e33
        mOwnerUid=1000 showForAllUsers=false package=com.android.settings appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #9 Window{e634e43 u0 com.android.settings/com.android.settings.biometrics.fingerprint.FingerprintEnroll}:
        mDisplayId=0 taskId=44 mSession=Session{20c0f23 20964:1000} mClient=android.os.BinderProxy@ae807f2
        mOwnerUid=1000 showForAllUsers=false package=com.android.settings appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #10 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:
        mDisplayId=0 taskId=40 mSession=Session{d14b657 4579:u0a10214} mClient=android.os.BinderProxy@ecad8d9
        mOwnerUid=10214 showForAllUsers=false package=com.trail.sample appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=false
      Window #11 Window{9946fd1 u0 com.google.android.apps.nexuslauncher/com.google.android.apps.nexuslauncher.NexusLauncherActivity}:
        mDisplayId=0 taskId=2 mSession=Session{d146526 1076:u0a10185} mClient=android.os.BinderProxy@2b59ef8
        mOwnerUid=10185 showForAllUsers=false package=com.google.android.apps.nexuslauncher appop=NONE
          fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SHOW_WALLPAPER SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUND
        isVisible=false
      Window #12 Window{f880b2a u0 com.android.systemui.wallpapers.ImageWallpaper}:
        mDisplayId=0 mSession=Session{e6fd701 935:u0a10186} mClient=android.os.BinderProxy@cbd9c15
        mOwnerUid=10186 showForAllUsers=true package=com.android.systemui appop=NONE
          fl=NOT_FOCUSABLE NOT_TOUCHABLE LAYOUT_IN_SCREEN LAYOUT_NO_LIMITS SCALED LAYOUT_INSET_DECOR
        isVisible=false
      Hiding System Alert Windows:
      #0 Window{aa5e7b4 u0 com.android.settings/com.android.settings.password.ConfirmLockPassword$InternalActivity}:
        mDisplayId=0 taskId=44 mSession=Session{20c0f23 20964:1000} mClient=android.os.BinderProxy@4b24c87
        mOwnerUid=1000 showForAllUsers=false package=com.android.settings appop=NONE
          fl=LAYOUT_IN_SCREEN SECURE LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS
        isVisible=true
      mGlobalConfiguration={1.6 310mcc260mnc [en_US] ldltr sw411dp w411dp h914dp 420dpi nrml long port finger qwerty/v/v dpa
      mHasPermanentDpad=false
      mTopFocusedDisplayId=0
      imeLayeringTarget in display# 0 Window{aa5e7b4 u0 com.android.settings/com.android.settings.password.ConfirmLockPasswo
      imeInputTarget in display# 0 Window{aa5e7b4 u0 com.android.settings/com.android.settings.password.ConfirmLockPassword$
      imeControlTarget in display# 0 Window{aa5e7b4 u0 com.android.settings/com.android.settings.password.ConfirmLockPasswor
      Minimum task size of display#0 220
      Minimum task size of display#2 220
      mBlurEnabled=true
      mDisableSecureWindows=false
      1 windows for accessibility observer(s):
      AccessibilityWindowsPopulator
      Display #0: [3bfa332 ScreenDecorOverlay, frame=[Rect(0, 0 - 1080, 132)], touchableRegion=SkRegion((479,0,601,132)), sc
      mInputMethodWindow=Window{6a9a788 u0 InputMethod}
      mTraversalScheduled=false
      mSystemBooted=true mDisplayEnabled=true
      mTransactionSequence=770
      mRotation=0
      mLastOrientation=-1
      mWaitingForConfig=false
      mWindowsInsetsChanged=0
      mDisplayRotationWatchers: [ 10185->0]
      Animation settings: disabled=false window=1.0 transition=1.0 animator=1.0
    """#
}
