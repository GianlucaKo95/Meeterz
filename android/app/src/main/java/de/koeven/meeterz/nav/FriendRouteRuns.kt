package de.koeven.meeterz.nav

import com.mapbox.geojson.LineString
import de.koeven.meeterz.AppState
import de.koeven.meeterz.data.FriendRoute
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/**
 * Freundes-Routen für die Karten (wie iOS FriendRouteRuns, 08.12.): hinter dem Live-Standort des Freundes abgeschnitten
 * und in Abschnitte geteilt – wo seine Route auf meiner aktiven Route liegt, wird sie grün und liegt über meiner Linie.
 * Koordinaten wie in FriendRoute: [lng, lat].
 */
object FriendRouteRuns {
    data class Run(val coordinates: List<Pair<Double, Double>>, val shared: Boolean)
    data class Piece(val id: String, val friendId: String, val coordinates: List<Pair<Double, Double>>, val shared: Boolean)

    const val SHARED_COLOR = 0xFF2ED959.toInt()
    const val TOLERANCE = 30.0
    const val MIN_SHARED = 150.0

    private var cachedGrid: Pair<String, Grid>? = null

    /** Gemeinsame Stücke zuletzt (liegen oben) */
    fun pieces(routes: Collection<FriendRoute>): List<Piece> {
        val mine = myRouteGrid()
        val live = AppState.hub.positions.value
        val all = routes.flatMap { r ->
            val p = live[r.friendId]?.takeIf { it.ageSeconds < 10 * 60 }?.let { it.lng to it.lat }
            runs(r.coordinates, p, mine).mapIndexed { i, run -> Piece("${r.friendId}-$i", r.friendId, run.coordinates, run.shared) }
        }
        return all.filter { !it.shared } + all.filter { it.shared }
    }

    private fun myRouteGrid(): Grid? {
        val route = NavigationController.progress.value?.navigationRoute ?: return null
        cachedGrid?.let { if (it.first == route.id) return it.second }
        val geometry = route.directionsRoute.geometry() ?: return null
        val shape = LineString.fromPolyline(geometry, 6).coordinates().map { it.longitude() to it.latitude() }
        if (shape.size < 2) return null
        return Grid(shape).also { cachedGrid = route.id to it }
    }

    fun runs(friend: List<Pair<Double, Double>>, position: Pair<Double, Double>?, mine: Grid?): List<Run> {
        val c = trimmed(friend, position)
        if (c.size < 2) return emptyList()
        if (mine == null) return listOf(Run(c, false))
        val near = c.map { mine.distance(it) < TOLERANCE }
        val flags = BooleanArray(c.size - 1) { i ->
            near[i] && near[i + 1] && (meters(c[i], c[i + 1]) < 100 || mine.distance(mid(c[i], c[i + 1])) < TOLERANCE)
        }
        var i = 0
        while (i < flags.size) {
            if (!flags[i]) { i++; continue }
            var j = i; var length = 0.0
            while (j < flags.size && flags[j]) { length += meters(c[j], c[j + 1]); j++ }
            if (length < MIN_SHARED) for (k in i until j) flags[k] = false
            i = j
        }
        val out = mutableListOf<Run>()
        var start = 0
        for (k in 1..flags.size) if (k == flags.size || flags[k] != flags[start]) {
            // Gemeinsam: genau auf meiner Linie zeichnen statt ein paar Meter daneben (wie iOS, 21.12.)
            val piece = c.subList(start, k + 1)
            out += Run(if (flags[start]) mine.slice(piece.first(), piece.last()) else piece, flags[start]); start = k
        }
        return out
    }

    /** Route ab dem Standort des Freundes (Lot auf den nächsten Abschnitt); weiter als 500 m daneben: unverändert */
    fun trimmed(c: List<Pair<Double, Double>>, p: Pair<Double, Double>?): List<Pair<Double, Double>> {
        if (p == null || c.size < 2) return c
        val f = Frame(p.second)
        val q = f.xy(p)
        var bi = 0; var bt = 0.0; var bd = Double.MAX_VALUE
        for (i in 0 until c.size - 1) {
            val (t, d) = project(q, f.xy(c[i]), f.xy(c[i + 1]))
            if (d < bd) { bi = i; bt = t; bd = d }
        }
        if (bd >= 500) return c
        val a = c[bi]; val b = c[bi + 1]
        return listOf((a.first + (b.first - a.first) * bt) to (a.second + (b.second - a.second) * bt)) + c.subList(bi + 1, c.size)
    }

    class Frame(lat: Double) {
        private val mx = 111_320 * cos(Math.toRadians(lat))
        fun xy(c: Pair<Double, Double>) = c.first * mx to c.second * 111_320.0
    }

    fun project(q: Pair<Double, Double>, a: Pair<Double, Double>, b: Pair<Double, Double>): Pair<Double, Double> {
        val dx = b.first - a.first; val dy = b.second - a.second
        val l2 = dx * dx + dy * dy
        val t = if (l2 > 0) max(0.0, min(1.0, ((q.first - a.first) * dx + (q.second - a.second) * dy) / l2)) else 0.0
        return t to hypot(q.first - (a.first + t * dx), q.second - (a.second + t * dy))
    }

    fun meters(a: Pair<Double, Double>, b: Pair<Double, Double>): Double {
        val f = Frame(a.second); val p = f.xy(a); val q = f.xy(b)
        return hypot(p.first - q.first, p.second - q.second)
    }

    private fun mid(a: Pair<Double, Double>, b: Pair<Double, Double>) = (a.first + b.first) / 2 to (a.second + b.second) / 2

    /** Meine Route in 50-m-Zellen: Abstandsfrage schaut nur in die Nachbarzellen */
    class Grid(private val shape: List<Pair<Double, Double>>) {
        private val frame = Frame(shape[0].second)
        private val points = shape.map(frame::xy)
        private val cells = HashMap<Long, MutableList<Int>>()

        init {
            for (i in 0 until points.size - 1) {
                val a = points[i]; val b = points[i + 1]
                val steps = max(1, (hypot(b.first - a.first, b.second - a.second) / (SIZE / 2)).toInt())
                for (s in 0..steps) {
                    val t = s.toDouble() / steps
                    val list = cells.getOrPut(cell(a.first + (b.first - a.first) * t, a.second + (b.second - a.second) * t)) { mutableListOf() }
                    if (list.lastOrNull() != i) list += i
                }
            }
        }

        fun distance(c: Pair<Double, Double>): Double = locate(c).third

        /** Nächster Abschnitt i, Anteil t, Abstand (nur Nachbarzellen; nichts in der Nähe: i = -1) */
        private fun locate(c: Pair<Double, Double>): Triple<Int, Double, Double> {
            val q = frame.xy(c)
            val hx = floor(q.first / SIZE).toLong(); val hy = floor(q.second / SIZE).toLong()
            var best = Triple(-1, 0.0, Double.MAX_VALUE)
            for (dx in -1..1) for (dy in -1..1) cells[key(hx + dx, hy + dy)]?.forEach { i ->
                val (t, d) = project(q, points[i], points[i + 1])
                if (d < best.third) best = Triple(i, t, d)
            }
            return best
        }

        private fun foot(i: Int, t: Double): Pair<Double, Double> {
            val a = shape[i]; val b = shape[i + 1]
            return (a.first + (b.first - a.first) * t) to (a.second + (b.second - a.second) * t)
        }

        /** Das Stück meiner Route zwischen den Lotfußpunkten von a und b */
        fun slice(a: Pair<Double, Double>, b: Pair<Double, Double>): List<Pair<Double, Double>> {
            var p = locate(a); var q = locate(b)
            if (p.first < 0 || q.first < 0) return listOf(a, b)
            val reversed = q.first < p.first || (q.first == p.first && q.second < p.second)
            if (reversed) { val x = p; p = q; q = x }
            val inner = if (p.first < q.first) shape.subList(p.first + 1, q.first + 1) else emptyList()
            val out = listOf(foot(p.first, p.second)) + inner + listOf(foot(q.first, q.second))
            return if (reversed) out.reversed() else out
        }

        private fun cell(x: Double, y: Double) = key(floor(x / SIZE).toLong(), floor(y / SIZE).toLong())
        private fun key(x: Long, y: Long) = (x shl 32) xor (y and 0xFFFFFFFFL)

        private companion object { const val SIZE = 50.0 }
    }
}
