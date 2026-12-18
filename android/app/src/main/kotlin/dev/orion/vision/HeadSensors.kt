package dev.orion.vision

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.HandlerThread
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel

/**
 * Head pose from the game rotation vector (gyroscope and accelerometer, no
 * magnetometer, so the yaw never jumps with the compass). Each sample goes
 * to Dart as the rotation matrix of the device in the world frame, with the
 * sensor timestamp. Dart turns it into yaw, pitch and roll for the headset.
 */
class HeadSensors(context: Context, messenger: BinaryMessenger) : SensorEventListener {
    private val manager = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val sensor: Sensor? = manager.getDefaultSensor(Sensor.TYPE_GAME_ROTATION_VECTOR)
        ?: manager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    // Gravity-free acceleration and the gyroscope, for the still / moving
    // decision (Dart: StillDetector): each an RMS over the last half second,
    // sent with the rotation samples. Missing sensors send nothing (Dart then
    // reads the motion as unknown and trusts ARCore's translation).
    private val linear: Sensor? = manager.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)
    private val gyro: Sensor? = manager.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
    private val accRms = RmsWindow(500_000_000L)
    private val gyroRms = RmsWindow(500_000_000L)
    private val thread = HandlerThread("orion-head").apply { start() }
    private val handler = Handler(thread.looper)
    private val main = Handler(context.mainLooper)
    private var sink: EventChannel.EventSink? = null
    private var listening = false
    private val matrix = FloatArray(9)
    private var lastSentNs = 0L

    init {
        EventChannel(messenger, "orion/head").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sink = events
                resume()
            }

            override fun onCancel(arguments: Any?) {
                sink = null
                pause()
            }
        })
    }

    fun resume() {
        if (listening || sink == null || sensor == null) return
        // 5 ms period: 200 Hz where the hardware allows, with no batching.
        manager.registerListener(this, sensor, 5000, 0, handler)
        linear?.let { manager.registerListener(this, it, 10000, 0, handler) }
        gyro?.let { manager.registerListener(this, it, 10000, 0, handler) }
        listening = true
    }

    fun pause() {
        if (!listening) return
        manager.unregisterListener(this)
        listening = false
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_LINEAR_ACCELERATION -> {
                accRms.add(event.timestamp, event.values)
                return
            }
            Sensor.TYPE_GYROSCOPE -> {
                gyroRms.add(event.timestamp, event.values)
                return
            }
        }
        // Every sample for the native compositor's late warp (GyroHistory).
        GyroHistory.add(event.timestamp, event.values)
        // Dart draws at the display rate; 120 Hz of samples is plenty and
        // keeps the channel quiet.
        if (event.timestamp - lastSentNs < 8_000_000L) return
        lastSentNs = event.timestamp
        SensorManager.getRotationMatrixFromVector(matrix, event.values)
        val m = DoubleArray(9) { matrix[it].toDouble() }
        val payload = if (accRms.ready(event.timestamp) && gyroRms.ready(event.timestamp)) {
            mapOf("m" to m, "t" to event.timestamp, "acc" to accRms.rms(), "gyr" to gyroRms.rms())
        } else {
            mapOf("m" to m, "t" to event.timestamp)
        }
        main.post { sink?.success(payload) }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}

/**
 * The RMS of a 3-axis signal's magnitude over the last [spanNs], from a ring
 * of squared magnitudes. Used on the sensor thread only.
 */
class RmsWindow(private val spanNs: Long) {
    private val times = LongArray(256)
    private val squares = DoubleArray(256)
    private var head = 0
    private var size = 0
    private var sum = 0.0

    fun add(tNs: Long, v: FloatArray) {
        val sq = v[0].toDouble() * v[0] + v[1].toDouble() * v[1] + v[2].toDouble() * v[2]
        if (size == times.size) drop()
        val i = (head + size) % times.size
        times[i] = tNs
        squares[i] = sq
        size++
        sum += sq
        while (size > 0 && tNs - times[head] > spanNs) drop()
    }

    private fun drop() {
        sum -= squares[head]
        head = (head + 1) % times.size
        size--
    }

    /** Samples within the span of [nowNs] (a sensor that stopped is not ready). */
    fun ready(nowNs: Long): Boolean = size >= 5 && nowNs - times[(head + size - 1) % times.size] < spanNs

    fun rms(): Double = if (size == 0) 0.0 else kotlin.math.sqrt(kotlin.math.max(0.0, sum) / size)
}
