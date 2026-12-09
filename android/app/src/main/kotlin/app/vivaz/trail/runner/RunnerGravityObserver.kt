package app.vivaz.trail.runner

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.HandlerThread
import kotlin.math.abs

/**
 * How the device is held, read from the guest's accelerometer: the same sensor the system turns
 * the interface by. On the emulator the host sets it (`adb emu sensor set acceleration`), so a
 * turn made by Trail, by Android Studio or by anything else reads the same.
 */
internal class RunnerGravityObserver(context: Context) : SensorEventListener {
  private val sensorManager = context.getSystemService(SensorManager::class.java)
  private val thread = HandlerThread("trail-runner-gravity").apply { start() }

  @Volatile private var latest: FloatArray? = null

  private val tracker = HeldOrientationTracker()

  /**
   * Called on the sensor thread when [heldOrientation] changes: the device was turned, by hand or
   * otherwise, even when the interface did not turn with it (an app that keeps portrait).
   */
  @Volatile var onHeldChange: (() -> Unit)? = null

  init {
    val accelerometer = sensorManager?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    if (accelerometer != null) {
      sensorManager.registerListener(
        this,
        accelerometer,
        SensorManager.SENSOR_DELAY_UI,
        Handler(thread.looper),
      )
    }
  }

  /** The held orientation, or null before the first reading (or without an accelerometer). */
  fun physicalOrientation(): String? = latest?.let { classifyGravity(it[0], it[1], it[2]) }

  /**
   * How the device is held for the screen: the last upright or landscape orientation; lying flat
   * keeps the one before (as the system keeps the interface). Flat since the first reading: flat.
   */
  fun heldOrientation(): String? = tracker.held ?: physicalOrientation()

  override fun onSensorChanged(event: SensorEvent) {
    val values = event.values.copyOf(3)
    latest = values
    if (tracker.observe(classifyGravity(values[0], values[1], values[2]), event.timestamp)) {
      onHeldChange?.invoke()
    }
  }

  override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}

/**
 * Classifies an accelerometer reading (m/s², the device's axes: x right, y up, z out of the
 * screen) by its dominant axis. Upright portrait reads +y; turned so its top points left, +x.
 * Names follow `DevicePhysicalOrientation`: landscapeLeft is the top turned left.
 */
internal fun classifyGravity(x: Float, y: Float, z: Float): String {
  val ax = abs(x)
  val ay = abs(y)
  val az = abs(z)
  return when {
    az > ax && az > ay -> if (z > 0) "faceUp" else "faceDown"
    ay >= ax -> if (y > 0) "portrait" else "portraitUpsideDown"
    else -> if (x > 0) "landscapeLeft" else "landscapeRight"
  }
}

/**
 * The last upright or landscape orientation that held [holdNanoseconds]: a reading near 45 degrees
 * flickers between two, and lying flat keeps the one before.
 */
internal class HeldOrientationTracker(private val holdNanoseconds: Long = 250_000_000L) {
  @Volatile var held: String? = null
    private set
  private var candidate: String? = null
  private var candidateSince = 0L

  /** Feeds one classified reading; true when [held] changed from a known orientation (a turn). */
  fun observe(reading: String, timestampNanoseconds: Long): Boolean {
    if (reading == "faceUp" || reading == "faceDown") {
      candidate = null
      return false
    }
    if (reading != candidate) {
      candidate = reading
      candidateSince = timestampNanoseconds
    }
    if (reading == held || timestampNanoseconds - candidateSince < holdNanoseconds) return false
    val first = held == null
    held = reading
    return !first
  }
}
