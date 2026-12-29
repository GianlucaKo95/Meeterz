package de.koeven.meeterz

import de.koeven.meeterz.nav.ParkingOffer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Wie iOS ParkingOfferTests */
class ParkingOfferTest {
    @Test fun publicLotsSortedAndDeduplicated() {
        val elements = Json.parseToJsonElement("""[
          {"lat":51.4330,"lon":6.7600,"tags":{"amenity":"parking","parking":"multi-storey","name":"P2 City","fee":"yes"}},
          {"center":{"lat":51.4331,"lon":6.7601},"tags":{"amenity":"parking","name":"P2 City"}},
          {"lat":51.4310,"lon":6.7600,"tags":{"amenity":"parking","parking":"underground"}},
          {"lat":51.4305,"lon":6.7600,"tags":{"amenity":"parking","name":"Mitarbeiter","access":"private"}}
        ]""").jsonArray.map { it.jsonObject }
        val lots = ParkingOffer.parse(elements, 51.4300, 6.7600)
        assertEquals(listOf("Tiefgarage", "P2 City"), lots.map { it.name })
        assertEquals(true, lots[1].fee)
        assertNull(lots[0].fee)
    }

    /** Parkangebot nur in der Innenstadt oder an einem Ort von Interesse – nicht in der Wohnstraße (wie iOS, 29.12.) */
    @Test fun busyOnlyDowntownOrPointOfInterest() {
        fun el(s: String) = Json.parseToJsonElement(s).jsonObject
        val lot = el("""{"lat":51.4330,"lon":6.7600,"tags":{"amenity":"parking","name":"P2"}}""")
        assertNull(ParkingOffer.busy(listOf(lot), 51.4300, 6.7600))
        val city = el("""{"lat":51.4390,"lon":6.7600,"tags":{"place":"city","name":"Duisburg"}}""")
        assertEquals("Innenstadt Duisburg", ParkingOffer.busy(listOf(lot, city), 51.4300, 6.7600))
        val town = el("""{"lat":51.4390,"lon":6.7600,"tags":{"place":"town","name":"Moers"}}""")
        assertNull(ParkingOffer.busy(listOf(town), 51.4300, 6.7600))
        val cafe = el("""{"lat":51.4302,"lon":6.7600,"tags":{"amenity":"cafe","name":"Café Ella"}}""")
        assertEquals("Ort von Interesse: Café Ella", ParkingOffer.busy(listOf(cafe), 51.4300, 6.7600))
    }
}
