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
        // Eigene Orte (Favoriten wie „Eltern“, Freunde): da weiß man, wo man parkt (wie iOS, 29.12.)
        val own = AppState.favorites.items.value.any { ChargePlanner.distance(it.lat, it.lng, destination.lat, destination.lng) < 150 } ||
            AppState.friends.value.any { f -> f.displayName == destination.name && AppState.hub.positions.value[f.friendId] != null }
        if (own) { Diag.log("Parken am Ziel: nicht angeboten (eigener Ort)"); return }
        AppState.scope.launch {
            val (lots, busy) = lots(destination.lat, destination.lng)
            // Nur an Orten von Interesse oder in der Innenstadt – in der Wohnstraße ist vor der Tür meist frei
            if (busy == null) { Diag.log("Parken am Ziel: nicht angeboten (weder Innenstadt noch Ort von Interesse)"); return@launch }
            val first = lots.firstOrNull()
            if (first == null || first.toDestination <= 60) {
                Diag.log("Parken am Ziel: " + if (lots.isEmpty()) "nichts gefunden" else "Ziel ist selbst ein Parkplatz")
                return@launch
            }
            Diag.log("Parken am Ziel: ${lots.size} angeboten ($busy)")
            offers.tryEmit(lots to destination)
        }
    }

    /** Parkmöglichkeiten und ob sich das Angebot lohnt ([busy]) – eine Abfrage */
    suspend fun lots(lat: Double, lng: Double): Pair<List<Lot>, String?> = runCatching {
        val around = "around:700,$lat,$lng"
        val body = http.get("https://overpass-api.de/api/interpreter") {
            parameter("data", """[out:json][timeout:8];(nwr($around)["amenity"="parking"]["parking"~"multi-storey|underground"];nwr($around)["amenity"="parking"]["name"];node(around:1500,$lat,$lng)["place"~"^(city|town)$"];nwr(around:60,$lat,$lng)["name"][~"^(shop|amenity|tourism|leisure)$"~"."];);out tags center 60;""")
            header("User-Agent", "Meeterz/1.0 (Android)")
        }.bodyAsText()
        val elements = json.parseToJsonElement(body).jsonObject["elements"]?.jsonArray.orEmpty().map { it.jsonObject }
        parse(elements, lat, lng) to busy(elements, lat, lng)
    }.getOrDefault(emptyList<Lot>() to null)

    /**
     * Lohnt ein Parkangebot? Innenstadt (Stadtmitte ≤ 1,5 km, Kleinstadt ≤ 800 m) oder ein Ort von Interesse am Ziel
     * (Geschäft, Lokal, Museum … ≤ 60 m). Sonst null – Wohnstraße (getestet, wie iOS)
     */
    fun busy(elements: List<JsonObject>, lat: Double, lng: Double): String? {
        for (e in elements) {
            val tags = e["tags"] as? JsonObject ?: continue
            fun tag(k: String) = tags[k]?.jsonPrimitive?.contentOrNull
            val p = (e["center"] as? JsonObject) ?: e
            val pLat = p["lat"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: continue
            val pLng = p["lon"]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull() ?: continue
            val d = ChargePlanner.distance(pLat, pLng, lat, lng)
            val place = tag("place")
            if (place != null && d <= (if (place == "city") 1_500.0 else 800.0)) return "Innenstadt ${tag("name").orEmpty()}"
            val name = tag("name")
            if (tag("amenity") != "parking" && d <= 60 && name != null &&
                (tag("shop") != null || tag("amenity") != null || tag("tourism") != null || tag("leisure") != null)) return "Ort von Interesse: $name"
        }
        return null
    }

    /** Overpass-Elemente → Parkplätze (getestet): nur öffentlich zugängliche, nach Entfernung zum Ziel, höchstens 6 */
    fun parse(elements: List<JsonObject>, lat: Double, lng: Double): List<Lot> {
        val lots = mutableListOf<Lot>()
        for (e in elements) {
            val tags = e["tags"] as? JsonObject ?: JsonObject(emptyMap())
            fun tag(k: String) = tags[k]?.jsonPrimitive?.contentOrNull
            if (tag("amenity") != "parking") continue   // Innenstadt/Ort von Interesse aus derselben Abfrage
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
