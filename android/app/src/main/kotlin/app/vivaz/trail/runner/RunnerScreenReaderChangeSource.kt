package app.vivaz.trail.runner

import android.os.Handler
import android.os.HandlerThread

/**
 * "The screen reader journal has something new": a phrase TalkBack said through
 * [TrailSpeechService], an app announcement, a live region, a pane title, a screen change or the
 * reader's focus moving ([RunnerScreenReaderJournal]). The host reads the journal from its mark
 * when told, instead of reading it on a timer. A burst is one signal per [throttleMilliseconds];
 * the signal runs on its own thread (the journal is written from the accessibility listener and
 * the speech service, neither of which may write the socket).
 */
internal class RunnerScreenReaderChangeSource(
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
) {
  private var thread: HandlerThread? = null
  @Volatile private var scheduled = false

  @Synchronized
  fun start(onChange: () -> Unit) {
    if (thread != null) return
    val worker = HandlerThread("TrailRunnerScreenReaderChanges").apply { start() }
    val handler = Handler(worker.looper)
    RunnerScreenReaderJournal.setListener {
      if (!scheduled) {
        scheduled = true
        handler.postDelayed({
          scheduled = false
          onChange()
        }, throttleMilliseconds)
      }
    }
    thread = worker
  }

  @Synchronized
  fun stop() {
    val worker = thread ?: return
    RunnerScreenReaderJournal.setListener(null)
    thread = null
    worker.quitSafely()
    scheduled = false
  }

  companion object {
    const val DEFAULT_THROTTLE_MILLISECONDS = 50L
  }
}
