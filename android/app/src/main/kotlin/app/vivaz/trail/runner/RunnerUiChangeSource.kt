package app.vivaz.trail.runner

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * "What is on screen may have changed", from the accessibility events UiAutomation already
 * receives: no polling. A burst (a scroll sends one content change every ~100 ms) is one signal
 * per [throttleMilliseconds], sent after the first event of the burst. Events that never change
 * what a tree read returns (hover, touch, gestures, announcements, accessibility focus) are dropped.
 *
 * Measured on Android 16: a still screen sends ~nothing (the status bar clock once a
 * minute); the event reaches the listener p50 1 ms after it is raised.
 */
internal class RunnerUiChangeSource(
  private val events: RunnerAccessibilityEvents,
  /**
   * The keyguard changes without a single accessibility event when the screen underneath draws
   * on its own (a GL game after the unlock). Its broadcasts ([KEYGUARD_ACTIONS]) count as a
   * screen change so the host re-reads the lock state. Null: accessibility events only.
   */
  private val context: Context? = null,
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
) {
  private val scheduled = AtomicBoolean(false)
  private var executor: ScheduledExecutorService? = null
  private var keyguardReceiver: BroadcastReceiver? = null
  private var subscriber: RunnerAccessibilityEvents.Subscriber? = null

  @Synchronized
  fun start(onChange: () -> Unit) {
    if (executor != null) return
    val timer = Executors.newSingleThreadScheduledExecutor { runnable ->
      Thread(runnable, "TrailRunnerUiChanges").apply { isDaemon = true }
    }
    executor = timer
    val listening = RunnerAccessibilityEvents.Subscriber { event ->
      if (changesScreen(event.eventType)) scheduleChange(timer, onChange)
    }
    subscriber = listening
    events.subscribe(listening)
    registerKeyguardReceiver { scheduleChange(timer, onChange) }
  }

  private fun scheduleChange(timer: ScheduledExecutorService, onChange: () -> Unit) {
    if (!scheduled.compareAndSet(false, true)) return
    try {
      timer.schedule(
        {
          scheduled.set(false)
          onChange()
        },
        throttleMilliseconds,
        TimeUnit.MILLISECONDS,
      )
    } catch (error: java.util.concurrent.RejectedExecutionException) {
      // Stopped between the event and the schedule: nobody listens any more.
      Log.d(LOG_TAG, "UI change dropped after the source stopped.", error)
    }
  }

  /** The receiver only schedules (non-blocking), so the main looper is fine: no socket is written there. */
  private fun registerKeyguardReceiver(onBroadcast: () -> Unit) {
    val host = context ?: return
    val registered = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) {
        if (isKeyguardBroadcast(intent.action)) onBroadcast()
      }
    }
    val filter = IntentFilter().apply { KEYGUARD_ACTIONS.forEach { addAction(it) } }
    try {
      // Protected broadcasts only the system can send; exported so the receiver also works from the instrumentation context.
      if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
        host.registerReceiver(registered, filter, Context.RECEIVER_EXPORTED)
      } else {
        host.registerReceiver(registered, filter)
      }
      keyguardReceiver = registered
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Keyguard broadcasts unavailable; accessibility events only.", error)
    }
  }

  @Synchronized
  fun stop() {
    val timer = executor ?: return
    executor = null
    subscriber?.let(events::unsubscribe)
    subscriber = null
    keyguardReceiver?.let { registered ->
      try {
        context?.unregisterReceiver(registered)
      } catch (error: IllegalArgumentException) {
        Log.d(LOG_TAG, "Keyguard receiver was already gone.", error)
      }
    }
    keyguardReceiver = null
    timer.shutdownNow()
    scheduled.set(false)
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerUiChanges"
    const val DEFAULT_THROTTLE_MILLISECONDS = 100L

    private const val IGNORED_EVENT_TYPES =
      AccessibilityEvent.TYPE_VIEW_HOVER_ENTER or
        AccessibilityEvent.TYPE_VIEW_HOVER_EXIT or
        AccessibilityEvent.TYPE_TOUCH_EXPLORATION_GESTURE_START or
        AccessibilityEvent.TYPE_TOUCH_EXPLORATION_GESTURE_END or
        AccessibilityEvent.TYPE_TOUCH_INTERACTION_START or
        AccessibilityEvent.TYPE_TOUCH_INTERACTION_END or
        AccessibilityEvent.TYPE_GESTURE_DETECTION_START or
        AccessibilityEvent.TYPE_GESTURE_DETECTION_END or
        AccessibilityEvent.TYPE_ANNOUNCEMENT or
        AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED or
        AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED or
        AccessibilityEvent.TYPE_ASSIST_READING_CONTEXT or
        AccessibilityEvent.TYPE_SPEECH_STATE_CHANGE

    /** Screen off/on and the user's unlock: each can flip the keyguard. */
    val KEYGUARD_ACTIONS = listOf(
      Intent.ACTION_SCREEN_OFF,
      Intent.ACTION_SCREEN_ON,
      Intent.ACTION_USER_PRESENT,
    )

    fun isKeyguardBroadcast(action: String?): Boolean = action != null && action in KEYGUARD_ACTIONS

    fun changesScreen(eventType: Int): Boolean = eventType and IGNORED_EVENT_TYPES == 0
  }
}
