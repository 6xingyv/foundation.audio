package com.mocharealm.foundation.audio

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/** Single-producer transform for Android TYPE_HEAD_TRACKER, not a phone rotation vector. */
internal class HeadTrackerSamples {
    private var first = true
    private var previousNs = -1L
    private var rw = 1f
    private var rx = 0f
    private var ry = 0f
    private var rz = 0f

    var w = 1f
        private set
    var x = 0f
        private set
    var y = 0f
        private set
    var z = 0f
        private set

    fun reset() {
        first = true
        previousNs = -1L
    }

    /** Returns measurement time in the engine epoch, or null for unusable samples. */
    fun read(vector: FloatArray, measurementNs: Long, elapsedNs: Long, engineNs: Long): Long? {
        if (vector.size < 3 || measurementNs <= previousNs || measurementNs < 0 || elapsedNs < 0) return null
        val age = elapsedNs - measurementNs
        if (age !in 0..250_000_000L || engineNs < age) return null
        // Android (right, front, up), reference-to-head Euler vector in radians.
        // Invert and change basis to SOFA (front, left, up), head-to-world.
        val vx = -vector[1]
        val vy = vector[0]
        val vz = -vector[2]
        val angle = sqrt(vx * vx + vy * vy + vz * vz)
        if (!angle.isFinite() || angle > PI.toFloat() + 1e-5f) return null
        val scale = if (angle == 0f) .5f else sin(angle * .5f) / angle
        val qw = cos(angle * .5f)
        val qx = vx * scale
        val qy = vy * scale
        val qz = vz * scale
        if (first) {
            // The sensor reference is arbitrary. Do not expose its uncentered
            // attitude for one block before centering it.
            rw = qw
            rx = -qx
            ry = -qy
            rz = -qz
            first = false
        }
        w = rw * qw - rx * qx - ry * qy - rz * qz
        x = rw * qx + rx * qw + ry * qz - rz * qy
        y = rw * qy - rx * qz + ry * qw + rz * qx
        z = rw * qz + rx * qy - ry * qx + rz * qw
        previousNs = measurementNs
        return engineNs - age
    }
}
