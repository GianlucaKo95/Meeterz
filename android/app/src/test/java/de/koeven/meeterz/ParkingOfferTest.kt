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
}
