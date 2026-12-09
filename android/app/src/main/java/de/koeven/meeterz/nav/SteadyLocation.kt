package de.koeven.meeterz.nav

import android.os.Looper
import com.mapbox.bindgen.Expected
import com.mapbox.bindgen.ExpectedFactory
import com.mapbox.common.location.DeviceLocationProvider
import com.mapbox.common.location.DeviceLocationProviderFactory
import com.mapbox.common.location.DeviceLocationProviderType
import com.mapbox.common.location.ExtendedLocationProviderParameters
import com.mapbox.common.location.Location
import com.mapbox.common.location.LocationError
import com.mapbox.common.location.LocationObserver
import com.mapbox.common.location.LocationServiceFactory
import de.koeven.meeterz.Diag
import de.koeven.meeterz.ev.ChargePlanner
import java.util.concurrent.ConcurrentHashMap

/**
 * Live-Standort für die Navigation mit Plausibilitätsprüfung (wie iOS SteadyLocation): Steht man an der Ampel und
 * das GPS springt durch Spiegelungen 20–50 m weg, rechnete die Navigation immer wieder neu (21.11.). Ein Sprung,
 * der schneller wäre als das Auto fährt, wird verworfen – die letzte gute Position gilt weiter. Bleibt der neue Ort
 * länger als 10 s bestehen, war es keine Störung, dann wird er übernommen. Dazu: im Stand Position und Richtung
 * fest, Messungen hinter der Fahrtrichtung und Nachzügler verworfen, langsam die letzte verlässliche Richtung.
 */
object SteadyLocation {
    /** Für `LocationOptions.Builder().locationProviderFactory(factory, MIXED)` – liefert nur echte Orte */
    val factory = DeviceLocationProviderFactory { request ->
        val inner: Expected<LocationError, DeviceLocationProvider> = LocationServiceFactory.getOrCreate().getDeviceLocationProvider(
            ExtendedLocationProviderParameters.Builder().deviceLocationProviderType(DeviceLocationProviderType.BEST).build(), request)
        inner.value?.let { ExpectedFactory.createValue<LocationError, DeviceLocationProvider>(Provider(it)) } ?: inner
    }

    /** Weiter als das Auto in der Zeit fahren kann (Tempo + 8 m/s Spielraum, mindestens 15 m) = Störung */
    fun plausible(distance: Double, seconds: Double, speed: Double): Boolean =
        distance <= maxOf(15.0, (maxOf(speed, 0.0) + 8) * maxOf(seconds, 0.5))

    /** Unterschied zweier Richtungen in Grad (0–180) */
    fun angle(a: Double, b: Double): Double = Math.abs(((a - b + 540) % 360) - 180)

    /** Liegt der neue Ort hinter dem alten, obwohl man vorwärts fährt? (wie iOS) */
    fun behind(lastLat: Double, lastLng: Double, lat: Double, lng: Double, course: Double): Boolean {
        val dLat = lat - lastLat
        val dLng = (lng - lastLng) * Math.cos(Math.toRadians(lastLat))
        val bearing = (Math.toDegrees(Math.atan2(dLng, dLat)) + 360) % 360
        return angle(bearing, course) > 120
    }

    private var accepted: Location? = null
    private var heldSince = 0L
    /** Letzte verlässliche Fahrtrichtung (aus einer Messung in Fahrt) */
    private var goodCourse: Double? = null

    // ---- Tunnel (wie iOS, 09.12.): kein Empfang auf einem Tunnel der Route → mit letztem Tempo die Route entlang ----
    private val observers = java.util.concurrent.CopyOnWriteArraySet<LocationObserver>()
    private val handler = android.os.Handler(Looper.getMainLooper())
    private var tunnel: Triple<Double, Long, Double>? = null   // gefahrene Strecke, Start (ms), Tempo m/s
    private var tunnelShape: com.mapbox.geojson.LineString? = null
    private var goodSpeed: Pair<Double, Long>? = null

    private fun inTunnel(): Boolean {
        val p = NavigationController.progress.value ?: return false
        return p.upcomingRoadObjects.any {
            it.roadObject.objectType == com.mapbox.navigation.base.trip.model.roadobject.RoadObjectType.TUNNEL &&
                (it.distanceToStart ?: 0.0) < 150 && (it.distanceToStart ?: 0.0) + (it.roadObject.length ?: 0.0) > -50
        }
    }

    private val tick = object : Runnable {
        override fun run() {
            val t = tunnel ?: return
            val shape = tunnelShape ?: return endTunnel("ohne Route")
            val elapsed = (System.currentTimeMillis() - t.second) / 1000.0
            if (elapsed > 15 * 60) return endTunnel("nach 15 Min.")
            if (elapsed > 30 && !inTunnel()) return endTunnel("Tunnel zu Ende")
            val d = t.first + t.third * elapsed
            if (d >= com.mapbox.turf.TurfMeasurement.length(shape, com.mapbox.turf.TurfConstants.UNIT_METERS)) return endTunnel("Routenende")
            val here = com.mapbox.turf.TurfMeasurement.along(shape, d, com.mapbox.turf.TurfConstants.UNIT_METERS)
            val ahead = com.mapbox.turf.TurfMeasurement.along(shape, d + 10, com.mapbox.turf.TurfConstants.UNIT_METERS)
            val loc = Location.Builder().latitude(here.latitude()).longitude(here.longitude())
                .timestamp(System.currentTimeMillis()).monotonicTimestamp(android.os.SystemClock.elapsedRealtimeNanos())
                .speed(t.third).speedAccuracy(1.0).horizontalAccuracy(8.0)
                .bearing((com.mapbox.turf.TurfMeasurement.bearing(here, ahead) + 360) % 360).bearingAccuracy(5.0).build()
            synchronized(this@SteadyLocation) { accepted = loc }
            observers.forEach { it.onLocationUpdateReceived(listOf(loc)) }
            handler.postDelayed(this, 1000)
        }
    }

    private fun startTunnel(speed: Double) {
        val p = NavigationController.progress.value ?: return
        val geometry = p.navigationRoute.directionsRoute.geometry() ?: return
        tunnelShape = com.mapbox.geojson.LineString.fromPolyline(geometry, 6)
        tunnel = Triple(p.distanceTraveled.toDouble(), System.currentTimeMillis(), speed)
        Diag.log("Tunnel: kein Empfang – fahre mit ${(speed * 3.6).toInt()} km/h auf der Route weiter")
        handler.post(tick)
    }

    private fun endTunnel(why: String) {
        if (tunnel == null) return
        handler.removeCallbacks(tick)
        tunnel = null; tunnelShape = null; goodSpeed = null
        Diag.log("Tunnel: Koppelnavigation beendet ($why)")
    }

    @Synchronized
    private fun filtered(location: Location): Location? {
        val speed = location.speed ?: -1.0
        val acc = location.horizontalAccuracy ?: 999.0
        val good = acc <= 25 && speed >= 0
        if (tunnel != null) {
            // Wieder Empfang: guter Ort in Fahrt beendet die Koppelnavigation – direkt übernehmen
            if (!good || speed <= 2) return null
            handler.removeCallbacks(tick)
            tunnel = null; tunnelShape = null; goodSpeed = null
            Diag.log("Tunnel: Koppelnavigation beendet (wieder Empfang, ±${acc.toInt()} m)")
            accepted = location; heldSince = 0L
            return location
        }
        if (good && speed > 5) goodSpeed = speed to System.currentTimeMillis()
        val gs = goodSpeed
        val lost = acc > 40 || (speed >= 0 && speed < 1 && (gs?.first ?: 0.0) > 8)
        if (lost && gs != null && System.currentTimeMillis() - gs.second < 20_000 && inTunnel()) {
            tunnel = Triple(0.0, 0L, 0.0)   // sofort sperren, Start auf dem Hauptthread
            handler.post { tunnel = null; startTunnel(gs.first) }
            return null
        }
        // Richtung nur aus Fahrt mit sicherer Richtung merken – langsam ist die GPS-Richtung Zufall
        val bearing = location.bearing
        // Ab ~5 km/h mit genauer Richtung, sonst aus der Bewegung selbst – beim Wenden dreht der Pfeil sofort mit (wie iOS, 09.12.)
        val prev = accepted
        val bAcc = location.bearingAccuracy
        if (bearing != null && ((bAcc != null && speed >= 1.5 && bAcc <= 20) || (bAcc == null && speed >= 3))) goodCourse = bearing
        else if (speed >= 1 && (location.horizontalAccuracy ?: 999.0) <= 10 && prev != null && (prev.horizontalAccuracy ?: 999.0) <= 10 &&
            location.timestamp > prev.timestamp &&
            ChargePlanner.distance(prev.latitude, prev.longitude, location.latitude, location.longitude) >= 6) goodCourse = bearing(prev, location)
        val last = accepted
        if (last == null || location.horizontalAccuracy == null) { accepted = location; return location }
        // Nachzügler nie verwenden – sie ließen den Pfeil zurückspringen
        if (location.timestamp <= last.timestamp) return held(last, location, standing = false)
        val distance = ChargePlanner.distance(last.latitude, last.longitude, location.latitude, location.longitude)
        val seconds = (location.timestamp - last.timestamp) / 1000.0
        val tooLong = heldSince > 0 && System.currentTimeMillis() - heldSince > 10_000
        // Stillstand: Position und Richtung fest, Tempo 0 – kein Vor- und Zurückkriechen (wie iOS, 21.11.)
        if (speed >= 0 && speed < 0.8 && distance < 25 && !tooLong) return held(last, location, standing = true)
        val course = goodCourse
        val reason = when {
            !plausible(distance, seconds, speed) -> "Sprung"
            speed >= 3 && distance > 10 && course != null &&
                behind(last.latitude, last.longitude, location.latitude, location.longitude, course) -> "rückwärts"
            else -> null
        }
        // Drei verworfene Messungen in Folge, die zusammenpassen = echter neuer Weg (gewendet): nach ~2 s übernehmen
        // statt nach 10 s (wie iOS, 09.12.)
        val confirmed = reason != null && !tooLong && confirmedTrack(location)
        if (reason == null || tooLong || confirmed) {
            if (tooLong) Diag.log("GPS: neuer Ort nach 10 s übernommen (${distance.toInt()} m)")
            if (confirmed) {
                Diag.log("GPS: neuer Weg bestätigt (3 Messungen in Folge, ${distance.toInt()} m)")
                trackCourse?.let { goodCourse = it }
            }
            heldSince = 0L
            candidates.clear()
            accepted = location
            return if (speed < 2 && course != null) location.toBuilder().bearing(course).bearingAccuracy(10.0).build() else location
        }
        if (heldSince == 0L) {
            heldSince = System.currentTimeMillis()
            Diag.log("GPS-$reason verworfen: ${distance.toInt()} m in ${"%.1f".format(seconds)} s bei " +
                "${(maxOf(speed, 0.0) * 3.6).toInt()} km/h (±${location.horizontalAccuracy?.toInt()} m)")
        }
        return held(last, location, standing = false)
    }

    private val candidates = ArrayDeque<Location>()
    private var trackCourse: Double? = null

    private fun bearing(a: Location, b: Location): Double {
        val dLat = b.latitude - a.latitude
        val dLng = (b.longitude - a.longitude) * Math.cos(Math.toRadians(a.latitude))
        return (Math.toDegrees(Math.atan2(dLng, dLat)) + 360) % 360
    }

    private fun confirmedTrack(location: Location): Boolean {
        candidates.addLast(location)
        while (candidates.size > 3 || (candidates.isNotEmpty() && location.timestamp - candidates.first().timestamp >= 8000)) candidates.removeFirst()
        trackCourse = null
        if (candidates.size < 3 || candidates.any { (it.horizontalAccuracy ?: 999.0) > 30 }) return false
        val (a, b, c) = Triple(candidates[0], candidates[1], candidates[2])
        val ab = ChargePlanner.distance(a.latitude, a.longitude, b.latitude, b.longitude)
        val bc = ChargePlanner.distance(b.latitude, b.longitude, c.latitude, c.longitude)
        val speed = maxOf(c.speed ?: 0.0, 0.0)
        if (!plausible(ab, (b.timestamp - a.timestamp) / 1000.0, speed) || !plausible(bc, (c.timestamp - b.timestamp) / 1000.0, speed)) return false
        if (speed >= 3) {
            if (ab <= 3 || bc <= 3) return false
            val d2 = bearing(b, c)
            if (angle(bearing(a, b), d2) > 45) return false
            trackCourse = d2
        }
        return true
    }

    /** Letzte gute Position mit aktueller Zeit (im Stand mit Tempo 0) */
    private fun held(last: Location, now: Location, standing: Boolean): Location =
        last.toBuilder().timestamp(maxOf(now.timestamp, last.timestamp + 1)).monotonicTimestamp(now.monotonicTimestamp)
            .speed(if (standing) 0.0 else now.speed).speedAccuracy(now.speedAccuracy)
            .bearing(goodCourse ?: last.bearing).build()

    private class Provider(private val inner: DeviceLocationProvider) : DeviceLocationProvider by inner {
        private val wrapped = ConcurrentHashMap<LocationObserver, LocationObserver>()
        private fun wrap(observer: LocationObserver) = wrapped.getOrPut(observer) {
            LocationObserver { list -> list.mapNotNull(::filtered).takeIf { it.isNotEmpty() }?.let(observer::onLocationUpdateReceived) }
        }
        override fun addLocationObserver(observer: LocationObserver) { observers += observer; inner.addLocationObserver(wrap(observer)) }
        override fun addLocationObserver(observer: LocationObserver, looper: Looper) { observers += observer; inner.addLocationObserver(wrap(observer), looper) }
        override fun removeLocationObserver(observer: LocationObserver) {
            observers -= observer
            wrapped.remove(observer)?.let { inner.removeLocationObserver(it) }
        }
    }
}
