package io.github.ccch1mneyyy.dsh_app.nativemedia

import io.github.ccch1mneyyy.dsh_app.nativemedia.SpeechGate.Edge
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NeuralGateTest {
    private class Vad : NeuralGate.VadModel {
        var value = 0f
        var resets = 0
        var closed = false
        override fun probability(frame: ShortArray) = value
        override fun reset() { resets++ }
        override fun close() { closed = true }
    }

    private class Turn(var value: Float = 1f) : NeuralGate.TurnModel {
        var calls = 0
        var input = FloatArray(0)
        var closed = false
        var fails = false
        override fun probability(audio: FloatArray): Float {
            calls++
            if (fails) throw IllegalStateException("broken")
            input = audio.copyOf()
            return value
        }
        override fun close() { closed = true }
    }

    private class Worker : AbstractExecutorService() {
        val tasks = ArrayDeque<Runnable>()
        private var stopped = false
        override fun execute(command: Runnable) { tasks.addLast(command) }
        fun runNext() { tasks.removeFirst().run() }
        override fun shutdown() { stopped = true }
        override fun shutdownNow(): MutableList<Runnable> {
            stopped = true
            return tasks.toMutableList().also { tasks.clear() }
        }
        override fun isShutdown() = stopped
        override fun isTerminated() = stopped && tasks.isEmpty()
        override fun awaitTermination(timeout: Long, unit: TimeUnit) = isTerminated
    }

    /** [pause]: 快 by default here, the timings these tests were written for. */
    private class Capture(echoCancelled: Boolean = true, pause: TurnPause = TurnPause.QUICK) : AutoCloseable {
        val vad = Vad()
        val turn = Turn()
        val worker = Worker()
        val failures = mutableListOf<Exception>()
        val gate = NeuralGate(vad, turn, echoCancelled, worker, { failures += it }, pause)
        var now = 0L
        private val frame = ShortArray(320)
        fun feed(probability: Float, frames: Int, sample: Short = 1000): List<Edge> {
            vad.value = probability
            frame.fill(sample)
            val edges = mutableListOf<Edge>()
            repeat(frames) {
                val edge = gate.consume(frame, -30.0, now)
                now += 20
                if (edge != Edge.NONE) edges += edge
            }
            return edges
        }

        /** One frame at [probability], with any check it queued run before the next. */
        fun step(probability: Float, sample: Short = 0): Edge {
            val edge = feed(probability, 1, sample).firstOrNull() ?: Edge.NONE
            while (worker.tasks.isNotEmpty()) worker.runNext()
            return edge
        }
        override fun close() {
            gate.close()
            while (worker.tasks.isNotEmpty()) worker.runNext()
        }
    }

    @Test fun aFailedTurnModelEndsThePauseAfterTheHangoverAndIsReportedOnce() {
        Capture().use { c ->
            c.turn.fails = true
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 10))
            c.worker.runNext()
            // Not ended by the failure: the turn lasts the 快 hangover (Batch 1 §5.5: 650 ms).
            val hangover = (TurnPause.QUICK.hangoverMs / 20) - 10
            assertEquals(emptyList<Edge>(), c.feed(0.1f, hangover))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
            c.worker.runNext()
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 10))
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 1))
            assertEquals(1, c.failures.size)
        }
    }

    @Test fun opensAfterContinuousSpeechAndRaisesTheBarDuringPlayback() {
        Capture().use { c ->
            assertEquals(emptyList<Edge>(), c.feed(0.9f, 5))
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 1))
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))

            // 播报中：前 400 ms 的 SETTLE 一帧都不算，之后门槛升到 0.60。
            c.gate.reset()
            c.gate.setPlaying(true, c.now)
            assertEquals(emptyList<Edge>(), c.feed(0.9f, 20))
            assertEquals(emptyList<Edge>(), c.feed(0.5f, 40))
            // 嘴边的声音仍然算：门槛之上，凑够 140 ms 就开一轮。
            assertEquals(emptyList<Edge>(), c.feed(0.9f, 6))
            assertEquals(listOf(Edge.START), c.feed(0.9f, 1))
        }
        // 没有回声消除时门槛更高（0.78）：0.70 不算，0.90 算。
        Capture(echoCancelled = false).use { c ->
            c.gate.setPlaying(true, c.now)
            assertEquals(emptyList<Edge>(), c.feed(0.70f, 60))
            assertEquals(emptyList<Edge>(), c.feed(0.90f, 6))
            assertEquals(listOf(Edge.START), c.feed(0.90f, 1))
        }
    }

    @Test fun waitsForTwoHundredMillisecondsThenEmitsEndOnTheCaptureThread() {
        Capture().use { c ->
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 9, 0))
            assertTrue(c.worker.tasks.isEmpty())
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 1, 0))
            assertEquals(1, c.worker.tasks.size)
            assertEquals(0, c.turn.calls)
            c.worker.runNext()
            assertEquals(1, c.turn.calls)
            assertEquals(128000, c.turn.input.size)
            assertEquals(0f, c.turn.input[0], 0f)
            assertEquals(1000f / 32768f, c.turn.input[128000 - 3200 - 1], 0f)
            assertEquals(0f, c.turn.input.last(), 0f)
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1, 0))
            // 判决在 200 ms 那一帧才拿到，结束落在紧接的一帧上。
            assertEquals(TurnPause.QUICK.doneMs.toLong() + 20, c.gate.lastTrailingQuietMs)
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 20, 0))
        }
    }

    @Test fun anIncompleteTurnIsCheckedAgainAfterAnotherTwoHundredMilliseconds() {
        Capture().use { c ->
            c.turn.value = 0.3f
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 9))
            assertTrue(c.worker.tasks.isEmpty())
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 1))
            assertEquals(1, c.worker.tasks.size)
            c.turn.value = 0.5f
            c.worker.runNext()
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
    }

    @Test fun aPredictionFromBeforeSpeechResumesCannotEndTheTurn() {
        Capture().use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            assertEquals(emptyList<Edge>(), c.feed(0.9f, 1, 2000))
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 10, 0))
            assertEquals(1, c.worker.tasks.size)
            c.worker.runNext()
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1, 0))
        }
    }

    @Test fun normalBelievesTheModelOnlyAfterSixHundredMillisecondsOfQuiet() {
        Capture(pause = TurnPause.NORMAL).use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            // The model says done at 200 ms: a breath mid-sentence, not yet the end.
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 19))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
    }

    @Test fun aDoneTakenBackByALaterCheckDoesNotEndTheTurn() {
        Capture(pause = TurnPause.NORMAL).use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            c.feed(0.1f, 10)
            c.turn.value = 0.2f
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 20))
        }
    }

    @Test fun aFailedCheckAfterADoneEndsAfterTheHangoverNotTheDoneWait() {
        Capture(pause = TurnPause.NORMAL).use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            c.feed(0.1f, 10)
            c.turn.fails = true
            c.worker.runNext()
            // doneMs would have ended it sooner; a failed check waits the hangover instead
            // (Batch 1 §5.5: 适中 950 ms).
            // 安静已走了 20 帧（400 ms）；适中 hangover 950 ms 需要 48 帧。
            val hangover = (TurnPause.NORMAL.hangoverMs + 19) / 20
            assertEquals(emptyList<Edge>(), c.feed(0.1f, hangover - 20 - 1))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
    }

    @Test fun patientWaitsLongerAndAChangeMidPauseAppliesAtOnce() {
        Capture(pause = TurnPause.PATIENT).use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 40))
            // Switched to 快 in the middle of the pause: the model's done holds now.
            c.gate.pause = TurnPause.QUICK
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
        Capture(pause = TurnPause.PATIENT).use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 49))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
    }

    @Test fun theForcedEndComesWithoutWaitingForInference() {
        Capture().use { c ->
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            // 快 的硬切由 3 s 收到 1.2 s（Batch 1 §5.5）：判决还没回来，到点也结束。
            val force = TurnPause.QUICK.forceMs / 20
            assertEquals(emptyList<Edge>(), c.feed(0.1f, force - 1))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
            assertEquals(TurnPause.QUICK.forceMs.toLong(), c.gate.lastTrailingQuietMs)
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 1))
        }
    }

    @Test fun aNormalPauseIsForcedAfterOnePointSixSeconds() {
        Capture(pause = TurnPause.NORMAL).use { c ->
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            // 正常 的硬切由 3.5 s 收到 1.6 s：接话不再死等。
            val force = TurnPause.NORMAL.forceMs / 20
            assertEquals(emptyList<Edge>(), c.feed(0.1f, force - 1))
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
            assertEquals(TurnPause.NORMAL.forceMs.toLong(), c.gate.lastTrailingQuietMs)
        }
    }

    @Test fun aScoreOfThirtyFivePercentEndsNothingWithinTheFirstSecond() {
        // 阈值 1 s 内仍是 0.50：0.35 这种「不很像说完」的分数，一秒钟里都判为还没说完。
        Capture(pause = TurnPause.PATIENT).use { c ->
            c.turn.value = 0.35f
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            for (frame in 1..49) {
                assertTrue("第 $frame 帧就结束了，1 s 内不该降阈", c.step(0.1f) == Edge.NONE)
            }
        }
    }

    @Test fun closedForASecondLowersTheEndThresholdToThirtyPercent() {
        // 闭嘴满 1 s 后 END_THRESHOLD 由 0.50 平滑降到 0.30：0.35 在 1 s 之后
        // 能判为说完，于是等 doneMs 一到就结束，不必熬到 forceMs 的硬切。
        Capture(pause = TurnPause.PATIENT).use { c ->
            c.turn.value = 0.35f
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            var frames = 0
            while (frames < TurnPause.PATIENT.forceMs / 20 && c.step(0.1f) == Edge.NONE) frames++
            frames++
            val quietMs = frames * 20L
            assertTrue("1 s 之前就结束了（$quietMs ms）", quietMs > 1000L)
            assertTrue("熬到了硬切（$quietMs ms）", quietMs < TurnPause.PATIENT.forceMs.toLong())
            assertEquals(quietMs, c.gate.lastTrailingQuietMs)
        }
    }

    @Test fun theLoweredThresholdStillWaitsForTheDoneWait() {
        // 降阈不等于提前结束：耐心档的 doneMs 仍是 1.2 s，说完也要等满它。
        Capture(pause = TurnPause.PATIENT).use { c ->
            c.turn.value = 0.35f
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            var frames = 0
            while (frames < TurnPause.PATIENT.doneMs / 20 - 1 && c.step(0.1f) == Edge.NONE) frames++
            assertEquals((TurnPause.PATIENT.doneMs / 20 - 1).toLong(), frames.toLong())
        }
    }

    @Test fun longTurnsEndAtOneHundredAndTenSecondsIncludingPreroll() {
        Capture().use { c ->
            c.feed(0.1f, 20)
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6))
            assertEquals(emptyList<Edge>(), c.feed(0.9f, 5483))
            assertEquals(listOf(Edge.END), c.feed(0.9f, 1))
        }
    }

    @Test fun aResetDropsAudioAndOldResultsWithoutReusingThePendingInput() {
        Capture().use { c ->
            c.feed(0.9f, 6)
            c.feed(0.1f, 10)
            c.gate.reset()
            c.gate.reset()
            assertEquals(1, c.vad.resets)
            assertEquals(listOf(Edge.START), c.feed(0.9f, 6, 2000))
            c.worker.runNext()
            assertEquals(emptyList<Edge>(), c.feed(0.1f, 10, 0))
            c.worker.runNext()
            assertEquals(0f, c.turn.input[128000 - 5120 - 1], 0f)
            assertEquals(2000f / 32768f, c.turn.input[128000 - 3200 - 1], 0f)
            assertEquals(listOf(Edge.END), c.feed(0.1f, 1))
        }
    }

    @Test fun theModelOnlySeesTheLastEightSeconds() {
        Capture().use { c ->
            c.feed(0.9f, 6, 1000)
            c.feed(0.9f, 390, 2000)
            c.feed(0.1f, 10, 0)
            c.worker.runNext()
            assertEquals(2000f / 32768f, c.turn.input.first(), 0f)
            assertEquals(2000f / 32768f, c.turn.input[128000 - 3200 - 1], 0f)
            assertEquals(0f, c.turn.input.last(), 0f)
            assertFalse(c.turn.input.any { it == 1000f / 32768f })
        }
    }

    @Test(timeout = 5000) fun closeReleasesTheTurnModelOnlyAfterItsInferenceWithoutWaiting() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val worker = Executors.newSingleThreadExecutor()
        val vad = Vad().apply { value = 0.9f }
        val turn = object : NeuralGate.TurnModel {
            override fun probability(audio: FloatArray): Float {
                entered.countDown()
                release.await()
                return 1f
            }
            override fun close() { closed.countDown() }
        }
        val gate = NeuralGate(vad, turn, worker = worker)
        try {
            val frame = ShortArray(320)
            repeat(6) { gate.consume(frame, -20.0, it * 20L) }
            vad.value = 0f
            repeat(10) { gate.consume(frame, -100.0, 120 + it * 20L) }
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            gate.close()
            assertTrue(vad.closed)
            assertFalse(closed.await(20, TimeUnit.MILLISECONDS))
            release.countDown()
            assertTrue(closed.await(2, TimeUnit.SECONDS))
            assertTrue(worker.awaitTermination(2, TimeUnit.SECONDS))
        } finally {
            release.countDown()
            worker.shutdownNow()
        }
    }
}
