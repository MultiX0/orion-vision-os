package dev.orion.vision

/**
 * The micro frontend of the Orion wake word (TFLite Micro audio frontend,
 * built from C in app/src/main/cpp). 16 kHz int16 in, 40 uint8 values per
 * 10 ms frame out, quantised as the training data was.
 */
class MicroFrontend : AutoCloseable {
    private var handle: Long = nativeCreate()

    val ok: Boolean get() = handle != 0L

    /** Feeds [count] samples (a multiple of 160) and returns the frames produced, 40 bytes each. */
    fun process(samples: ShortArray, count: Int = samples.size): ByteArray {
        if (handle == 0L) return ByteArray(0)
        return nativeProcess(handle, samples, count)
    }

    fun reset() {
        if (handle != 0L) nativeReset(handle)
    }

    override fun close() {
        if (handle != 0L) nativeDestroy(handle)
        handle = 0L
    }

    companion object {
        const val CHANNELS = 40
        const val STEP_SAMPLES = 160

        @Volatile private var loaded = false
        val available: Boolean
            get() {
                if (!loaded) {
                    try {
                        System.loadLibrary("orion_frontend")
                        loaded = true
                    } catch (t: Throwable) {
                        return false
                    }
                }
                return true
            }

        @JvmStatic private external fun nativeCreate(): Long
        @JvmStatic private external fun nativeReset(handle: Long)
        @JvmStatic private external fun nativeDestroy(handle: Long)
        @JvmStatic private external fun nativeProcess(handle: Long, samples: ShortArray, count: Int): ByteArray
    }
}
