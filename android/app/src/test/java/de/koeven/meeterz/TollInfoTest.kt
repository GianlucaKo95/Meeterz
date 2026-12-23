package de.koeven.meeterz

import de.koeven.meeterz.nav.TollInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Wie iOS TollInfoTests */
class TollInfoTest {
    private fun p(c: String?, km: Double, motorway: Boolean = false, toll: Boolean = false) = TollInfo.Piece(c, km * 1000, motorway, toll)

    @Test fun vignetteOnlyOnMotorway() {
        assertEquals(TollInfo.Summary(listOf("CH"), 0.0),
            TollInfo.summarize(listOf(p("DE", 300.0, motorway = true), p("AT", 20.0), p("CH", 80.0, motorway = true))))
    }

    @Test fun tollOutsideVignetteCountries() {
        assertEquals(TollInfo.Summary(listOf("AT"), 120_000.0),
            TollInfo.summarize(listOf(p("AT", 50.0, true, true), p("FR", 120.0, true, true), p("FR", 30.0))))
    }

    @Test fun nothingInGermany() { assertNull(TollInfo.summarize(listOf(p("DE", 500.0, motorway = true)))) }
}
