package wtf.openstrap.openstrap_edge

import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class HealthConnectSleepWriterTest {
    private val berlin = ZoneId.of("Europe/Berlin")

    private fun localInstant(year: Int, month: Int, day: Int, hour: Int, minute: Int): Instant =
        ZonedDateTime.of(year, month, day, hour, minute, 0, 0, berlin).toInstant()

    @Test
    fun cleanupRangeIncludesLegacyFragmentThatStartsBeforeRecomputedSession() {
        val sessionStart = localInstant(2026, 8, 6, 1, 36)
        val sessionEnd = localInstant(2026, 8, 6, 8, 20)
        val staleFragmentStart = localInstant(2026, 8, 5, 23, 34)

        val range = sleepCleanupRange(sessionStart, sessionEnd, berlin)

        assertEquals(localInstant(2026, 8, 5, 12, 0), range.start)
        assertEquals(localInstant(2026, 8, 6, 12, 0), range.end)
        assertTrue(!staleFragmentStart.isBefore(range.start))
        assertTrue(staleFragmentStart.isBefore(range.end))
    }

    @Test
    fun cleanupRangeStartsAfterPreviousNightThatWokeAfterNoon() {
        val sessionStart = localInstant(2026, 8, 5, 23, 30)
        val sessionEnd = localInstant(2026, 8, 6, 7, 0)
        val previousWake = localInstant(2026, 8, 5, 14, 0)

        val range = sleepCleanupRange(sessionStart, sessionEnd, berlin, previousWake)

        assertEquals(previousWake.plusSeconds(1), range.start)
        assertEquals(localInstant(2026, 8, 6, 12, 0), range.end)
        // A morning wake is outside the window and changes nothing.
        val morning = sleepCleanupRange(
            sessionStart, sessionEnd, berlin, localInstant(2026, 8, 5, 7, 0),
        )
        assertEquals(localInstant(2026, 8, 5, 12, 0), morning.start)
    }

    @Test
    fun cleanupRangeEndsAtNextNightWhenThisOneWokeAfterNoon() {
        val sessionStart = localInstant(2026, 8, 9, 3, 0)
        val sessionEnd = localInstant(2026, 8, 9, 12, 30)
        val nextOnset = localInstant(2026, 8, 9, 23, 30)

        val range = sleepCleanupRange(sessionStart, sessionEnd, berlin, nextOnset = nextOnset)

        // Reaches back past the onset, to a record written with an earlier one.
        assertEquals(localInstant(2026, 8, 8, 12, 0), range.start)
        // Exclusive end: the next night's record starts exactly here.
        assertEquals(nextOnset, range.end)
        // An onset inside this night is not a separate night.
        val overlapping = sleepCleanupRange(
            sessionStart, sessionEnd, berlin, nextOnset = localInstant(2026, 8, 9, 12, 0),
        )
        assertEquals(localInstant(2026, 8, 10, 12, 0), overlapping.end)
    }

    @Test
    fun cleanupRangeUsesLocalNoonAcrossDstTransition() {
        val sessionStart = localInstant(2026, 10, 25, 1, 30)
        val sessionEnd = localInstant(2026, 10, 25, 9, 0)

        val range = sleepCleanupRange(sessionStart, sessionEnd, berlin)

        assertEquals(localInstant(2026, 10, 24, 12, 0), range.start)
        assertEquals(localInstant(2026, 10, 25, 12, 0), range.end)
        assertEquals(25, Duration.between(range.start, range.end).toHours())
    }

    @Test
    fun failedInsertKeepsTheOldNight() = runBlocking {
        val deleted = mutableListOf<String>()
        try {
            insertThenDeleteStale(
                listOf("old"),
                insert = { throw IllegalStateException("rate limited") },
                delete = { deleted += it },
            )
            fail("insert error should propagate")
        } catch (expected: IllegalStateException) {
        }
        assertFalse(
            insertThenDeleteStale(listOf("old"), insert = { false }, delete = { deleted += it }),
        )
        assertEquals(emptyList<String>(), deleted)

        assertTrue(
            insertThenDeleteStale(listOf("old"), insert = { true }, delete = { deleted += it }),
        )
        assertEquals(listOf("old"), deleted)
    }
}
