package dev.orion.vision

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

class RecordMixerTest {
    private val rate = 48000
    private val t0 = 1_000_000_000L

    /** A tone of [hz] at [amp], [n] samples from sample [from]. */
    private fun tone(hz: Double, amp: Double, from: Long, n: Int) =
        ShortArray(n) { (amp * 32767 * sin(2 * PI * hz * (from + it) / rate)).toInt().toShort() }

    private fun nsAt(pos: Long) = t0 + pos * 1_000_000_000L / rate

    /** Longest run of exact zeros in [x] after [skip] samples. */
    private fun longestZeros(x: ShortArray, skip: Int): Int {
        var best = 0
        var run = 0
        for (i in skip until x.size) {
            if (x[i].toInt() == 0) run++ else run = 0
            if (run > best) best = run
        }
        return best
    }

    @Test
    fun pageBlocksInBurstsLayEndToEndWithoutGaps() {
        // A 12 kHz tone (full band) in 50 ms blocks that reach the app in
        // bursts of up to 400 ms (the WebView's main thread busy), mixed
        // 600 ms behind (the recorder mixes 1 s behind): no gap, no doubled block.
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val block = rate / 20
        val out = ArrayList<Short>()
        var produced = 0L
        var t = 0L
        val step = rate / 50L
        var pending = ArrayList<Long>()
        var burstEnd = 0L
        while (t < rate * 6L) {
            t += step
            // The page produces a block every 50 ms (by the audio clock)...
            while (produced + block <= t) {
                pending.add(produced)
                produced += block
            }
            // ...but the bridge hands them over only now and then.
            if (t >= burstEnd) {
                for (f in pending) m.page("voice", tone(12000.0, 0.3, f, block), block, rate, f, nsAt(t))
                pending = ArrayList()
                burstEnd = t + (if ((t / step) % 7 == 0L) rate * 2 / 5 else rate / 20)
            }
            for (s in m.mixUntil(t - rate * 6 / 10)) out.add(s)
        }
        val x = out.toShortArray()
        assertTrue("voice samples went in", m.voicePage.samples > rate * 5)
        assertEquals("no samples late", 0L, m.voicePage.lateSamples)
        assertEquals("never re-placed after the first block", 0, m.voicePage.reanchors)
        // After the first block lands, no run of zeros longer than a zero crossing (2 samples at 12 kHz).
        val first = x.indexOfFirst { it.toInt() != 0 }
        assertTrue(first >= 0)
        assertTrue("no dropouts", longestZeros(x, first) <= 2)
        // The tone is whole: no stacked blocks (twice the level) and no holes
        // (the level normaliser moves it slowly toward the speech target).
        val peaks = (1 until 5).map { s -> x.copyOfRange(first + s * rate, first + (s + 1) * rate).maxOf { abs(it.toInt()) } / 32768.0 }
        assertTrue("peaks $peaks", peaks.all { it in 0.1..0.36 })
        val mins = (1 until 5).map { s -> (0 until 20).minOf { b -> x.copyOfRange(first + s * rate + b * 2400, first + s * rate + (b + 1) * 2400).maxOf { abs(it.toInt()) } } / 32768.0 }
        assertTrue("every 50 ms has the tone: $mins", mins.all { it > 0.08 })
    }

    /** Plays 50 ms page blocks of a tone that reach the app after [delayMs] (by block), mixed [RecordMixer.LAG_S] behind. */
    private fun playPage(m: RecordMixer, seconds: Int, skipFrom: Long = -1, skipFrames: Long = 0, delayMs: (Int) -> Int): ShortArray {
        val block = rate / 20
        val lag = (rate * RecordMixer.LAG_S).toLong()
        val arrivals = ArrayList<Pair<Long, Long>>() // (arrival pos, frame)
        var f = 0L
        var k = 0
        var lastArrival = 0L
        while (f < rate.toLong() * seconds) {
            if (skipFrom in 0..f && f < skipFrom + skipFrames) {
                f += block
                continue
            }
            // A block is handed over in order, after it ends, delayed by the bridge.
            val at = maxOf(lastArrival, f + block + delayMs(k) * rate / 1000L)
            arrivals.add(at to f)
            lastArrival = at
            f += block
            k++
        }
        val out = ArrayList<Short>()
        var i = 0
        var t = 0L
        val step = rate / 50L
        while (t < rate.toLong() * seconds + lag + rate) {
            t += step
            while (i < arrivals.size && arrivals[i].first <= t) {
                val fr = arrivals[i].second
                m.page("mic", tone(1000.0, 0.3, fr, block), block, rate, fr, nsAt(arrivals[i].first))
                i++
            }
            for (s in m.mixUntil(t - lag)) out.add(s)
        }
        return out.toShortArray()
    }

    /** Runs of exact zeros longer than [min] samples after the first sound. */
    private fun zeroRuns(x: ShortArray, min: Int): Int {
        val first = x.indexOfFirst { it.toInt() != 0 }
        val last = x.indexOfLast { it.toInt() != 0 }
        var runs = 0
        var run = 0
        for (i in first..last) {
            if (x[i].toInt() == 0) run++ else {
                if (run > min) runs++
                run = 0
            }
        }
        return runs
    }

    @Test
    fun phoneBridgeDelaysNeverReplaceOrCut() {
        // The phone, 2026-11-18: the page's blocks arrive 40 to 900 ms late,
        // in bursts, the first ones among the latest. Placed by their frames
        // with one clock offset: no re-placement, no hole, nothing late.
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val rnd = java.util.Random(7)
        val x = playPage(m, 30) { k -> if (k < 5) 500 else if (k % 23 == 0) 900 else 40 + rnd.nextInt(300) }
        assertEquals("re-placed", 0, m.micPage.reanchors)
        assertEquals("late", 0L, m.micPage.lateSamples)
        // While the offset is learned (the first 2.5 s of the call) an
        // early block may leave one short gap before the stream; after that none.
        assertTrue("filled ${m.micPage.concealed}", m.micPage.concealed <= rate / 5)
        assertEquals("zero runs after the learning", 0, zeroRuns(x.copyOfRange(rate * 3, x.size), 4))
    }

    @Test
    fun aRealGapInTheSourceIsOneHole() {
        // 200 ms the page never produced (its frames skip): one hole at its place, nothing else.
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val x = playPage(m, 10, skipFrom = rate * 5L, skipFrames = rate / 5L) { 80 }
        assertEquals(rate / 5L, m.micPage.gapFrames)
        assertEquals(0, m.micPage.reanchors)
        assertEquals("one hole", 1, zeroRuns(x, 480))
    }

    @Test
    fun aMicSwitchTakesEffectAtTheSoundOfItsTime() {
        // The mix runs LAG_S behind: a switch decided at t applies from the sound at t.
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val n = rate * 4
        m.page("mic", tone(1000.0, 0.3, 0, n), n, rate, 0, nsAt(n.toLong()))
        m.chooseMic("own", nsAt(rate * 2L))
        val x = m.mixUntil(n.toLong())
        val before = x.copyOfRange(rate, rate + 4800).maxOf { abs(it.toInt()) }
        val after = x.copyOfRange(rate * 3, rate * 3 + 4800).maxOf { abs(it.toInt()) }
        assertTrue("page heard before the switch: $before", before > 3000)
        assertEquals("own (silent) after it", 0, after)
    }

    @Test
    fun missingBlockIsFilledNotSilent() {
        val m = RecordMixer(t0)
        val block = rate / 20
        for (k in 0 until 20) {
            if (k == 10) continue // one 50 ms block never arrives
            val f = k.toLong() * block
            m.page("voice", tone(440.0, 0.2, f, block), block, rate, f, nsAt(f + block))
        }
        val x = m.mixUntil(block * 20L)
        val first = x.indexOfFirst { it.toInt() != 0 }
        assertTrue("the hole is filled", longestZeros(x, first) < 10)
        assertTrue(m.voicePage.concealed > 0)
        assertEquals(block.toLong(), m.voicePage.gapFrames)
    }

    @Test
    fun ownMicPlacedByItsTimestamps() {
        // Reads jitter by up to 30 ms; the timestamps place them end to end.
        val m = RecordMixer(t0)
        val n = rate / 50
        var frames = 0L
        for (k in 0 until 100) {
            m.ownMic(tone(9000.0, 0.2, frames, n), n, rate, frames, nsAt(frames))
            frames += n
        }
        val x = m.mixUntil(frames)
        // (The limiter's 4 ms look-ahead delays the start.)
        assertTrue(longestZeros(x, x.indexOfFirst { it.toInt() != 0 }) <= 2)
        assertEquals(0, m.micOwn.reanchors)
    }

    @Test
    fun limiterHoldsTheCeiling() {
        // Both voices loud at once: the output never passes the ceiling (-2.5 dBFS).
        val m = RecordMixer(t0)
        val n = rate
        m.page("voice", tone(300.0, 0.95, 0, n), n, rate, 0, nsAt(n.toLong()))
        m.ownMic(tone(500.0, 0.95, 0, n), n, rate, 0, nsAt(0))
        val x = m.mixUntil(n.toLong())
        val peak = x.maxOf { abs(it.toInt()) } / 32767.0
        assertTrue("peak $peak", peak <= RecordMixer.LIMIT + 1e-3)
        assertTrue(m.limited > 0)
    }

    @Test
    fun quietSpeechIsBroughtUp() {
        // A microphone at -40 dBFS speech level comes up toward the target over a few seconds.
        val m = RecordMixer(t0)
        val n = rate / 50
        var frames = 0L
        for (k in 0 until 50 * 20) {
            m.ownMic(tone(700.0, 0.014, frames, n), n, rate, frames, nsAt(frames))
            frames += n
            m.mixUntil(frames)
        }
        assertTrue("gain ${m.micOwn.gain}", m.micOwn.gain > 3f)
    }

    /**
     * The page's blocks with a main-thread stall: blocks from [stallFrom] s
     * on are handed over only at [stallTo] s (then in order), mixed through
     * [RecordMixer.mixLimit] with the hold [hold].
     */
    private fun playStall(m: RecordMixer, seconds: Int, stallFrom: Double, stallTo: Double, hold: Boolean, stopAt: Double = 1e9): ShortArray {
        val block = rate / 20
        val lag = (rate * RecordMixer.LAG_S).toLong()
        val arrivals = ArrayList<Pair<Long, Long>>()
        var f = 0L
        var last = 0L
        while (f < rate.toLong() * seconds && f < rate * stopAt) {
            var at = f + block + rate * 60L / 1000
            if (at >= rate * stallFrom && at < rate * stallTo) at = (rate * stallTo).toLong()
            at = maxOf(at, last)
            arrivals.add(at to f)
            last = at
            f += block
        }
        val out = ArrayList<Short>()
        var i = 0
        var t = 0L
        val step = rate / 50L
        while (t < rate.toLong() * seconds + lag) {
            t += step
            while (i < arrivals.size && arrivals[i].first <= t) {
                val fr = arrivals[i].second
                m.page("mic", tone(1000.0, 0.3, fr, block), block, rate, fr, nsAt(arrivals[i].first))
                i++
            }
            for (x in m.mixUntil(m.mixLimit(t - lag, t, hold))) out.add(x)
        }
        return out.toShortArray()
    }

    @Test
    fun aTenSecondStallOfThePageLosesNothing() {
        // The phone, 2026-11-19: the page's main thread held about 10 s by a
        // YouTube window loading in the other WebView; its blocks came 10 s
        // late and were dropped as late (18 s of silence in the file).
        val old = RecordMixer(t0)
        old.chooseMic("page", t0)
        playStall(old, 30, 8.0, 18.0, hold = false)
        assertTrue("without the hold about 8 s are dropped: ${old.micPage.lateSamples}", old.micPage.lateSamples > rate * 7L)
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val x = playStall(m, 30, 8.0, 18.0, hold = true)
        assertEquals("nothing late", 0L, m.micPage.lateSamples)
        assertEquals("no zero run inside the sound", 0, zeroRuns(x, 2))
        assertTrue("the whole 30 s are in the file: ${x.size}", x.size >= rate * 30 - rate / 10)
        assertEquals("one wait", 1L, m.holds)
        assertTrue("it waited about 8 s: ${m.heldSamples}", m.heldSamples in rate * 7L..rate * 9L)
    }

    @Test
    fun theHoldIsBoundedWhenThePageStops() {
        // The tap stops for good 5 s in (the call not marked ended): the mix
        // waits no more than HOLD_S, then goes on (the rest is late).
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val x = playStall(m, 30, 1e9, 1e9, hold = true, stopAt = 5.0)
        val behind = rate * 30L - x.size
        assertTrue("at most HOLD_S behind real time: ${behind / rate.toDouble()} s", behind <= (rate * RecordMixer.HOLD_S).toLong() + rate / 10)
    }

    @Test
    fun gatedPausesGetRoomToneNotDigitalSilence() {
        // His page microphone: words (a 600 Hz tone) with pauses the
        // suppressor fades to exact zeros (40 to 120 ms, as at 7.27 s of my file).
        val m = RecordMixer(t0)
        m.chooseMic("page", t0)
        val block = rate / 20
        val total = rate * 6
        val sig = ShortArray(total)
        var pos = 0
        var k = 0
        while (pos < total) {
            val word = rate / 4 + (k % 3) * rate / 20
            val pause = rate * (40 + 40 * (k % 3)) / 1000
            for (j in 0 until word) if (pos + j < total) {
                val fade = minOf(1.0, minOf(j, word - j) / (rate * 0.02))
                sig[pos + j] = (0.25 * 32767 * fade * sin(2 * PI * 600 * j / rate)).toInt().toShort()
            }
            pos += word + pause
            k++
        }
        val out = ArrayList<Short>()
        var f = 0
        val lag = (rate * RecordMixer.LAG_S).toLong()
        var t = 0L
        while (t < total + lag) {
            t += rate / 50L
            while (f + block <= minOf(t, total.toLong())) {
                m.page("mic", sig.copyOfRange(f, f + block), block, rate, f.toLong(), nsAt(f + block + rate / 20L))
                f += block
            }
            for (x in m.mixUntil(m.mixLimit(t - lag, t, true))) out.add(x)
        }
        val x = out.toShortArray()
        assertTrue("the source has exact-zero runs over 5 ms", zeroRuns(sig, rate / 200) > 10)
        assertEquals("the mix has none", 0, zeroRuns(x, rate / 200))
        assertTrue("room tone in the pauses: ${m.comfort.filled}", m.comfort.filled > rate / 2)
        // Quiet: the pauses' level between -84 and -50 dBFS.
        var sq = 0.0
        var n = 0
        // The mix lays the page 50 ms later (the offset it learned from the arrivals).
        val d = rate / 20
        fun quiet(j: Int) = (j - 240..j + 240).all { sig.getOrNull(it)?.toInt() == 0 }
        for (i in x.indices) if (i > rate && quiet(i - d)) {
            sq += x[i].toDouble() * x[i]
            n++
        }
        val db = 20 * Math.log10(Math.sqrt(sq / n) / 32768)
        assertTrue("pause level $db dBFS", db in -84.0..-50.0)
    }

}
