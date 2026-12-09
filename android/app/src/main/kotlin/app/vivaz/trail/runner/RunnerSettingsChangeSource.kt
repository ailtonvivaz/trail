package app.vivaz.trail.runner

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.provider.Settings
import android.util.Log

/**
 * "An accessibility, display or screen reader setting changed", from the Settings providers (the
 * Settings app, `settings put`, `cmd uimode`, anything). One observer per table (system, secure,
 * global) watches the descendants and keeps only the keys the host reads; a change with no key in
 * its Uri signals anyway. The observers run on their own thread (never the main one, where no
 * socket may be written); a burst is one signal per [throttleMilliseconds].
 */
internal class RunnerSettingsChangeSource(
  private val context: Context,
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
) {
  private var observers: List<ContentObserver> = emptyList()
  private var thread: HandlerThread? = null
  @Volatile private var scheduled = false

  @Synchronized
  fun start(onChange: () -> Unit) {
    if (observers.isNotEmpty()) return
    val worker = HandlerThread("TrailRunnerSettingsChanges").apply { start() }
    val handler = Handler(worker.looper)
    val observer = object : ContentObserver(handler) {
      override fun onChange(selfChange: Boolean, uri: Uri?) {
        if (!isWatched(uri?.lastPathSegment)) return
        if (scheduled) return
        scheduled = true
        handler.postDelayed({
          scheduled = false
          onChange()
        }, throttleMilliseconds)
      }
    }
    val tables = listOf(Settings.System.CONTENT_URI, Settings.Secure.CONTENT_URI, Settings.Global.CONTENT_URI)
    tables.forEach { context.contentResolver.registerContentObserver(it, true, observer) }
    // One observer object serves the three tables; unregistering it once drops them all.
    observers = listOf(observer)
    thread = worker
  }

  @Synchronized
  fun stop() {
    val registered = observers.firstOrNull() ?: return
    observers = emptyList()
    try {
      context.contentResolver.unregisterContentObserver(registered)
    } catch (error: IllegalArgumentException) {
      Log.d(LOG_TAG, "Settings observer was already gone.", error)
    }
    thread?.quitSafely()
    thread = null
    scheduled = false
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerSettings"
    const val DEFAULT_THROTTLE_MILLISECONDS = 100L

    /** The keys the host's accessibility settings, screen reader and rotation lock reads depend on. */
    val WATCHED_KEYS: Set<String> = setOf(
      "font_scale",
      "accessibility_display_inversion_enabled",
      "font_weight_adjustment",
      "high_text_contrast_enabled",
      "window_animation_scale",
      "transition_animation_scale",
      "animator_duration_scale",
      "accessibility_display_daltonizer_enabled",
      "accessibility_display_daltonizer",
      "ui_night_mode",
      "display_density_forced",
      "enabled_accessibility_services",
      "accessibility_enabled",
      "touch_exploration_enabled",
      // The speech rate TalkBack passes with every phrase (R5).
      "tts_default_rate",
      // The rotation lock: `Settings.System.ACCELEROMETER_ROTATION` (auto-rotate)
      // and `USER_ROTATION` (the held turn), which `cmd window user-rotation` writes too.
      Settings.System.ACCELEROMETER_ROTATION,
      Settings.System.USER_ROTATION,
    )

    private val TABLE_SEGMENTS = setOf("system", "secure", "global")

    /** A Uri with no key (the table itself, or none) is signaled: the host's read drops a no-op. */
    fun isWatched(lastPathSegment: String?): Boolean =
      lastPathSegment == null || lastPathSegment in TABLE_SEGMENTS || lastPathSegment in WATCHED_KEYS
  }
}
