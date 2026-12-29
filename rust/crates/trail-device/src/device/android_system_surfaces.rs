//! The Android packages that draw system surfaces over apps.

/// A window of one of these is the system's (the status bar, a permission dialog, the installer),
/// whatever app it covers.
pub const ANDROID_SYSTEM_UI_PACKAGES: [&str; 4] = [
    "com.android.systemui",
    "com.google.android.permissioncontroller",
    "com.android.permissioncontroller",
    "com.android.packageinstaller",
];
