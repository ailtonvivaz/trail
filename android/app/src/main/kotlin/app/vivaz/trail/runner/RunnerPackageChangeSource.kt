package app.vivaz.trail.runner

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.HandlerThread
import android.util.Log

/**
 * "An application was installed, updated or removed", from the package broadcasts. The receiver
 * runs on its own thread (never the main one, where no socket may be written); a burst (an update
 * is removed + added + replaced) is one signal per [throttleMilliseconds].
 */
internal class RunnerPackageChangeSource(
  private val context: Context,
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
) {
  private var receiver: BroadcastReceiver? = null
  private var thread: HandlerThread? = null
  @Volatile private var scheduled = false

  @Synchronized
  fun start(onChange: () -> Unit) {
    if (receiver != null) return
    val worker = HandlerThread("TrailRunnerPackageChanges").apply { start() }
    val handler = Handler(worker.looper)
    val registered = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) {
        if (scheduled) return
        scheduled = true
        handler.postDelayed({
          scheduled = false
          onChange()
        }, throttleMilliseconds)
      }
    }
    val filter = IntentFilter().apply {
      addAction(Intent.ACTION_PACKAGE_ADDED)
      addAction(Intent.ACTION_PACKAGE_REMOVED)
      addAction(Intent.ACTION_PACKAGE_REPLACED)
      addAction(Intent.ACTION_PACKAGE_CHANGED)
      addDataScheme("package")
    }
    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
      context.registerReceiver(registered, filter, null, handler, Context.RECEIVER_EXPORTED)
    } else {
      context.registerReceiver(registered, filter, null, handler)
    }
    receiver = registered
    thread = worker
  }

  @Synchronized
  fun stop() {
    val registered = receiver ?: return
    receiver = null
    try {
      context.unregisterReceiver(registered)
    } catch (error: IllegalArgumentException) {
      Log.d(LOG_TAG, "Package receiver was already gone.", error)
    }
    thread?.quitSafely()
    thread = null
    scheduled = false
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerPackages"
    const val DEFAULT_THROTTLE_MILLISECONDS = 100L
  }
}
