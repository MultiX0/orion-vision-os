package dev.orion.vision

import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.Rect
import android.hardware.camera2.CameraCharacteristics
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Size
import androidx.camera.camera2.interop.Camera2CameraInfo
import androidx.camera.camera2.interop.ExperimentalCamera2Interop
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageProxy
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

/**
 * The passthrough camera. Two ways to run it:
 *
 * - ARCore ([ArCamera], the default when ARCore is installed): the 6DoF
 *   pose, the passthrough texture and the hands' image from the same
 *   frames. Dart lists the configs (`arConfigs`), picks one and starts it.
 * - CameraX (the fallback, and `spatial:set arcore=off`): the back camera
 *   with two outputs, the preview into a Flutter texture (drawn in both
 *   eyes by Dart) and an RGBA analysis stream that feeds the hand tracker
 *   and gives the assistant its camera frames; the head pose is rotation
 *   only.
 *
 * If ARCore fails after starting, the module falls back to CameraX by
 * itself and tells Dart with a `fallback` status event.
 */
class CameraModule(
    private val activity: FlutterActivity,
    private val textures: TextureRegistry,
    messenger: BinaryMessenger,
) {
    private val main = Handler(Looper.getMainLooper())
    private val analysisExecutor = Executors.newSingleThreadExecutor()
    private var producer: TextureRegistry.SurfaceProducer? = null
    private var provider: ProcessCameraProvider? = null
    private var preview: Preview? = null
    private var analysis: ImageAnalysis? = null
    private var hands: HandsModule? = null
    private var statusSink: EventChannel.EventSink? = null

    // The newest analysis frame, kept for the assistant's camera look.
    private val frameLock = Any()
    private var latestFrame: Bitmap? = null
    private var latestFrameAt = 0L
    private var previewSize = Size(0, 0)
    private var frames = 0L
    private var lastFpsAt = 0L
    private var fps = 0.0

    // The lens as the camera reports it, read once per bind, and the
    // intrinsics of the upright analysis image derived from it.
    private var lens: LensFacts? = null
    @Volatile private var intrinsics: Map<String, Any?>? = null
    private var intrinsicsKey = ""

    private var ar: ArCamera? = null
    private var arOn = false

    /** ArCamera.captureTime's clock choice (`spatial:set camClock`). */
    private var camClock = "auto"

    /**
     * The native compositor's passthrough window provider (null: Flutter's
     * texture). Kept here so a restarted ARCore session draws there too.
     */
    var nativeTarget: ((Int, Int) -> android.view.Surface?)? = null
        set(v) {
            field = v
            if (arOn) ar?.setNativeTarget(v)
        }

    /** ARCore runs (its passthrough can go to the native compositor). */
    val arRunning: Boolean get() = arOn && ar?.isRunning == true

    init {
        MethodChannel(messenger, "orion/camera").setMethodCallHandler { call, result ->
            when (call.method) {
                "arConfigs" -> result.success(arCamera().listConfigs())
                "cameras" -> result.success(CameraReport.of(activity))
                "start" -> {
                    val useAr = call.argument<Boolean>("arcore") ?: false
                    PassthroughRenderer.swapAsync = call.argument<Boolean>("swapAsync") ?: true
                    if (useAr) {
                        startAr(
                            call.argument<Int>("config") ?: 0,
                            call.argument<Boolean>("autoFocus") ?: true,
                            call.argument<Int>("outWidth") ?: 0,
                            result,
                        )
                    } else {
                        start(result)
                    }
                }
                "stop" -> {
                    stop(); result.success(null)
                }
                "outputWidth" -> {
                    if (arOn) ar?.setOutputWidth(call.argument<Int>("px") ?: 0)
                    result.success(null)
                }
                "frame" -> {
                    val maxSide = call.argument<Int>("maxSide") ?: 1024
                    val quality = call.argument<Int>("quality") ?: 80
                    analysisExecutor.execute {
                        val bytes = if (arOn) ar?.encodeLatest(maxSide, quality) else encodeLatest(maxSide, quality)
                        main.post { result.success(bytes) }
                    }
                }
                "stats" -> result.success(
                    if (arOn) ar?.stats() else mapOf("mode" to "camerax", "fps" to fps, "frames" to frames, "width" to previewSize.width, "height" to previewSize.height),
                )
                "intrinsics" -> result.success(if (arOn) ar?.intrinsics else intrinsics)
                "camClock" -> {
                    // auto, android or arcore (ArCamera.captureTime).
                    camClock = call.argument<String>("mode") ?: "auto"
                    ar?.camClock = camClock
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "orion/spatial").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                spatialSink = events
                ar?.poseSink = events
            }

            override fun onCancel(arguments: Any?) {
                spatialSink = null
                ar?.poseSink = null
            }
        })
        EventChannel(messenger, "orion/camera/status").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                statusSink = events
            }

            override fun onCancel(arguments: Any?) {
                statusSink = null
            }
        })
        hands = HandsModule(activity, messenger)
    }

    private var spatialSink: EventChannel.EventSink? = null

    private fun arCamera(): ArCamera = ar ?: ArCamera(
        activity,
        textures,
        hands,
        status = { statusSink?.success(it) },
        onFailure = { reason -> main.post { fallBack(reason) } },
    ).also {
        it.poseSink = spatialSink
        ar = it
    }

    private fun startAr(index: Int, autoFocus: Boolean, outWidth: Int, result: MethodChannel.Result) {
        stopCameraX()
        arCamera().start(index, autoFocus, outWidth) { info, error ->
            if (info != null) {
                arOn = true
                ar?.camClock = camClock
                nativeTarget?.let { ar?.setNativeTarget(it) }
                result.success(info)
            } else {
                ar?.stop()
                arOn = false
                start(result, fallbackReason = "arcore did not start: $error")
            }
        }
    }

    /** ARCore failed while running: CameraX takes over and Dart is told. */
    private fun fallBack(reason: String) {
        if (!arOn) return
        ar?.stop()
        arOn = false
        startCameraX { info ->
            statusSink?.success(mapOf("event" to "fallback", "reason" to reason) + info)
        }
    }

    /** The activity paused or resumed (ARCore must let the camera go). */
    fun onPause() {
        if (arOn) ar?.pause()
    }

    fun onResume() {
        if (arOn) ar?.resume()
    }

    private fun start(result: MethodChannel.Result, fallbackReason: String? = null) {
        if (arOn) {
            ar?.stop()
            arOn = false
        }
        startCameraX(onError = { e -> result.error("camera", e, null) }) { info ->
            result.success(if (fallbackReason == null) info else info + mapOf("fallback" to fallbackReason))
        }
    }

    private fun startCameraX(onError: (String?) -> Unit = {}, done: (Map<String, Any?>) -> Unit) {
        if (producer != null) {
            done(describe())
            return
        }
        val p = textures.createSurfaceProducer()
        producer = p
        val future = ProcessCameraProvider.getInstance(activity)
        future.addListener({
            try {
                val cp = future.get()
                provider = cp
                bind(cp)
                done(describe())
            } catch (e: Exception) {
                onError(e.message)
            }
        }, ContextCompat.getMainExecutor(activity))
    }

    private fun describe(): Map<String, Any?> = mapOf(
        "mode" to "camerax",
        "textureId" to producer?.id(),
        "width" to previewSize.width,
        "height" to previewSize.height,
    )

    private fun bind(cp: ProcessCameraProvider) {
        val p = producer ?: return
        val display = activity.display ?: return
        val rotation = display.rotation

        val previewSelector = ResolutionSelector.Builder()
            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY)
            .setResolutionStrategy(
                // The sharpest 16:9 stream up to 1920 x 1080 (I asked
                // for a sharper passthrough; 1280 x 720 before 2026-11-16).
                ResolutionStrategy(Size(1920, 1080), ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER),
            )
            .build()
        val preview = Preview.Builder()
            .setResolutionSelector(previewSelector)
            .setTargetRotation(rotation)
            .build()
        preview.setSurfaceProvider(ContextCompat.getMainExecutor(activity)) { request: SurfaceRequest ->
            previewSize = request.resolution
            p.setSize(request.resolution.width, request.resolution.height)
            val surface = p.surface
            request.provideSurface(surface, ContextCompat.getMainExecutor(activity)) { }
            statusSink?.success(mapOf("event" to "preview", "width" to request.resolution.width, "height" to request.resolution.height))
            // Flutter can recreate the surface after a pause; the camera then needs the new one.
            p.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    main.post { provider?.let { rebind(it) } }
                }

                override fun onSurfaceCleanup() = Unit
            })
        }

        val analysisSelector = ResolutionSelector.Builder()
            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY)
            .setResolutionStrategy(
                ResolutionStrategy(Size(640, 360), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
            )
            .build()
        val analysis = ImageAnalysis.Builder()
            .setResolutionSelector(analysisSelector)
            .setTargetRotation(rotation)
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
            .build()
        analysis.setAnalyzer(analysisExecutor) { image ->
            val arrivedNs = SystemClock.elapsedRealtimeNanos()
            try {
                updateIntrinsics(image)
                frames++
                val now0 = System.nanoTime()
                if (lastFpsAt == 0L) lastFpsAt = now0
                if (now0 - lastFpsAt > 1_000_000_000L) {
                    fps = frames * 1e9 / (now0 - lastFpsAt)
                    frames = 0
                    lastFpsAt = now0
                }
                // The bitmap is only made when the hands take this frame, or
                // when the kept frame for the assistant is older than 300 ms:
                // a frame the hands drop costs nothing.
                val wanted = hands?.wantsFrame() == true
                if (!wanted && now0 - latestFrameAt < 300_000_000L) return@setAnalyzer
                latestFrameAt = now0
                val bitmap = Bitmap.createBitmap(image.width, image.height, Bitmap.Config.ARGB_8888)
                val plane = image.planes[0]
                val buffer = plane.buffer
                if (plane.rowStride == image.width * 4) {
                    bitmap.copyPixelsFromBuffer(buffer)
                } else {
                    // The row stride can exceed the width; copy row by row.
                    val row = ByteArray(image.width * 4)
                    val pixels = IntArray(image.width * image.height)
                    for (y in 0 until image.height) {
                        buffer.position(y * plane.rowStride)
                        buffer.get(row, 0, row.size)
                        for (x in 0 until image.width) {
                            val i = x * 4
                            val r = row[i].toInt() and 0xff
                            val g = row[i + 1].toInt() and 0xff
                            val b = row[i + 2].toInt() and 0xff
                            val a = row[i + 3].toInt() and 0xff
                            pixels[y * image.width + x] = (a shl 24) or (r shl 16) or (g shl 8) or b
                        }
                    }
                    bitmap.setPixels(pixels, 0, image.width, 0, 0, image.width, image.height)
                }
                val degrees = image.imageInfo.rotationDegrees
                val upright = if (degrees != 0) {
                    val m = Matrix().apply { postRotate(degrees.toFloat()) }
                    Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, m, false)
                } else {
                    bitmap
                }
                synchronized(frameLock) { latestFrame = upright }
                val ts = image.imageInfo.timestamp
                val captureNs = toRealtime(ts, arrivedNs)
                if (wanted) hands?.detect(upright, ts / 1_000_000L, captureNs, arrivedNs)
            } catch (_: Exception) {} finally {
                image.close()
            }
        }

        this.preview = preview
        this.analysis = analysis
        cp.unbindAll()
        val camera = cp.bindToLifecycle(activity as LifecycleOwner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
        lens = readLens(camera)
        intrinsicsKey = ""
    }

    private var clockLogged = false

    /**
     * The capture time on the elapsedRealtime clock (the head sensor's).
     * The camera stamps with elapsedRealtime or with the monotonic clock
     * (SENSOR_INFO_TIMESTAMP_SOURCE); which one is decided per frame by the
     * clock that makes the frame 0 to 500 ms old, and logged once.
     */
    private fun toRealtime(ts: Long, arrivedRtNs: Long): Long {
        val mono = System.nanoTime()
        val rt = SystemClock.elapsedRealtimeNanos()
        val ageRt = arrivedRtNs - ts
        val ageMono = mono - (rt - arrivedRtNs) - ts
        val window = 0L..500_000_000L
        val (out, base) = when {
            ageRt in window -> ts to "elapsedRealtime"
            ageMono in window -> (ts + (rt - mono)) to "monotonic"
            lens?.timestampRealtime == true -> ts to "elapsedRealtime (by the lens flag)"
            else -> (ts + (rt - mono)) to "monotonic (by the lens flag)"
        }
        if (!clockLogged) {
            clockLogged = true
        }
        return out
    }

    /** What the camera says about its lens and sensor. */
    private class LensFacts(
        val cameraId: String,
        val calibration: FloatArray?,
        val distortion: FloatArray?,
        val focalMm: Float,
        val physicalW: Float,
        val physicalH: Float,
        val pixelArrayW: Int,
        val pixelArrayH: Int,
        val active: Rect,
        val preCorrection: Rect,
        val timestampRealtime: Boolean,
    )

    @androidx.annotation.OptIn(ExperimentalCamera2Interop::class)
    private fun readLens(camera: Camera): LensFacts? = try {
        val info = Camera2CameraInfo.from(camera.cameraInfo)
        val focal = info.getCameraCharacteristic(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)
        val phys = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)
        val pixels = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE)
        val active = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
        val pre = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)
        val source = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE)
        val full = Rect(0, 0, pixels?.width ?: 0, pixels?.height ?: 0)
        LensFacts(
            cameraId = info.cameraId,
            calibration = info.getCameraCharacteristic(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION),
            distortion = info.getCameraCharacteristic(CameraCharacteristics.LENS_DISTORTION),
            focalMm = focal?.firstOrNull() ?: 0f,
            physicalW = phys?.width ?: 0f,
            physicalH = phys?.height ?: 0f,
            pixelArrayW = pixels?.width ?: 0,
            pixelArrayH = pixels?.height ?: 0,
            active = active ?: full,
            preCorrection = pre ?: active ?: full,
            timestampRealtime = source == CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME,
        )
    } catch (e: Exception) {
        null
    }

    /**
     * The pinhole intrinsics of the upright analysis image (the image the
     * hand landmarks are normalised in): the lens calibration when the camera
     * publishes one, else the focal length over the sensor's physical size;
     * mapped through CameraX's sensor-to-buffer transform (the crop and
     * scale of this stream) and the upright rotation.
     */
    private fun updateIntrinsics(image: ImageProxy) {
        val l = lens ?: return
        val rot = image.imageInfo.rotationDegrees
        val key = "${image.width}x${image.height}r$rot"
        if (key == intrinsicsKey) return
        intrinsicsKey = key
        try {
            val cal = l.calibration
            val fromCalibration = cal != null && cal.size >= 4 && cal[0] > 0f
            // Active-array px; the principal point in pixel-array coordinates.
            val fxA: Double
            val fyA: Double
            val cxS: Double
            val cyS: Double
            if (fromCalibration) {
                fxA = cal!![0].toDouble()
                fyA = cal[1].toDouble()
                cxS = cal[2].toDouble() + l.preCorrection.left
                cyS = cal[3].toDouble() + l.preCorrection.top
            } else {
                if (l.focalMm <= 0f || l.physicalW <= 0f || l.physicalH <= 0f) return
                fxA = l.focalMm.toDouble() / l.physicalW * l.pixelArrayW
                fyA = l.focalMm.toDouble() / l.physicalH * l.pixelArrayH
                cxS = l.active.exactCenterX().toDouble()
                cyS = l.active.exactCenterY().toDouble()
            }
            val m: Matrix = image.imageInfo.sensorToBufferTransformMatrix
            // CameraX's sensor coordinates are relative to the active array.
            val pt = floatArrayOf((cxS - l.active.left).toFloat(), (cyS - l.active.top).toFloat())
            m.mapPoints(pt)
            val vx = floatArrayOf(fxA.toFloat(), 0f)
            val vy = floatArrayOf(0f, fyA.toFloat())
            m.mapVectors(vx)
            m.mapVectors(vy)
            val fxB = Math.hypot(vx[0].toDouble(), vx[1].toDouble())
            val fyB = Math.hypot(vy[0].toDouble(), vy[1].toDouble())
            val w = image.width.toDouble()
            val h = image.height.toDouble()
            val cxB = pt[0].toDouble()
            val cyB = pt[1].toDouble()
            // The bitmap is turned clockwise by rot degrees to stand upright.
            val out = when (((rot % 360) + 360) % 360) {
                90 -> doubleArrayOf(fyB, fxB, h - cyB, cxB, h, w)
                180 -> doubleArrayOf(fxB, fyB, w - cxB, h - cyB, w, h)
                270 -> doubleArrayOf(fyB, fxB, cyB, w - cxB, h, w)
                else -> doubleArrayOf(fxB, fyB, cxB, cyB, w, h)
            }
            val fx = out[0]
            val fy = out[1]
            val uw = out[4]
            val uh = out[5]
            val map = mapOf<String, Any?>(
                "fx" to fx, "fy" to fy, "cx" to out[2], "cy" to out[3],
                "width" to uw, "height" to uh,
                "hfovDeg" to Math.toDegrees(2 * Math.atan(uw / 2 / fx)),
                "vfovDeg" to Math.toDegrees(2 * Math.atan(uh / 2 / fy)),
                "source" to if (fromCalibration) "calibration" else "focal",
                "cameraId" to l.cameraId,
                "focalMm" to l.focalMm.toDouble(),
                "sensorMm" to listOf(l.physicalW.toDouble(), l.physicalH.toDouble()),
                "distortion" to l.distortion?.map { it.toDouble() },
                "timestampRealtime" to l.timestampRealtime,
                "rotation" to rot,
            )
            intrinsics = map
            hands?.intrinsics = map
            main.post { statusSink?.success(mapOf("event" to "intrinsics") + map) }
        } catch (_: Exception) {}
    }

    private fun rebind(cp: ProcessCameraProvider) {
        try {
            bind(cp)
        } catch (_: Exception) {}
    }

    private fun encodeLatest(maxSide: Int, quality: Int): ByteArray? {
        val src = synchronized(frameLock) { latestFrame } ?: return null
        val scale = minOf(1f, maxSide.toFloat() / maxOf(src.width, src.height))
        val scaled = if (scale < 1f) {
            Bitmap.createScaledBitmap(src, (src.width * scale).toInt(), (src.height * scale).toInt(), true)
        } else {
            src
        }
        val out = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
        return out.toByteArray()
    }

    private fun stop() {
        if (arOn) {
            ar?.stop()
            arOn = false
        }
        stopCameraX()
    }

    /** CameraX off and its texture released (a restart makes a new one). */
    private fun stopCameraX() {
        provider?.unbindAll()
        preview = null
        analysis = null
        producer?.release()
        producer = null
    }

    fun dispose() {
        stop()
        ar?.dispose()
        hands?.dispose()
        analysisExecutor.shutdown()
    }

    companion object {
        private const val TAG = "OrionCamera"
    }
}
