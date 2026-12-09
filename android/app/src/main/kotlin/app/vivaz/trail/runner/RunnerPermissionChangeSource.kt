package app.vivaz.trail.runner

import android.app.UiAutomation
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import java.lang.reflect.Proxy
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * "A runtime permission changed" (any app's grant or revoke, wherever it came from: the
 * permission dialog, Settings, `pm grant`), from `PackageManager.addOnPermissionsChangeListener`.
 * That is a system API: it needs `OBSERVE_GRANT_REVOKE_PERMISSIONS`, which the shell holds and the
 * instrumentation adopts only while it registers (and unregisters) the listener. The listener's
 * interface is hidden from the SDK, so it is reached by reflection.
 */
internal class RunnerPermissionChangeSource(
  private val context: Context,
  private val automation: UiAutomation,
) {
  private var listener: Any? = null
  /** The listener runs on the main thread, where no socket may be written: the push goes out on
   *  this thread, a burst (one grant often changes several permissions) as one push. */
  private var executor: ScheduledExecutorService? = null
  private val scheduled = AtomicBoolean(false)

  @Synchronized
  fun start(onChange: () -> Unit) {
    if (listener != null) return
    if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.Q) {
      throw RunnerCommandError.capabilityUnavailable(
        "Observing permission changes needs Android 10 (API 29) or later.",
      )
    }
    val packageManager = context.packageManager
    val pushes = Executors.newSingleThreadScheduledExecutor { runnable ->
      Thread(runnable, "TrailRunnerPermissionChanges").apply { isDaemon = true }
    }
    executor = pushes
    val signal = {
      if (scheduled.compareAndSet(false, true)) {
        try {
          pushes.schedule({
            scheduled.set(false)
            onChange()
          }, THROTTLE_MILLISECONDS, TimeUnit.MILLISECONDS)
        } catch (error: RejectedExecutionException) {
          Log.d(LOG_TAG, "Permission change dropped after the source stopped.", error)
        }
      }
    }
    val listenerType = Class.forName("android.content.pm.PackageManager\$OnPermissionsChangedListener")
    val proxy = Proxy.newProxyInstance(listenerType.classLoader, arrayOf(listenerType)) { proxy, method, arguments ->
      when (method.name) {
        "onPermissionsChanged" -> signal()
        "hashCode" -> return@newProxyInstance System.identityHashCode(proxy)
        "equals" -> return@newProxyInstance proxy === arguments?.firstOrNull()
        "toString" -> return@newProxyInstance "TrailRunnerPermissionListener"
      }
      null
    }
    withObservePermission {
      PackageManager::class.java
        .getMethod("addOnPermissionsChangeListener", listenerType)
        .invoke(packageManager, proxy)
    }
    listener = proxy
  }

  @Synchronized
  fun stop() {
    executor?.shutdownNow()
    executor = null
    scheduled.set(false)
    val registered = listener ?: return
    listener = null
    try {
      val listenerType = Class.forName("android.content.pm.PackageManager\$OnPermissionsChangedListener")
      withObservePermission {
        PackageManager::class.java
          .getMethod("removeOnPermissionsChangeListener", listenerType)
          .invoke(context.packageManager, registered)
      }
    } catch (error: ReflectiveOperationException) {
      Log.d(LOG_TAG, "Permission listener removal failed; it ends with the Runner.", error)
    } catch (error: SecurityException) {
      Log.d(LOG_TAG, "Permission listener removal refused; it ends with the Runner.", error)
    }
  }

  private fun withObservePermission(block: () -> Unit) {
    automation.adoptShellPermissionIdentity(OBSERVE_GRANT_REVOKE_PERMISSIONS)
    try {
      block()
    } finally {
      automation.dropShellPermissionIdentity()
    }
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerPermissions"
    private const val THROTTLE_MILLISECONDS = 100L
    private const val OBSERVE_GRANT_REVOKE_PERMISSIONS = "android.permission.OBSERVE_GRANT_REVOKE_PERMISSIONS"
  }
}
