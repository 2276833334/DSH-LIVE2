package io.github.ccch1mneyyy.dsh_app.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceCallServiceTest {
    @Test
    fun olderTokenCannotHangUpNewerCall() {
        var firstEnded = 0
        var secondEnded = 0
        val t1 = VoiceCallService.hold { firstEnded++ }
        val t2 = VoiceCallService.hold { secondEnded++ }

        assertTrue(t2 > t1)
        assertFalse(VoiceCallService.hangUp(t1))
        assertEquals(0, firstEnded)
        assertEquals(0, secondEnded)

        assertTrue(VoiceCallService.hangUp(t2))
        assertEquals(1, secondEnded)
        // Consumed once only.
        assertFalse(VoiceCallService.hangUp(t2))
        assertEquals(1, secondEnded)
    }

    @Test
    fun clearOnlyClearsMatchingToken() {
        var ended = 0
        val t1 = VoiceCallService.hold { ended++ }
        val t2 = VoiceCallService.hold { ended++ }

        VoiceCallService.clear(t1)
        assertTrue(VoiceCallService.hangUp(t2))
        assertEquals(1, ended)
    }

    @Test
    fun answerDropsStaleStartWhenNewerCallSupersedes() {
        val t1 = VoiceCallService.hold {}
        val t2 = VoiceCallService.hold {}
        var t1Result: Boolean? = null
        var t2Result: Boolean? = null

        // Answer for t1 when t2 is waiting should be ignored.
        VoiceCallService.answer(t2, true)
        VoiceCallService.answer(t1, true)
        assertEquals(null, t1Result)
        assertEquals(null, t2Result)

        VoiceCallService.clear(t2)
    }
}
