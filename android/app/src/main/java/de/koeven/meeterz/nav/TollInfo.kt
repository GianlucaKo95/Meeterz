package de.koeven.meeterz.nav

import com.mapbox.api.directions.v5.models.DirectionsRoute
import de.koeven.meeterz.tr

/**
 * Vignetten und Maut auf der Route (wie iOS TollInfo): Vignettenpflicht je Land, wenn die Route dort Autobahn fährt,
 * mit Link zum offiziellen Shop; dazu Kilometer auf mautpflichtigen Straßen in Ländern mit Streckenmaut.
 */
object TollInfo {
    val vignetteShops = mapOf(
        "AT" to "https://shop.asfinag.at",
        "CH" to "https://via.admin.ch",
        "SI" to "https://evinjeta.dars.si",
        "CZ" to "https://edalnice.cz",
        "SK" to "https://eznamka.sk",
        "HU" to "https://ematrica.nemzetiutdij.hu",
        "RO" to "https://www.erovinieta.ro",
        "BG" to "https://web.bgtoll.bg",
    )

    data class Piece(val country: String?, val meters: Double, val motorway: Boolean, val toll: Boolean)
    data class Summary(val vignettes: List<String>, val tollMeters: Double)

    /** Reine Auswertung (getestet): Vignette ab 1 km Autobahn im Land, Maut ab 1 km */
    fun summarize(pieces: List<Piece>): Summary? {
        val motorway = mutableMapOf<String, Double>()
        val order = mutableListOf<String>()
        var toll = 0.0
        for (p in pieces) {
            val c = p.country?.uppercase()
            if (c == null) { if (p.toll) toll += p.meters; continue }
            if (vignetteShops.containsKey(c)) {
                if (p.motorway) { motorway[c] = (motorway[c] ?: 0.0) + p.meters; if (c !in order) order += c }
            } else if (p.toll) toll += p.meters
        }
        val vignettes = order.filter { (motorway[it] ?: 0.0) >= 1000 }
        val tollMeters = if (toll >= 1000) toll else 0.0
        return if (vignettes.isEmpty() && tollMeters == 0.0) null else Summary(vignettes, tollMeters)
    }

    fun summary(route: DirectionsRoute): Summary? {
        val pieces = mutableListOf<Piece>()
        for (leg in route.legs().orEmpty()) {
            val admins = leg.admins().orEmpty()
            for (step in leg.steps().orEmpty()) {
                val crossings = step.intersections().orEmpty()
                if (crossings.isEmpty()) continue
                val share = step.distance() / crossings.size
                for (x in crossings) {
                    val classes = x.classes().orEmpty()
                    val country = x.adminIndex()?.let { admins.getOrNull(it)?.countryCode() }
                    pieces += Piece(country, share, "motorway" in classes, "toll" in classes)
                }
            }
        }
        return summarize(pieces)
    }

    fun countryName(code: String): String = java.util.Locale("", code).displayCountry.ifEmpty { code }

    fun text(s: Summary): String = listOfNotNull(
        s.vignettes.takeIf { it.isNotEmpty() }?.let { tr("Vignette nötig: %@", it.joinToString(", ") { c -> countryName(c) }) },
        s.tollMeters.takeIf { it > 0 }?.let { tr("Maut auf %lld km", Math.round(it / 1000)) },
    ).joinToString(" · ")
}
