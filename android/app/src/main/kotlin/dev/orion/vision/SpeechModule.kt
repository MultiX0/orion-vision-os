package dev.orion.vision

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * The phone's own speech recognition (Android SpeechRecognizer), used for
 * voice commands when there is no Fish Audio key.
 *
 * Channel orion/speech:
 *   available            true when the phone has a recognition service
 *   listen {pauseMs}     starts one session in the phone's language
 *   stop                 ends the session; the final result follows
 *   cancel               ends it with no result
 *
 * Events on orion/speech/events, one map each:
 *   {event: level, value: 0..1}         the input level, about 10 a second
 *   {event: partial, text}              the words so far
 *   {event: final, text}                the result; the session is over
 *   {event: error, code, error}         the session ended without a result
 *
 * The recognizer needs the microphone to itself, so the caller pauses the
 * wake word loop first. Every call runs on the main thread, as
 * SpeechRecognizer requires.
 */
class SpeechModule(private val context: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var sink: EventChannel.EventSink? = null
    private var done = true

    init {
        MethodChannel(messenger, "orion/speech").setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(SpeechRecognizer.isRecognitionAvailable(context))
                "listen" -> {
                    val ok = listen(call.argument<Int>("pauseMs") ?: 1500)
                    result.success(ok)
                }
                "stop" -> {
                    recognizer?.stopListening()
                    result.success(null)
                }
                "cancel" -> {
                    release()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "orion/speech/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
    }

    private fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    private fun listen(pauseMs: Int): Boolean {
        if (!SpeechRecognizer.isRecognitionAvailable(context)) return false
        release()
        val r = try {
            SpeechRecognizer.createSpeechRecognizer(context)
        } catch (t: Throwable) {
            return false
        }
        recognizer = r
        done = false
        r.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onEvent(eventType: Int, params: Bundle?) {}

            override fun onRmsChanged(rmsdB: Float) {
                // About -2 dB in silence and 10 dB for clear speech.
                emit(mapOf("event" to "level", "value" to ((rmsdB + 2f) / 12f).coerceIn(0f, 1f).toDouble()))
            }

            override fun onPartialResults(partialResults: Bundle?) {
                val text = best(partialResults) ?: return
                emit(mapOf("event" to "partial", "text" to text))
            }

            override fun onResults(results: Bundle?) {
                finish(r, mapOf("event" to "final", "text" to (best(results) ?: "")))
            }

            override fun onError(error: Int) {
                // No match and speech timeout are ordinary ends: nothing was understood.
                if (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) {
                    finish(r, mapOf("event" to "final", "text" to ""))
                } else {
                    finish(r, mapOf("event" to "error", "code" to error, "error" to errorName(error)))
                }
            }
        })
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, pauseMs.toLong())
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, pauseMs.toLong())
        }
        return try {
            r.startListening(intent)
            true
        } catch (t: Throwable) {
            release()
            false
        }
    }

    /** Sends the session's last event once, then lets [r] go unless a newer session replaced it. */
    private fun finish(r: SpeechRecognizer, event: Map<String, Any?>) {
        if (done || recognizer !== r) return
        done = true
        emit(event)
        main.post { if (recognizer === r) release() }
    }

    private fun best(bundle: Bundle?): String? =
        bundle?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()?.takeIf { it.isNotEmpty() }

    private fun errorName(code: Int): String = when (code) {
        SpeechRecognizer.ERROR_AUDIO -> "audio"
        SpeechRecognizer.ERROR_CLIENT -> "client"
        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "permission"
        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "network"
        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "busy"
        SpeechRecognizer.ERROR_SERVER -> "server"
        else -> "error_$code"
    }

    private fun release() {
        val r = recognizer ?: return
        recognizer = null
        done = true
        try {
            r.cancel()
            r.destroy()
        } catch (_: Throwable) {
        }
    }

    fun dispose() {
        release()
        sink = null
    }
}
