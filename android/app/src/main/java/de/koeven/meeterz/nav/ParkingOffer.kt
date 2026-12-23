package de.koeven.meeterz.nav

import com.mapbox.navigation.base.trip.model.RouteProgress
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import de.koeven.meeterz.ev.ChargePlanner
import de.koeven.meeterz.tr
import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.parameter
import io.ktor.client.statement.bodyAsText
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Parken am Ziel (wie iOS ParkingOffer): ~1,5 km vor dem Ziel Parkhäuser, Tiefgaragen und benannte Parkplätze im
 * Umkreis von 700 m aus OpenStreetMap anbieten. Gewählt wird das Parkhaus neues Ziel; die eigentliche Adresse bleibt
 * für den Fußweg danach (WalkOn). Einmal je Fahrt, nur im Auto.
 * ponytail: OSM ohne Belegung – freie Plätze bräuchten Mobilithek-Abos auf die Parkdaten der Städte.
 */
object ParkingOffer {
    data class Lot(val name: String, val lat: Double, val lng: Double, val kind: String, val fee: Boolean?, val toDestination: Double)

    /** Angebot an Android Auto: Parkmöglichkeiten und eigentliches Ziel */
    val offers = MutableSharedFlow<Pair<List<Lot>, NavigationController.Destination>>(extraBufferCapacity = 1)

    private val http by lazy { HttpClient(OkHttp) }
    private val json = Json { ignoreUnknownKeys = true }
    @Volatile private var offered = false

    fun reset() { offered = false }

    fun check(progress: RouteProgress, destination: NavigationController.Destination) {
        if (offered || !NavigationController.carConnected) return
        if (progress.distanceRemaining >= 1_500 || progress.distanceRemaining <= 300) return
        val profile = progress.navigationRoute.directionsRoute.routeOptions()?.profile().orEmpty()
        if (!profile.contains("driving")) return
        offered = true
        AppState.scope.launch {
            val lots = lots(destination.lat, destination.lng)
            val first = lots.firstOrNull()
            if (first == null || first.toDestination <= 60) {
                Diag.log("Parken am Ziel: " + if (lots.isEmpty()) "nichts gefunden" else "Ziel ist selbst ein Parkplatz")
                return@launch
            }
            Diag.log("Parken am Ziel: ${lots.size} angeboten")
            offers.tryEmit(lots to destination)
        }
    }

    suspend fun lots(lat: Double, lng: Double): List<Lot> = runCatching {
        val around = "around:700,$lat,$lng"
        val body = http.get("https://overpass-api.de/api/interpreter") {
            parameter("data", """[out:json][timeout:8];(nwr($around)["amenity"="parking"]["parking"~"multi-storey|underground"];nwr($around)["amenity"="parking"]["name"];);out tags center 40;""")
            header("User-Agent", "Meeterz/1.0 (Android)")
        }.bodyAsText()
        parse(json.parseToJsonElement(body).jsonObject["elements"]?.jsonArray.orEmpty().map { it.jsonObject }, lat, lng)
    }.getOrDefault(emptyList())

    /** Overpass-Elemente → Parkplätze (getestet): nur öffentlich zugängliche, nach Entfernung zum Ziel, höchstens 6 */
    fun parse(elements: List<JsonObject>, lat: Double, lng: Double): List<Lot> {
        val lots = mutableListOf<Lot>()
        for (e in elements) {
            val tags = e["tags"] as? JsonObject ?: JsonObject(emptyMap())
            fun tag(k: String) = tags[k]?.jsonPrimitive?.contentOrNull
            if (tag("access") in setOf("private", "no", "customers", "permit", "delivery")) continue
            val p = (e["center"] as? JsonObject) ?: e
            val pLat = p["lat"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: continue
            val pLng = p["lon"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: continue
            val kind = when (tag("parking")) { "multi-storey" -> tr("Parkhaus"); "underground" -> tr("Tiefgarage"); else -> tr("Parkplatz") }
            if (lots.any { ChargePlanner.distance(it.lat, it.lng, pLat, pLng) < 40 }) continue
            lots += Lot(tag("name") ?: kind, pLat, pLng, kind, tag("fee")?.let { it != "no" }, ChargePlanner.distance(pLat, pLng, lat, lng))
        }
        return lots.sortedBy { it.toDestination }.take(6)
    }
}
