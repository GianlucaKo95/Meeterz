package de.koeven.meeterz

import de.koeven.meeterz.nav.RouteVariety
import org.junit.Assert.assertEquals
import org.junit.Test

/** Wie iOS RouteViaTests: „Über A 59“ / „Über A 3“ / „Über B 8“ */
class RouteViaTest {
    private fun p(code: String?, km: Double, name: String? = null) = RouteVariety.RoadPiece(listOfNotNull(code), name, km * 1000)

    @Test fun eachRouteGetsItsOwnRoad() {
        val a59 = listOf(p(null, 1.0, "Hauptstraße"), p("A 59", 18.0), p("A 40", 6.0))
        val a3 = listOf(p(null, 1.0, "Hauptstraße"), p("A 3", 15.0), p("E 35", 2.0), p("A 40", 6.0))
        val land = listOf(p(null, 1.0, "Hauptstraße"), p("B 8", 14.0), p(null, 4.0, "Ruhrorter Straße"))
        assertEquals(listOf("A 59", "A 3", "B 8"), RouteVariety.via(listOf(a59, a3, land)))
    }

    @Test fun nothingWhenRoutesShareTheirRoads() {
        assertEquals(listOf("Ring", null), RouteVariety.via(listOf(listOf(p("A 59", 18.0), p(null, 2.5, "Ring")), listOf(p("A 59", 17.0), p(null, 0.5, "Allee")))))
    }
}
