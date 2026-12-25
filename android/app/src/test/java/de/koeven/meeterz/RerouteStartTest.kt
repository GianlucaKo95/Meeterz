package de.koeven.meeterz

import de.koeven.meeterz.nav.RerouteStart
import de.koeven.meeterz.nav.SpokenDistance
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Wie iOS RerouteStartTests */
class RerouteStartTest {
    @Test fun dropsDepartSentenceAfterReroute() {
        assertEquals("In 300 Metern leicht nach links auf Am Nellenberg abbiegen.",
            RerouteStart.trim("Auf Heinrich-Kerlen-Straße Richtung Nordwesten fahren. Dann, in 300 Metern, Leicht nach links auf Am Nellenberg abbiegen."))
        assertEquals("", RerouteStart.trim("Auf Gartenstraße Richtung Nordosten fahren."))
        assertEquals("Rechts auf Taubenstraße abbiegen.", RerouteStart.trim("Auf Gartenstraße Richtung Westen fahren. Dann Rechts auf Taubenstraße abbiegen."))
        assertNull(RerouteStart.trim("Am Ende der Straße links abbiegen auf Südstraße"))
    }

    @Test fun roughKilometres() {
        assertEquals("In ungefähr 4 Kilometern rechts abbiegen.", SpokenDistance.actual("In 3,5 Kilometern rechts abbiegen.", 3_480.0))
        assertEquals("Ungefähr 7 Kilometer weiter der Route folgen.", SpokenDistance.actual("7 Kilometer weiter der Route folgen.", 7_300.0))
        assertEquals("In 1,5 Kilometern rechts abbiegen.", SpokenDistance.actual("In 1,5 Kilometern rechts abbiegen.", 1_500.0))
        assertEquals("In 4 Kilometern rechts abbiegen.", SpokenDistance.actual("In 4 Kilometern rechts abbiegen.", 4_000.0))
    }
}
