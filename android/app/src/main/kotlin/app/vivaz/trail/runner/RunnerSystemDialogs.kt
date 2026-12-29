package app.vivaz.trail.runner

internal const val SYSTEM_UI_PACKAGE = "com.android.systemui"

/**
 * Windows Android draws over the application on the system's behalf: the runtime permission
 * dialog, the package installer and framework dialogs (package `android`, e.g. "keeps stopping").
 * Perception includes them, marked with their owner, and element input resolves in them, because
 * while one is up the application window is not even in the accessibility window list (it no
 * longer takes touches). SystemUI (status bar, notification shade) is deliberately not a dialog.
 */
internal object RunnerSystemDialogs {
  val ownerPackages: Set<String> = setOf(
    "com.google.android.permissioncontroller",
    "com.android.permissioncontroller",
    "com.google.android.packageinstaller",
    "com.android.packageinstaller",
    "android",
  )

  /** A window is a system dialog for [applicationID] unless the application is that owner itself. */
  fun isSystemDialog(
    kind: RunnerObservedWindowKind,
    packageName: String?,
    applicationID: String,
  ): Boolean =
    packageName != null &&
      packageName != applicationID &&
      packageName in ownerPackages &&
      (kind == RunnerObservedWindowKind.APPLICATION || kind == RunnerObservedWindowKind.SYSTEM)
}
