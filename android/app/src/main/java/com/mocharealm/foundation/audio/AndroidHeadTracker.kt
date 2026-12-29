package com.mocharealm.foundation.audio

import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.Handler
import android.os.SystemClock

/**
 * Optional Android 13+ raw head tracker source. Most devices do not expose one to apps.
 * The host must confirm that this sensor belongs to the current headphones, opt the
 * stream out of OS spatialization, and configure SoftwareHeadphones + external input.
 * Use a single source and close it before changing the route or provider.
 */
class AndroidHeadTracker private constructor(
    private val manager: SensorManager,
    private val sensor: Sensor,
) : SensorEventListener, AutoCloseable {
    private val samples = HeadTrackerSamples()
    private var closed = false

    companion object {
        /** Availability is not proof of pairing. Never use the phone IMU as a substitute. */
        fun candidates(manager: SensorManager): List<Sensor> {
            if (Build.VERSION.SDK_INT < 33) return emptyList()
            return try {
                (manager.getSensorList(Sensor.TYPE_HEAD_TRACKER) +
                    manager.getDynamicSensorList(Sensor.TYPE_HEAD_TRACKER)).distinct()
            } catch (_: SecurityException) {
                emptyList()
            }
        }

        /** Null means registration failed. Check HEAD_POSE_CAP_FRESH for actual tracking. */
        fun start(manager: SensorManager, sensor: Sensor, handler: Handler): AndroidHeadTracker? {
            if (Build.VERSION.SDK_INT < 33 || sensor.type != Sensor.TYPE_HEAD_TRACKER) return null
            if (AudioEngine.headPoseCapabilities() and AudioEngine.HEAD_POSE_CAP_SOFTWARE_HEADPHONES == 0) return null
            val tracker = AndroidHeadTracker(manager, sensor)
            return try {
                tracker.takeIf { manager.registerListener(it, sensor, 10_000, 0, handler) }
            } catch (_: SecurityException) {
                null
            }
        }
    }

    // Only sensor/control threads synchronize here. Render reads lock-free native snapshots.
    @Synchronized
    override fun onSensorChanged(event: SensorEvent) {
        if (closed || event.sensor !== sensor || Build.VERSION.SDK_INT < 33) return
        if (event.firstEventAfterDiscontinuity) {
            samples.reset()
            AudioEngine.clearHeadPose()
        }
        val before = SystemClock.elapsedRealtimeNanos()
        val now = AudioEngine.headPoseMonotonicNs()
        val interval = SystemClock.elapsedRealtimeNanos() - before
        if (interval !in 0..2_000_000L) return
        val time = samples.read(event.values, event.timestamp, before + interval / 2, now) ?: return
        AudioEngine.pushHeadPose(time, samples.w, samples.x, samples.y, samples.z)
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    override fun close() {
        synchronized(this) {
            if (closed) return
            closed = true
            AudioEngine.clearHeadPose()
        }
        manager.unregisterListener(this, sensor)
    }
}
