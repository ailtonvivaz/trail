package app.vivaz.trail.runner

import android.Manifest
import android.app.UiAutomation
import android.content.Context
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Handler
import android.os.HandlerThread
import android.util.Log

/**
 * "The device's GPS fix moved", from the platform's own GPS provider: the Emulator's Extended
 * Controls, `adb emu geo fix`, a route or Trail itself. The Emulator's gRPC has no GPS stream
 * (only `getGps`), so the guest's fix is the event. The Emulator feeds a fix every second; only a
 * position that moved by at least [minimumMeters] (or the provider turning on or off) signals, and
 * a burst is one signal per [throttleMilliseconds]. The Runner grants itself the location
 * permissions through its UiAutomation (shell may grant runtime permissions) before listening.
 * The listener runs on its own thread (never the main one).
 *
 * The request is active (GPS, 1 s): with no active request the provider is OFF and a `geo fix`
 * never reaches the guest, so PASSIVE_PROVIDER hears nothing (measured on the emulator). Android shows
 * its location indicator in the status bar while it runs, only while the host subscribes.
 */
internal class RunnerLocationChangeSource(
  private val context: Context,
  private val automation: UiAutomation,
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
  private val minimumMeters: Float = DEFAULT_MINIMUM_METERS,
) {
  private var listener: LocationListener? = null
  private var thread: HandlerThread? = null
  @Volatile private var scheduled = false
  @Volatile private var last: Location? = null

  /** Throws [RunnerCommandError] when the device has no GPS provider or refuses the permission. */
  @Synchronized
  fun start(onChange: () -> Unit) {
    if (listener != null) return
    val manager = context.getSystemService(LocationManager::class.java)
      ?: throw RunnerCommandError.capabilityUnavailable("This device has no location service.")
    if (!manager.allProviders.contains(LocationManager.GPS_PROVIDER)) {
      throw RunnerCommandError.capabilityUnavailable("This device has no GPS provider.")
    }
    grantLocationPermissions()
    val worker = HandlerThread("TrailRunnerLocationChanges").apply { start() }
    val handler = Handler(worker.looper)
    fun signal() {
      if (scheduled) return
      scheduled = true
      handler.postDelayed({
        scheduled = false
        onChange()
      }, throttleMilliseconds)
    }
    val registered = object : LocationListener {
      override fun onLocationChanged(location: Location) {
        // The first fix after registering is the base: the host reads the location when it
        // subscribes. The base moves only with a signaled fix, so a slow walk adds up to a move.
        val previous = last
        if (previous == null) {
          last = location
          return
        }
        if (!isMove(previous, location, minimumMeters)) return
        last = location
        signal()
      }

      override fun onProviderEnabled(provider: String) = signal()

      override fun onProviderDisabled(provider: String) = signal()
    }
    last = null
    try {
      manager.requestLocationUpdates(LocationManager.GPS_PROVIDER, UPDATE_MILLISECONDS, 0f, registered, worker.looper)
    } catch (error: SecurityException) {
      worker.quitSafely()
      throw RunnerCommandError.capabilityUnavailable("The location permission was refused.", error)
    } catch (error: IllegalArgumentException) {
      worker.quitSafely()
      throw RunnerCommandError.capabilityUnavailable("The GPS provider is not available.", error)
    }
    listener = registered
    thread = worker
  }

  @Synchronized
  fun stop() {
    val registered = listener ?: return
    listener = null
    context.getSystemService(LocationManager::class.java)?.removeUpdates(registered)
    thread?.quitSafely()
    thread = null
    scheduled = false
    last = null
  }

  private fun grantLocationPermissions() {
    val packageName = context.packageName
    for (permission in LOCATION_PERMISSIONS) {
      try {
        automation.grantRuntimePermission(packageName, permission)
      } catch (error: SecurityException) {
        Log.d(LOG_TAG, "Location permission grant refused; permission=$permission", error)
      }
    }
  }

  companion object {
    private const val LOG_TAG = "TrailRunnerLocation"
    const val DEFAULT_THROTTLE_MILLISECONDS = 100L
    const val DEFAULT_MINIMUM_METERS = 0.5f
    private const val UPDATE_MILLISECONDS = 1_000L

    private val LOCATION_PERMISSIONS = listOf(
      Manifest.permission.ACCESS_FINE_LOCATION,
      Manifest.permission.ACCESS_COARSE_LOCATION,
      Manifest.permission.ACCESS_BACKGROUND_LOCATION,
    )

    /** Whether [current] moved from [previous] by at least [minimumMeters] (altitude ignored). */
    fun isMove(previous: Location, current: Location, minimumMeters: Float): Boolean =
      previous.distanceTo(current) >= minimumMeters
  }
}
