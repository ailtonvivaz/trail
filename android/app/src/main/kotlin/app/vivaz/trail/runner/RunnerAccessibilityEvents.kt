package app.vivaz.trail.runner

import android.app.UiAutomation
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import java.util.concurrent.CopyOnWriteArrayList

/**
 * The one accessibility event listener of the Runner's UiAutomation, handing each event to every
 * subscriber. UiAutomation keeps a single listener, so a source that installed its own would replace the
 * screen reader journal's and clear it on stop, and the reader's focus and new screens would stop
 * reaching the journal while the mirror watched the screen (moto g54).
 */
internal class RunnerAccessibilityEvents {
  fun interface Subscriber {
    fun onEvent(event: AccessibilityEvent)
  }

  private val subscribers = CopyOnWriteArrayList<Subscriber>()

  /** Installs the listener once; called with the Runner's warmed automation. */
  fun attach(automation: UiAutomation) {
    automation.setOnAccessibilityEventListener(::dispatch)
  }

  fun subscribe(subscriber: Subscriber) {
    subscribers.addIfAbsent(subscriber)
  }

  fun unsubscribe(subscriber: Subscriber) {
    subscribers.remove(subscriber)
  }

  fun dispatch(event: AccessibilityEvent) {
    for (subscriber in subscribers) {
      try {
        subscriber.onEvent(event)
      } catch (error: RuntimeException) {
        Log.d(LOG_TAG, "accessibility event subscriber failed", error)
      }
    }
  }

  private companion object {
    const val LOG_TAG = "TrailRunnerA11yEvents"
  }
}
