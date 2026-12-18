package dev.orion.vision

import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import kotlin.concurrent.thread
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

/**
 * The Orion wake word and the microphone of the voice command.
 *
 * Wake word (the microWakeWord line of Orion MR): 16 kHz audio through the
 * micro frontend (MicroFrontend, native) into 10 ms frames of 40 uint8
 * features at the training scale; a ring of the last 150 frames (1.5 s) is
 * scored every 8 frames (80 ms, the hop of the matched evaluation that set
 * the codec thresholds) by the model through ONNX Runtime on one CPU thread.
 * The median of the last three logits is compared with the threshold, as
 * the evaluation did; a fire holds the detector for 19 scores (1.52 s). The model and its
 * codec are read from the Flutter assets under assets/wake
 * (orion_wake_mo.onnx, orion_wake_mo.codec.json; the mean of runs m and o).
 *
 * Command capture: the same AudioRecord keeps running after a wake (or a
 * push to talk) and records the command with a short pre-roll, measures the
 * level every 40 ms for the listening meter, and ends on voice activity
 * (an energy detector over the room's own noise floor, with a hangover), so
 * no audio is lost to a microphone hand-over between the wake word and the
 * command. The PCM goes to Dart, which sends it to speech to text. No audio
 * is ever written to a file here.
 */
class WakeModule(private val context: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var env: OrtEnvironment? = null
    private var session: OrtSession? = null
    private var inputName = "features"
    private var worker: Thread? = null
    @Volatile private var running = false
    @Volatile private var scoring = false
    @Volatile private var paused = false
    private var available = false
    private var loadError: String? = null
    @Volatile var threshold = 6.85
        private set
    private var thresholdLoose = 3.93
    private var thresholdStrict = 6.85
    private var frames = 150
    private val hopFrames = 8
    private var refractoryMs = 1520L
    private var modelName = ""
    private var modelSha = ""
    private var modelShaOk: Boolean? = null
    @Volatile private var lastLogit = Double.NaN
    @Volatile private var scoreMs = 0.0
    @Volatile private var sourceName = "voice_recognition"
    @Volatile private var restartRecord = false
    @Volatile private var recordInfo: Map<String, Any?> = emptyMap()

    // Per-second numbers for the metrics row.
    private var secMaxSmoothed = Double.NEGATIVE_INFINITY
    private var secMaxRaw = Double.NEGATIVE_INFINITY
    private var secEnergy = 0.0
    private var secSamples = 0L
    private var secPeak = 0
    private var secClipped = 0

    private class Capture(
        val startedAt: Long,
        val maxMs: Int,
        val noSpeechMs: Int,
        val hangoverMs: Int,
        val minSpeechMs: Int,
        val gateUntil: Long,
        val reason: String,
    ) {
        val pcm = ByteArrayOutputStream(16000 * 2 * 6)
        var ms = 0
        var speechMs = 0
        var silenceRun = 0
        var onsetRun = 0
        var started = false
        var lastSpeechEndBytes = 0
        var firstSpeechAtMs = -1
    }

    @Volatile private var captureWanted: Map<String, Any?>? = null
    @Volatile private var captureStop: String? = null
    @Volatile private var capture: Capture? = null
    @Volatile var autoCaptureOnWake = false // Dart turns it on when it records commands here
    @Volatile var chimeOnWake = true
    @Volatile private var noiseDb = -60.0
    private val chime = Chime(context)

    init {
        MethodChannel(messenger, "orion/wake").setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(status())
                "start" -> {
                    start(); result.success(status())
                }
                "stop" -> {
                    stop(); result.success(null)
                }
                "pause" -> {
                    val on = call.argument<Boolean>("on") ?: true
                    paused = on
                    result.success(null)
                }
                "setThreshold" -> {
                    threshold = call.argument<Double>("value") ?: threshold
                    result.success(status())
                }
                "setSource" -> {
                    val s = call.argument<String>("source") ?: sourceName
                    if (sourceId(s) == null) {
                        result.error("bad_source", "unknown source $s", null)
                    } else {
                        sourceName = s
                        restartRecord = true
                        result.success(status())
                    }
                }
                "configure" -> {
                    call.argument<Boolean>("autoCaptureOnWake")?.let { autoCaptureOnWake = it }
                    call.argument<Boolean>("chimeOnWake")?.let { chimeOnWake = it }
                    result.success(status())
                }
                "capture" -> {
                    // Push to talk, or Dart asking after a wake (a no-op when
                    // the wake already started one).
                    paused = false
                    captureWanted = mapOf(
                        "preRollMs" to (call.argument<Int>("preRollMs") ?: 0),
                        "chime" to (call.argument<Boolean>("chime") ?: true),
                        "maxMs" to (call.argument<Int>("maxMs") ?: 12000),
                        "noSpeechMs" to (call.argument<Int>("noSpeechMs") ?: 6000),
                        "hangoverMs" to (call.argument<Int>("hangoverMs") ?: 700),
                        "minSpeechMs" to (call.argument<Int>("minSpeechMs") ?: 200),
                        "reason" to (call.argument<String>("reason") ?: "ptt"),
                    )
                    val ok = ensureLoop()
                    result.success(mapOf("ok" to ok, "error" to loadError))
                }
                "captureStop" -> {
                    if (capture != null || captureWanted != null) captureStop = call.argument<String>("reason") ?: "stop"
                    result.success(null)
                }
                "chime" -> {
                    chime.play(call.argument<String>("kind") ?: "wake")
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "orion/wake/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
        thread(name = "orion-wake-load") { load() }
    }

    private fun emit(m: Map<String, Any?>) {
        main.post { sink?.success(m) }
    }

    private fun micGranted(): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun status(): Map<String, Any?> = mapOf(
        "available" to available, "running" to running, "scoring" to scoring, "paused" to paused, "error" to loadError,
        "threshold" to threshold, "thresholdStrict" to thresholdStrict, "thresholdLoose" to thresholdLoose,
        "frames" to frames, "hopFrames" to hopFrames, "smoothing" to "median of 3",
        "model" to modelName, "modelSha256" to modelSha, "modelShaOk" to modelShaOk,
        "lastLogit" to lastLogit, "scoreMs" to scoreMs,
        "frontend" to MicroFrontend.available, "quantiser" to "rint(raw*25/64), the training scale",
        "mic" to micGranted(), "source" to sourceName, "record" to recordInfo.mapValues { it.value?.toString() },
    )

    private fun asset(name: String): ByteArray? = try {
        context.assets.open("flutter_assets/assets/wake/$name").use { it.readBytes() }
    } catch (e: Exception) {
        null
    }

    private fun load() {
        try {
            if (!MicroFrontend.available) {
                loadError = "frontend library missing"
                return
            }
            val codecBytes = asset("orion_wake_mo.codec.json")
            val codec = if (codecBytes != null) JSONObject(String(codecBytes)) else JSONObject()
            modelName = codec.optString("model", "orion_wake_mo.onnx")
            val modelBytes = asset(modelName)
            if (modelBytes == null) {
                loadError = "model slot empty: $modelName"
                return
            }
            modelSha = MessageDigest.getInstance("SHA-256").digest(modelBytes).joinToString("") { "%02x".format(it) }
            val want = codec.optString("onnx_sha256", "")
            modelShaOk = if (want.isEmpty()) null else want == modelSha
            val input = codec.optJSONObject("input")
            if (input != null) {
                inputName = input.optString("name", inputName)
                frames = input.optInt("frames_trained", frames)
            }
            val th = codec.optJSONObject("thresholds")
            if (th != null) {
                thresholdStrict = th.optDouble("fa_0.1_per_h", thresholdStrict)
                thresholdLoose = th.optDouble("fa_1_per_h", thresholdLoose)
            }
            // The codec's 0.1 false wakes an hour was set on median-of-3 scores
            // at an 8 frame hop over 150.3 h, which is what this loop computes.
            threshold = thresholdStrict
            val e = OrtEnvironment.getEnvironment()
            env = e
            val opts = OrtSession.SessionOptions().apply {
                setIntraOpNumThreads(1)
                setInterOpNumThreads(1)
            }
            session = e.createSession(modelBytes, opts)
            available = true
            emit(mapOf("event" to "ready", "threshold" to threshold, "model" to modelName))
        } catch (t: Throwable) {
            loadError = t.message ?: t.toString()
        }
    }

    private fun start() {
        scoring = true
        ensureLoop()
    }

    /** Starts the audio loop if it is not running. False when the microphone is refused. */
    private fun ensureLoop(): Boolean {
        if (!micGranted()) {
            loadError = "microphone permission missing"
            emit(mapOf("event" to "error", "error" to loadError))
            return false
        }
        if (running) return true
        worker?.join(500)
        running = true
        worker = thread(name = "orion-wake") { run() }
        return true
    }

    private fun stop() {
        scoring = false
        if (capture == null && captureWanted == null) {
            running = false
            worker?.join(700)
            worker = null
        }
    }

    private fun sourceId(name: String): Int? = when (name) {
        "voice_recognition" -> MediaRecorder.AudioSource.VOICE_RECOGNITION
        "mic" -> MediaRecorder.AudioSource.MIC
        "unprocessed" -> MediaRecorder.AudioSource.UNPROCESSED
        "voice_communication" -> MediaRecorder.AudioSource.VOICE_COMMUNICATION
        "camcorder" -> MediaRecorder.AudioSource.CAMCORDER
        else -> null
    }

    private fun openRecord(rate: Int): AudioRecord? {
        val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val src = sourceId(sourceName) ?: MediaRecorder.AudioSource.VOICE_RECOGNITION
        val record = try {
            AudioRecord(src, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, rate))
        } catch (e: SecurityException) {
            loadError = "microphone refused"
            return null
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            loadError = "AudioRecord not initialised"
            record.release()
            return null
        }
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val info = linkedMapOf<String, Any?>(
            "source" to sourceName,
            "sampleRate" to record.sampleRate,
            "channels" to record.channelCount,
            "minBufferBytes" to minBuf,
            "agcAvailable" to AutomaticGainControl.isAvailable(),
            "nsAvailable" to NoiseSuppressor.isAvailable(),
            "unprocessedSupported" to am.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED),
        )
        try {
            AutomaticGainControl.create(record.audioSessionId)?.let { info["agcEnabled"] = it.enabled; it.release() }
            NoiseSuppressor.create(record.audioSessionId)?.let { info["nsEnabled"] = it.enabled; it.release() }
        } catch (_: Throwable) {}
        recordInfo = info
        return record
    }

    private fun describeRouting(record: AudioRecord) {
        val info = LinkedHashMap(recordInfo)
        try {
            record.routedDevice?.let { info["device"] = "${it.productName} type ${it.type} id ${it.id}" }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                record.activeRecordingConfiguration?.let { info["clientSilenced"] = it.isClientSilenced }
            }
        } catch (_: Throwable) {}
        recordInfo = info
    }

    private fun run() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        val rate = 16000
        var record = openRecord(rate)
        if (record == null) {
            running = false
            emit(mapOf("event" to "error", "error" to loadError))
            return
        }
        val frontend = MicroFrontend()
        if (!frontend.ok) {
            loadError = "frontend did not start"
            running = false
            record.release()
            return
        }
        record.startRecording()
        val first = record
        main.postDelayed({ describeRouting(first) }, 300)
        emit(mapOf("event" to "listening"))
        // 40 ms per read (4 frames): the level meter's rate; the model runs
        // every second read, at the 8 frame hop of the evaluation.
        val chunk = ShortArray(MicroFrontend.STEP_SAMPLES * 4)
        val chunkBytes = ByteArray(chunk.size * 2)
        val chunkMs = 40
        val ring = ByteArray(frames * MicroFrontend.CHANNELS)
        var filled = 0 // frames in the ring
        var sinceScore = 0 // frames since the last score
        val recent = DoubleArray(3)
        var recentN = 0
        var lastFireAt = 0L
        var lastReport = System.currentTimeMillis()
        // Pre-roll for the command: the last 600 ms of audio.
        val preRoll = Array(15) { ByteArray(chunkBytes.size) }
        var preRollHead = 0
        var preRollCount = 0
        try {
            while (running) {
                if (restartRecord) {
                    restartRecord = false
                    record?.stop()
                    record?.release()
                    record = openRecord(rate)
                    if (record == null) break
                    record.startRecording()
                    val r = record
                    main.postDelayed({ describeRouting(r) }, 300)
                    frontend.reset(); filled = 0; recentN = 0; sinceScore = 0
                }
                val rec = record ?: break
                var got = 0
                while (got < chunk.size && running) {
                    val n = rec.read(chunk, got, chunk.size - got)
                    if (n <= 0) break
                    got += n
                }
                if (got < chunk.size) continue
                val now = System.currentTimeMillis()
                ByteBuffer.wrap(chunkBytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(chunk)

                var energy = 0.0
                var peak = 0
                var clipped = 0
                for (s in chunk) {
                    val v = s.toInt()
                    energy += (v * v).toDouble()
                    val a = if (v < 0) -v else v
                    if (a > peak) peak = a
                    if (a >= 32767) clipped++
                }
                val db = 20 * log10(max(sqrt(energy / chunk.size), 1.0) / 32768.0)
                secEnergy += energy; secSamples += chunk.size
                if (peak > secPeak) secPeak = peak
                secClipped += clipped

                captureWanted?.let { w ->
                    captureWanted = null
                    val c = capture
                    if (c == null || now - c.startedAt > 1500) {
                        val gate = if (w["chime"] as Boolean) now + chime.play("wake") + 80 else 0L
                        capture = newCapture(w, now, gate, preRoll, preRollHead, preRollCount, chunkBytes.size)
                    }
                }
                val cap = capture
                if (cap != null) {
                    cap.pcm.write(chunkBytes)
                    cap.ms += chunkMs
                    val open = now >= cap.gateUntil
                    val speech = open && db > max(noiseDb + 10.0, -55.0)
                    if (open) {
                        if (speech) {
                            cap.onsetRun += chunkMs
                            cap.silenceRun = 0
                            if (cap.onsetRun >= 80 && !cap.started) {
                                cap.started = true
                                cap.firstSpeechAtMs = cap.ms
                            }
                            if (cap.started) {
                                cap.speechMs += chunkMs
                                cap.lastSpeechEndBytes = cap.pcm.size()
                            }
                        } else {
                            cap.onsetRun = 0
                            cap.silenceRun += chunkMs
                        }
                    }
                    emit(mapOf("event" to "level", "db" to db, "speech" to (speech && cap.started), "noiseDb" to noiseDb))
                    val stopReason = captureStop
                    val end = when {
                        stopReason != null -> stopReason
                        cap.started && cap.speechMs >= cap.minSpeechMs && cap.silenceRun >= endHangoverMs(cap.speechMs, cap.hangoverMs) -> "endpoint"
                        !cap.started && cap.ms >= cap.noSpeechMs -> "nothing_heard"
                        cap.ms >= cap.maxMs -> "max_length"
                        else -> null
                    }
                    if (end != null) {
                        captureStop = null
                        capture = null
                        finishCapture(cap, end)
                        // The detector starts clean after the command.
                        frontend.reset(); filled = 0; recentN = 0; sinceScore = 0
                        lastFireAt = now
                    }
                } else {
                    captureStop = null
                    // The room's noise floor, from audio that is not a command.
                    noiseDb = if (db < noiseDb) 0.7 * noiseDb + 0.3 * db else 0.995 * noiseDb + 0.005 * db
                }
                System.arraycopy(chunkBytes, 0, preRoll[preRollHead], 0, chunkBytes.size)
                preRollHead = (preRollHead + 1) % preRoll.size
                if (preRollCount < preRoll.size) preRollCount++

                if (paused && capture == null) {
                    // Orion is speaking: hand the microphone back until it ends.
                    rec.stop()
                    frontend.reset()
                    filled = 0; recentN = 0; sinceScore = 0
                    while (paused && running && captureWanted == null) Thread.sleep(30)
                    if (!running) break
                    rec.startRecording()
                    continue
                }
                if (!scoring && capture == null && captureWanted == null) {
                    running = false // nothing wants the microphone any more
                    break
                }

                if (cap == null && session != null) {
                    val newFrames = frontend.process(chunk, chunk.size)
                    val n = newFrames.size / MicroFrontend.CHANNELS
                    if (n > 0) {
                        val bytes = n * MicroFrontend.CHANNELS
                        if (bytes >= ring.size) {
                            System.arraycopy(newFrames, newFrames.size - ring.size, ring, 0, ring.size)
                            filled = frames
                        } else {
                            System.arraycopy(ring, bytes, ring, 0, ring.size - bytes)
                            System.arraycopy(newFrames, 0, ring, ring.size - bytes, bytes)
                            filled = minOf(frames, filled + n)
                        }
                        sinceScore += n
                    }
                    if (filled >= frames && sinceScore >= hopFrames && scoring) {
                        sinceScore = 0
                        val t0 = System.nanoTime()
                        val logit = score(ring)
                        if (logit != null) {
                            scoreMs = (System.nanoTime() - t0) / 1e6
                            lastLogit = logit
                            recent[recentN % 3] = logit
                            recentN++
                            val smoothed = if (recentN >= 3) median3(recent[0], recent[1], recent[2]) else Double.NEGATIVE_INFINITY
                            if (logit > secMaxRaw) secMaxRaw = logit
                            if (smoothed > secMaxSmoothed) secMaxSmoothed = smoothed
                            if (scoring && smoothed >= threshold && now - lastFireAt > refractoryMs) {
                                lastFireAt = now
                                emit(mapOf("event" to "wake", "score" to smoothed, "raw" to logit, "t" to now, "threshold" to threshold))
                                if (autoCaptureOnWake) {
                                    val gate = if (chimeOnWake) now + chime.play("wake") + 80 else 0L
                                    capture = newCapture(
                                        mapOf("preRollMs" to 160, "maxMs" to 10000, "noSpeechMs" to 6000, "hangoverMs" to 700, "minSpeechMs" to 200, "reason" to "wake"),
                                        now, gate, preRoll, preRollHead, preRollCount, chunkBytes.size,
                                    )
                                } else if (chimeOnWake) {
                                    chime.play("wake")
                                }
                            }
                        }
                    }
                }
                if (now - lastReport >= 1000) {
                    lastReport = now
                    val meanDb = if (secSamples > 0) 20 * log10(max(sqrt(secEnergy / secSamples), 1.0) / 32768.0) else -96.0
                    val peakDb = 20 * log10(max(secPeak, 1).toDouble() / 32768.0)
                    emit(
                        mapOf(
                            "event" to "score", "score" to lastLogit, "scoreMs" to scoreMs,
                            "maxSmoothed" to if (secMaxSmoothed.isInfinite()) null else secMaxSmoothed,
                            "maxRaw" to if (secMaxRaw.isInfinite()) null else secMaxRaw,
                            "micDb" to meanDb, "micPeakDb" to peakDb, "clipped" to secClipped, "noiseDb" to noiseDb,
                        ),
                    )
                    secMaxSmoothed = Double.NEGATIVE_INFINITY; secMaxRaw = Double.NEGATIVE_INFINITY
                    secEnergy = 0.0; secSamples = 0; secPeak = 0; secClipped = 0
                }
            }
        } catch (t: Throwable) {
            loadError = t.message
        } finally {
            capture?.let { finishCapture(it, "stopped") }
            capture = null
            try {
                record?.stop()
            } catch (_: Exception) {}
            record?.release()
            frontend.close()
            running = false
        }
    }

    private fun median3(a: Double, b: Double, c: Double): Double = max(minOf(a, b), minOf(max(a, b), c))

    private fun newCapture(
        w: Map<String, Any?>, now: Long, gate: Long,
        preRoll: Array<ByteArray>, head: Int, count: Int, chunkBytes: Int,
    ): Capture {
        val c = Capture(
            startedAt = now,
            maxMs = w["maxMs"] as Int,
            noSpeechMs = w["noSpeechMs"] as Int,
            hangoverMs = w["hangoverMs"] as Int,
            minSpeechMs = w["minSpeechMs"] as Int,
            gateUntil = gate,
            reason = w["reason"] as String,
        )
        val chunks = minOf(count, ((w["preRollMs"] as Int) + 39) / 40)
        for (i in chunks downTo 1) {
            val idx = ((head - i) % preRoll.size + preRoll.size) % preRoll.size
            c.pcm.write(preRoll[idx], 0, chunkBytes)
            c.ms += 40
        }
        emit(mapOf("event" to "captureStart", "reason" to c.reason, "noiseDb" to noiseDb, "t" to now))
        return c
    }

    private fun finishCapture(c: Capture, end: String) {
        val all = c.pcm.toByteArray()
        // Keep 300 ms after the last speech; the rest of the hangover is silence.
        val keep = if (c.started) minOf(all.size, c.lastSpeechEndBytes + 16000 * 2 * 3 / 10) else all.size
        val pcm = all.copyOf(keep - keep % 2)
        emit(
            mapOf(
                "event" to "captured", "reason" to end, "pcm" to pcm, "sampleRate" to 16000,
                "ms" to c.ms, "speechMs" to c.speechMs, "firstSpeechMs" to c.firstSpeechAtMs, "trigger" to c.reason,
            ),
        )
    }

    private fun score(ring: ByteArray): Double? {
        val e = env ?: return null
        val s = session ?: return null
        val buf = ByteBuffer.allocateDirect(ring.size)
        buf.put(ring)
        buf.rewind()
        val tensor = OnnxTensor.createTensor(e, buf, longArrayOf(1, frames.toLong(), MicroFrontend.CHANNELS.toLong()), OnnxJavaType.UINT8)
        val name = if (s.inputNames.contains(inputName)) inputName else s.inputNames.first()
        val out = s.run(mapOf(name to tensor))
        val v = flatten(out[0].value)
        tensor.close()
        out.close()
        return if (v.isEmpty()) null else v[0].toDouble()
    }

    private fun flatten(v: Any?): FloatArray {
        val out = ArrayList<Float>()
        fun walk(x: Any?) {
            when (x) {
                is FloatArray -> for (f in x) out.add(f)
                is Array<*> -> for (y in x) walk(y)
                is Float -> out.add(x)
            }
        }
        walk(v)
        return out.toFloatArray()
    }

    fun dispose() {
        scoring = false
        running = false
        worker?.join(700)
        worker = null
        session?.close()
        chime.release()
    }

    companion object {
        private const val TAG = "OrionWake"
    }

    /**
     * The silence that ends a command: a short command (under 1.5 s of
     * speech, "open YouTube", "stop recording") ends after 550 ms, a longer
     * one after the full hangover (700 ms), so a pause inside a sentence is
     * not taken for its end. His phone, 2026-11-16 to 18: speech p50 1.24 s.
     */
    private fun endHangoverMs(speechMs: Int, hangoverMs: Int): Int =
        if (speechMs < 1500) minOf(hangoverMs, 550) else hangoverMs
}
