package app.vivaz.trail.runner

import android.Manifest
import android.app.UiAutomation
import android.content.Context
import android.location.Location
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import com.google.android.gms.location.FusedLocationProviderClient
import com.google.android.gms.location.LocationServices
import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import java.io.FileInputStream
import java.util.concurrent.TimeUnit

/** What the fused provider of Google Play Services did with a simulated location. */
internal data class RunnerFusedMockResult(
  /** True while the fused provider reports only the simulated location. */
  val active: Boolean,
  /** Why it is not active: [REASON_PLAY_SERVICES_UNAVAILABLE] or [REASON_MOCK_MODE_REFUSED]. */
  val reason: String? = null,
) {
  companion object {
    const val REASON_PLAY_SERVICES_UNAVAILABLE = "play_services_unavailable"
    const val REASON_MOCK_MODE_REFUSED = "mock_mode_refused"
  }
}

/**
 * Simulated location for apps that read the fused provider of Google Play Services (Google Maps and
 * most apps). The host's test providers (`cmd location providers`) replace only the framework
 * providers; the Play Services fused provider keeps its own Wi‑Fi, cell and GNSS sources, so Maps
 * alternates between the simulated and the real place. In mock mode the fused
 * provider stops those sources and reports only what its mock app gives it.
 *
 * The Runner makes itself the mock app (its own `android:mock_location` app op and location
 * permissions, through its UiAutomation, which holds the shell identity), turns mock mode on and
 * feeds the place every second on its own thread: no host round trip per fix. [clear] turns mock mode
 * off and puts the app op back to `default`. Coordinates are device location data: never logged.
 */
internal class RunnerFusedMockLocation(
  private val context: Context,
  private val automation: UiAutomation,
  private val intervalMilliseconds: Long = FEED_INTERVAL_MILLISECONDS,
) {
  private var client: FusedLocationProviderClient? = null
  private var thread: HandlerThread? = null
  private var handler: Handler? = null
  @Volatile private var latitude = 0.0
  @Volatile private var longitude = 0.0

  /** First call turns mock mode on; later calls only move the place. */
  @Synchronized
  fun set(latitude: Double, longitude: Double): RunnerFusedMockResult {
    this.latitude = latitude
    this.longitude = longitude
    if (client != null) return RunnerFusedMockResult(active = true)
    val fused = try {
      LocationServices.getFusedLocationProviderClient(context)
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Fused location client unavailable", error)
      return RunnerFusedMockResult(false, RunnerFusedMockResult.REASON_PLAY_SERVICES_UNAVAILABLE)
    }
    becomeMockApp()
    if (!await(fused.setMockMode(true), "setMockMode(true)")) {
      restoreAppOp()
      return RunnerFusedMockResult(false, RunnerFusedMockResult.REASON_MOCK_MODE_REFUSED)
    }
    val worker = HandlerThread("TrailRunnerFusedMock").apply { start() }
    val feeder = Handler(worker.looper)
    client = fused
    thread = worker
    handler = feeder
    feeder.post(object : Runnable {
      override fun run() {
        val active = client ?: return
        active.setMockLocation(location())
          .addOnFailureListener { Log.d(LOG_TAG, "setMockLocation failed", it) }
        feeder.postDelayed(this, intervalMilliseconds)
      }
    })
    return RunnerFusedMockResult(active = true)
  }

  /** Idempotent: nothing to do when mock mode is off. */
  @Synchronized
  fun clear(): RunnerFusedMockResult {
    val active = client ?: return RunnerFusedMockResult(active = false)
    client = null
    handler?.removeCallbacksAndMessages(null)
    handler = null
    thread?.quitSafely()
    thread = null
    await(active.setMockMode(false), "setMockMode(false)")
    restoreAppOp()
    return RunnerFusedMockResult(active = false)
  }

  private fun location(): Location = Location(PROVIDER).apply {
    latitude = this@RunnerFusedMockLocation.latitude
    longitude = this@RunnerFusedMockLocation.longitude
    accuracy = ACCURACY_METERS
    time = System.currentTimeMillis()
    elapsedRealtimeNanos = SystemClock.elapsedRealtimeNanos()
  }

  private fun becomeMockApp() {
    for (permission in listOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)) {
      try {
        automation.grantRuntimePermission(context.packageName, permission)
      } catch (error: SecurityException) {
        Log.d(LOG_TAG, "Location permission grant refused; permission=$permission", error)
      }
    }
    shell("appops set ${context.packageName} android:mock_location allow")
  }

  private fun restoreAppOp() {
    shell("appops set ${context.packageName} android:mock_location default")
  }

  private fun shell(command: String) {
    try {
      automation.executeShellCommand(command).use { descriptor ->
        FileInputStream(descriptor.fileDescriptor).use { it.readBytes() }
      }
    } catch (error: Exception) {
      Log.d(LOG_TAG, "Shell command failed; command=${command.substringBefore(' ')}", error)
    }
  }

  private fun await(task: Task<Void>, operation: String): Boolean = try {
    Tasks.await(task, TASK_TIMEOUT_SECONDS, TimeUnit.SECONDS)
    true
  } catch (error: Exception) {
    Log.d(LOG_TAG, "$operation failed", error)
    false
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerFusedMock"
    const val FEED_INTERVAL_MILLISECONDS = 1_000L
    private const val TASK_TIMEOUT_SECONDS = 5L
    private const val PROVIDER = "fused"
    /** Better than any real source, as the host's test providers (`--accuracy 1`). */
    private const val ACCURACY_METERS = 1f
  }
}
