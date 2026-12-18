package dev.orion.vision

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * The micro frontend port against the parity files of the training line:
 * the WAV goes in as 160-sample chunks and every uint8 frame must match the
 * .npy exactly, or within 1 on at most 1 percent of the values.
 *
 * adb shell am instrument -w dev.orion.vision.test/androidx.test.runner.AndroidJUnitRunner
 */
@RunWith(AndroidJUnit4::class)
class FrontendParityTest {
    private fun asset(name: String): ByteArray =
        InstrumentationRegistry.getInstrumentation().context.assets.open(name).use { it.readBytes() }

    /** PCM 16-bit mono samples of a WAV file (the data chunk after the header). */
    private fun wavSamples(bytes: ByteArray): ShortArray {
        val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        var pos = 12
        var dataStart = -1
        var dataLen = 0
        while (pos + 8 <= bytes.size) {
            val id = String(bytes, pos, 4, Charsets.US_ASCII)
            val len = bb.getInt(pos + 4)
            if (id == "data") {
                dataStart = pos + 8
                dataLen = len
                break
            }
            pos += 8 + len + (len and 1)
        }
        assertTrue("no data chunk", dataStart > 0)
        val n = dataLen / 2
        val out = ShortArray(n)
        for (i in 0 until n) out[i] = bb.getShort(dataStart + i * 2)
        return out
    }

    /** A .npy of uint8 (C order): the header ends at the first newline after the magic. */
    private fun npyUint8(bytes: ByteArray): Pair<IntArray, ByteArray> {
        assertEquals(0x93.toByte(), bytes[0])
        val major = bytes[6].toInt()
        val headerLen = if (major == 1) {
            (bytes[8].toInt() and 0xff) or ((bytes[9].toInt() and 0xff) shl 8)
        } else {
            ByteBuffer.wrap(bytes, 8, 4).order(ByteOrder.LITTLE_ENDIAN).int
        }
        val headerStart = if (major == 1) 10 else 12
        val header = String(bytes, headerStart, headerLen, Charsets.US_ASCII)
        assertTrue("uint8 expected: $header", header.contains("|u1"))
        val shape = Regex("'shape':\\s*\\(([^)]*)\\)").find(header)!!.groupValues[1]
            .split(",").map { it.trim() }.filter { it.isNotEmpty() }.map { it.toInt() }.toIntArray()
        val data = bytes.copyOfRange(headerStart + headerLen, bytes.size)
        return shape to data
    }

    @Test
    fun syntheticClipMatchesTheTrainingFeatures() {
        assertTrue("frontend library", MicroFrontend.available)
        val samples = wavSamples(asset("synthetic_440_1300.wav"))
        val (shape, ref) = npyUint8(asset("synthetic_440_1300.features.npy"))
        assertEquals(40, shape[1])
        val frontend = MicroFrontend()
        assertTrue(frontend.ok)
        val got = ArrayList<Byte>()
        var i = 0
        while (i + MicroFrontend.STEP_SAMPLES <= samples.size) {
            val chunk = samples.copyOfRange(i, i + MicroFrontend.STEP_SAMPLES)
            val frames = frontend.process(chunk, chunk.size)
            for (b in frames) got.add(b)
            i += MicroFrontend.STEP_SAMPLES
        }
        frontend.close()
        assertEquals("frame count", shape[0] * 40, got.size)
        var exact = 0
        var within1 = 0
        for (k in ref.indices) {
            val d = kotlin.math.abs((ref[k].toInt() and 0xff) - (got[k].toInt() and 0xff))
            if (d == 0) exact++
            if (d <= 1) within1++
        }
        val n = ref.size
        android.util.Log.i("OrionWakeParity", "exact ${exact.toDouble() / n} within1 ${within1.toDouble() / n} of $n values")
        assertTrue("within 1 everywhere", within1 == n)
        assertTrue("exact on at least 99 percent", exact >= n - n / 100)
    }
}
