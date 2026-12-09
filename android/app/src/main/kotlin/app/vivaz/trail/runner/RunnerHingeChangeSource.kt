package app.vivaz.trail.runner

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread

/**
 * "The hinge angle changed", from the device's own hinge sensor (`Sensor.TYPE_HINGE_ANGLE`, API 30):
 * the Emulator's Extended Controls, `adb emu`, a posture change or Trail itself. The Emulator's gRPC
 * declares `streamPhysicalModel`/`streamSensor` but does not implement them (Emulator 37.x), and
 * its posture notification does not move with the angle inside one posture: this sensor is the
 * event. A change smaller than [minimumDegrees] is noise; a burst is one signal per
 * [throttleMilliseconds]. The listener runs on its own thread (never the main one).
 */
internal class RunnerHingeChangeSource(
  private val context: Context,
  private val throttleMilliseconds: Long = DEFAULT_THROTTLE_MILLISECONDS,
  private val minimumDegrees: Float = DEFAULT_MINIMUM_DEGREES,
) {
  private var listener: SensorEventListener? = null
  private var thread: HandlerThread? = null
  @Volatile private var scheduled = false
  @Volatile private var lastAngle: Float? = null

  /** Throws [RunnerCommandError] when the device has no hinge sensor (not foldable, or API < 30). */
  @Synchronized
  fun start(onChange: () -> Unit) {
    if (listener != null) return
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
      throw RunnerCommandError.capabilityUnavailable("The hinge sensor needs Android 11 or later.")
    }
    val manager = context.getSystemService(SensorManager::class.java)
      ?: throw RunnerCommandError.capabilityUnavailable("This device has no sensor service.")
    val sensor = manager.getDefaultSensor(Sensor.TYPE_HINGE_ANGLE)
      ?: throw RunnerCommandError.capabilityUnavailable("This device has no hinge sensor.")
    val worker = HandlerThread("TrailRunnerHingeChanges").apply { start() }
    val handler = Handler(worker.looper)
    val registered = object : SensorEventListener {
      override fun onSensorChanged(event: SensorEvent) {
        val angle = event.values.firstOrNull() ?: return
        val last = lastAngle
        if (last == null) {
          lastAngle = angle
          return
        }
        if (!isChange(last, angle, minimumDegrees)) return
        lastAngle = angle
        if (scheduled) return
        scheduled = true
        handler.postDelayed({
          scheduled = false
          onChange()
        }, throttleMilliseconds)
      }

      override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) = Unit
    }
    lastAngle = null
    if (!manager.registerListener(registered, sensor, SensorManager.SENSOR_DELAY_NORMAL, handler)) {
      worker.quitSafely()
      throw RunnerCommandError.capabilityUnavailable("The hinge sensor refused the listener.")
    }
    listener = registered
    thread = worker
  }

  @Synchronized
  fun stop() {
    val registered = listener ?: return
    listener = null
    context.getSystemService(SensorManager::class.java)?.unregisterListener(registered)
    thread?.quitSafely()
    thread = null
    scheduled = false
    lastAngle = null
  }

  companion object {
    const val DEFAULT_THROTTLE_MILLISECONDS = 100L
    const val DEFAULT_MINIMUM_DEGREES = 1f

    /**
     * Whether [angle] moved from [last] by at least [minimumDegrees]. The first reading after
     * registering is the base, never a change: the host reads the fold when it subscribes.
     */
    fun isChange(last: Float, angle: Float, minimumDegrees: Float): Boolean =
      kotlin.math.abs(angle - last) >= minimumDegrees
  }
}
