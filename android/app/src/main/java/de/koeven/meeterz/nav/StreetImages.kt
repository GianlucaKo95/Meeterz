package de.koeven.meeterz.nav

import de.koeven.meeterz.BuildConfig
import de.koeven.meeterz.ev.ChargePlanner
import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.request.get
import io.ktor.client.request.parameter
import io.ktor.client.statement.bodyAsText
import io.ktor.client.statement.readRawBytes
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Straßenbild am Ziel über Mapillary (Gegenstück zu Apple Look Around auf iOS, CC BY-SA). Gesucht wird an der Zufahrt
 * der Adresse (PlaceSearch.access), damit man bei Hinterhöfen die Einfahrt sieht. Ohne Token: nichts.
 */
object StreetImages {
    class Image(val id: String, val bitmap: android.graphics.Bitmap)

    private val http by lazy { HttpClient(OkHttp) }
    private val json = Json { ignoreUnknownKeys = true }
    private val cache = java.util.concurrent.ConcurrentHashMap<String, java.util.Optional<Image>>()

    suspend fun near(lat: Double, lng: Double, address: String?): Image? {
        if (BuildConfig.MAPILLARY_TOKEN.isBlank()) return null
        val key = "%.5f,%.5f".format(java.util.Locale.US, lat, lng)
        cache[key]?.let { return it.orElse(null) }
        val spot = PlaceSearch.access(lat, lng, address)
        val sLat = spot?.latitude() ?: lat
        val sLng = spot?.longitude() ?: lng
        val d = 0.0006   // ~60 m
        val image = runCatching {
            val body = http.get("https://graph.mapillary.com/images") {
                parameter("access_token", BuildConfig.MAPILLARY_TOKEN)
                parameter("fields", "id,thumb_1024_url,computed_geometry")
                parameter("bbox", "${sLng - d},${sLat - d},${sLng + d},${sLat + d}")
                parameter("limit", 30)
            }.bodyAsText()
            val best = json.parseToJsonElement(body).jsonObject["data"]?.jsonArray.orEmpty().mapNotNull { e ->
                val o = e.jsonObject
                val url = o["thumb_1024_url"]?.jsonPrimitive?.content ?: return@mapNotNull null
                val c = o["computed_geometry"]?.jsonObject?.get("coordinates")?.jsonArray ?: return@mapNotNull null
                Triple(o["id"]!!.jsonPrimitive.content, url, ChargePlanner.distance(sLat, sLng, c[1].jsonPrimitive.double, c[0].jsonPrimitive.double))
            }.minByOrNull { it.third } ?: return@runCatching null
            val bytes = http.get(best.second).readRawBytes()
            android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let { Image(best.first, it) }
        }.getOrNull()
        cache[key] = java.util.Optional.ofNullable(image)
        return image
    }
}
