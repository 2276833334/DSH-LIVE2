package io.github.ccch1mneyyy.dsh_app.nativemedia

/** A capture owns a gate and serializes calls; edges are emitted only by [consume]. */
interface TurnGate : AutoCloseable {
    fun consume(frame: ShortArray, levelDb: Double, nowMs: Long): SpeechGate.Edge
    fun setPlaying(on: Boolean, nowMs: Long)

    /** How long a pause ends the turn; may change between frames. */
    var pause: TurnPause
    val kind: String get() = "energy"
    val lastTrailingQuietMs: Long get() = 0L
    fun reset() {}
    override fun close() {}
}
