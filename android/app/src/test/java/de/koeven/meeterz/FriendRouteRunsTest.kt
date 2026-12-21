package de.koeven.meeterz

import de.koeven.meeterz.nav.FriendRouteRuns
import org.junit.Assert.assertEquals
import org.junit.Test

class FriendRouteRunsTest {
    /** Wie iOS: Nord-Stück nur des Freundes, Ost-Stück gemeinsam (grün); vor seinem Standort nichts mehr */
    @Test fun sharedAndTrimmed() {
        val friend = listOf(6.700 to 51.400, 6.700 to 51.409, 6.7144 to 51.409)
        val mine = FriendRouteRuns.Grid(listOf(6.6990 to 51.4091, 6.7150 to 51.4091, 6.7150 to 51.420))
        val runs = FriendRouteRuns.runs(friend, 6.7001 to 51.4045, mine)
        assertEquals(listOf(false, true), runs.map { it.shared })
        assertEquals(51.4045, runs[0].coordinates.first().second, 1e-4)
        // gemeinsames Stück genau auf meiner Linie
        assert(runs[1].coordinates.all { kotlin.math.abs(it.second - 51.4091) < 1e-7 })
    }

    @Test fun crossingStaysFriendColor() {
        val mine = FriendRouteRuns.Grid(listOf(6.690 to 51.405, 6.710 to 51.405))
        assertEquals(listOf(false), FriendRouteRuns.runs(listOf(6.700 to 51.400, 6.700 to 51.410), null, mine).map { it.shared })
    }
}

class PassedBetweenTest {
    @Test fun oncomingPassed() {
        assertEquals(true, de.koeven.meeterz.sound.passedBetween(51.405 to 6.70, 51.395 to 6.7003, 51.395 to 6.70, 51.405 to 6.7003, 30.0))
    }
    @Test fun parallelRoadNotPassed() {
        assertEquals(false, de.koeven.meeterz.sound.passedBetween(51.405 to 6.706, 51.395 to 6.706, 51.395 to 6.70, 51.405 to 6.70, 30.0))
    }
}
