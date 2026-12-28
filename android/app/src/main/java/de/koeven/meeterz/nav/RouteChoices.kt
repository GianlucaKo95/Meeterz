package de.koeven.meeterz.nav

import de.koeven.meeterz.tr
import com.mapbox.api.directions.v5.models.DirectionsRoute
import com.mapbox.navigation.base.route.NavigationRoute
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Routenoptionen (wie RoutePreferences.swift): Maut, Autobahnen, Fähren meiden. Gilt für jede Routenberechnung
 * und für Neuberechnungen unterwegs (Mapbox übernimmt die Optionen der laufenden Route).
 */
object RoutePreferences {
    enum class Option(val key: String, val title: String, val shortTitle: String, val exclude: String) {
        TOLLS("tolls", tr("Maut meiden"), tr("ohne Maut"), "toll"),
        MOTORWAYS("motorways", tr("Autobahnen meiden"), tr("ohne Autobahn"), "motorway"),
        FERRIES("ferries", tr("Fähren meiden"), tr("ohne Fähre"), "ferry"),
    }

    private fun prefs() = AppState.appContextOrNull()?.getSharedPreferences("app", 0)
    fun isOn(o: Option) = prefs()?.getBoolean("route.avoid.${o.key}", false) == true
    fun set(o: Option, on: Boolean) {
        prefs()?.edit()?.putBoolean("route.avoid.${o.key}", on)?.apply()
        Diag.log("Routenoption: ${o.title} ${if (on) "an" else "aus"}")
    }
    val active get() = Option.entries.filter(::isOn)
    /** Für RouteOptions.exclude – null = nichts meiden */
    val exclude get() = active.takeIf { it.isNotEmpty() }?.joinToString(",") { it.exclude }
    /** „ohne Maut, ohne Fähre“ */
    val summary get() = active.takeIf { it.isNotEmpty() }?.joinToString(", ") { it.shortTitle }
}

/**
 * Bis zu drei Routen zur Wahl nach festen Kriterien (wie RouteVariety.swift): Schnellste, Kürzeste, Ohne Autobahn.
 * Mapbox liefert oft nur eine Alternative – darum eine zweite Anfrage ohne Autobahnen, aus allen Kandidaten werden drei gewählt.
 */
object RouteVariety {
    enum class Kind(val label: String) { FASTEST(tr("Schnellste")), SHORTEST(tr("Kürzeste")), NO_MOTORWAY(tr("Ohne Autobahn")), OTHER(tr("Alternative")) }

    /** Bis zu dieser Länge der schnellsten Route wird „Ohne Autobahn“ angefragt */
    const val MAX_DISTANCE_NO_MOTORWAY = 150_000.0

    fun shouldWiden(fastest: DirectionsRoute) =
        RoutePreferences.Option.MOTORWAYS !in RoutePreferences.active && usesMotorway(fastest) && fastest.distance() <= MAX_DISTANCE_NO_MOTORWAY

    /** Schnellste + bis zu zwei weitere aus Mapbox' Alternativen und der Route ohne Autobahn */
    fun pick(routes: List<NavigationRoute>, extra: NavigationRoute?): List<NavigationRoute> {
        val fastest = routes.firstOrNull() ?: return routes
        val f = fastest.directionsRoute
        // Was Mapbox angeboten hat – erste = Mapbox' schnellste (wie iOS, 27.12.)
        Diag.log("Routen von Mapbox: " + (routes + listOfNotNull(extra)).mapIndexed { i, r ->
            "${i + 1}: ${Math.round(r.directionsRoute.duration() / 60)} Min., ${"%.1f".format(r.directionsRoute.distance() / 1000)} km"
        }.joinToString(" · "))
        val candidates = (routes.drop(1) + listOfNotNull(extra))
            .filter { !same(it.directionsRoute, f) && reasonable(it.directionsRoute, f) }
            .fold(mutableListOf<NavigationRoute>()) { acc, c -> if (acc.none { same(it.directionsRoute, c.directionsRoute) }) acc += c; acc }
        val picked = mutableListOf<NavigationRoute>()
        candidates.minByOrNull { it.directionsRoute.distance() }?.takeIf { it.directionsRoute.distance() < f.distance() * 0.97 }?.let { picked += it }
        if (extra != null && extra in candidates && extra !in picked) picked += extra
        for (c in candidates.sortedBy { it.directionsRoute.duration() }) if (picked.size < 2 && c !in picked) picked += c
        val all = listOf(fastest) + picked
        Diag.log("Routenauswahl: ${all.size} Routen (${all.indices.joinToString { label(it, all) }})")
        return all
    }

    fun kind(index: Int, all: List<NavigationRoute>): Kind {
        if (index <= 0 || index >= all.size) return Kind.FASTEST
        val first = all[0].directionsRoute
        val route = all[index].directionsRoute
        val shortest = (1 until all.size).minByOrNull { all[it].directionsRoute.distance() }
        if (shortest == index && route.distance() < first.distance() * 0.97) return Kind.SHORTEST
        // Mapbox meidet Autobahnen nur weitgehend – höchstens 5 % der Strecke zählt als „ohne“
        if (motorwayShare(first) > 0.2 && motorwayShare(route) <= 0.05) return Kind.NO_MOTORWAY
        return Kind.OTHER
    }

    fun label(index: Int, all: List<NavigationRoute>) = kind(index, all).let { if (it == Kind.OTHER) tr("Alternative %lld", index) else it.label }

    /** Ein befahrenes Stück: Straßennummern, Name, Länge (wie iOS) */
    data class RoadPiece(val codes: List<String>, val name: String?, val distance: Double)

    fun pieces(r: DirectionsRoute) = r.legs().orEmpty().flatMap { it.steps().orEmpty() }.map { s ->
        RoadPiece(s.ref().orEmpty().split(";").map { it.trim() }.filter { it.isNotEmpty() }, s.name(), s.distance())
    }

    /** „Über A 59“ je Route (oder null) – woran sich die Routen unterscheiden (wie iOS, 15.12.) */
    fun via(index: Int, all: List<NavigationRoute>): String? =
        if (all.size < 2 || index !in all.indices) null else via(all.map { pieces(it.directionsRoute) })[index]?.let { tr("Über %@", it) }

    /**
     * Je Route die Straße, die sie von den anderen unterscheidet: die meisten Kilometer auf einer Straße, die die anderen
     * Routen nicht oder kaum (unter 1 km bzw. 20 % davon) befahren. Autobahn vor Bundesstraße vor anderer Nummer vor
     * Straßenname; mindestens 3 km (Name 2 km). Unklar → nichts.
     */
    fun via(routes: List<List<RoadPiece>>): List<String?> {
        data class Road(val display: String, val rank: Int, var meters: Double)
        val totals = routes.map { pieces ->
            val roads = mutableMapOf<String, Road>()
            for (piece in pieces) {
                val codes = piece.codes.map { it.trim() }.filter { it.isNotEmpty() }
                val code = codes.firstOrNull { it.startsWith("A") } ?: codes.firstOrNull { !it.startsWith("E") } ?: codes.firstOrNull()
                val (display, rank) = when {
                    code != null -> code to (if (code.startsWith("A") || code.startsWith("E")) 0 else if (code.startsWith("B")) 1 else 2)
                    !piece.name.isNullOrBlank() -> piece.name.trim() to 3
                    else -> continue
                }
                roads.getOrPut(display.replace(" ", "").lowercase()) { Road(display, rank, 0.0) }.meters += piece.distance
            }
            roads
        }
        return totals.indices.map { i ->
            totals[i].filter { (key, road) ->
                road.meters >= (if (road.rank == 3) 2000.0 else 3000.0) &&
                    totals.indices.all { j -> j == i || (totals[j][key]?.meters ?: 0.0) < max(1000.0, road.meters * 0.2) }
            }.values.minWithOrNull(compareBy<Road> { it.rank }.thenByDescending { it.meters })?.display
        }
    }

    /** Höchstens 25 % länger unterwegs, mindestens aber 15 Min. Spielraum */
    private fun reasonable(r: DirectionsRoute, fastest: DirectionsRoute) = r.duration() <= max(fastest.duration() * 1.25, fastest.duration() + 900)

    private fun motorwayOf(r: DirectionsRoute) = r.legs().orEmpty().flatMap { it.steps().orEmpty() }
        .filter { s -> s.intersections().orEmpty().any { it.classes()?.contains("motorway") == true } }

    fun usesMotorway(r: DirectionsRoute) = motorwayOf(r).isNotEmpty()
    fun motorwayShare(r: DirectionsRoute) = if (r.distance() <= 0) 0.0 else min(motorwayOf(r).sumOf { it.distance() } / r.distance(), 1.0)

    /** Praktisch dieselbe Strecke (Länge und Fahrzeit je höchstens 2 % auseinander) */
    private fun same(a: DirectionsRoute, b: DirectionsRoute) =
        abs(a.distance() - b.distance()) <= max(a.distance(), b.distance()) * 0.02 &&
            abs(a.duration() - b.duration()) <= max(a.duration(), b.duration()) * 0.02
}
