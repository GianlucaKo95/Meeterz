package de.koeven.meeterz.nav

import de.koeven.meeterz.Diag
import android.annotation.SuppressLint
import android.content.Context
import com.mapbox.api.directions.v5.models.RouteOptions
import com.mapbox.geojson.Point
import com.mapbox.navigation.base.extensions.applyDefaultNavigationOptions
import com.mapbox.navigation.base.extensions.applyLanguageAndVoiceUnitOptions
import com.mapbox.navigation.base.route.NavigationRoute
import com.mapbox.navigation.base.route.NavigationRouterCallback
import com.mapbox.navigation.base.route.RouterFailure
import com.mapbox.navigation.base.trip.model.RouteProgress
import com.mapbox.navigation.base.trip.model.RouteProgressState
import com.mapbox.navigation.core.MapboxNavigation
import com.mapbox.navigation.core.directions.session.RoutesObserver
import com.mapbox.navigation.core.lifecycle.MapboxNavigationApp
import com.mapbox.navigation.core.lifecycle.MapboxNavigationObserver
import com.mapbox.navigation.core.trip.session.RouteProgressObserver
import com.mapbox.navigation.core.trip.session.VoiceInstructionsObserver
import de.koeven.meeterz.AppState
import de.koeven.meeterz.ev.ChargePlanner
import de.koeven.meeterz.auth.AuthRepository
import de.koeven.meeterz.data.Backend
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import de.koeven.meeterz.tr
import kotlinx.coroutines.flow.StateFlow
import kotlin.coroutines.resume
import kotlin.coroutines.suspendCoroutine

/**
 * Navigation auf dem Handy (iOS: NavigationCoordinator). Plant Routen, startet die Führung und spricht die Ansagen
 * mit denselben Regeln wie auf iOS (Announcer).
 */
object NavigationController : MapboxNavigationObserver {
    data class Destination(val name: String, val lat: Double, val lng: Double, val address: String? = null)

    data class Guidance(
        val destination: Destination,
        val instruction: String = "",
        val distanceToTurn: Double = 0.0,
        val remainingDistance: Double = 0.0,
        val remainingSeconds: Double = 0.0,
    )

    private val _guidance = MutableStateFlow<Guidance?>(null)
    /** Läuft gerade eine Führung? (null = nein) */
    val guidance: StateFlow<Guidance?> = _guidance

    private val _progress = MutableStateFlow<RouteProgress?>(null)
    val progress: StateFlow<RouteProgress?> = _progress

    private var speaker: Speaker? = null
    private var announcer = Announcer()
    /** Auf 2 km verschobene Autobahnansage (Abschnitt, Ansage) */
    private var deferred: Pair<Int, Voice>? = null
    /** Abbiegespur: (Schritt der Spur, Ansage an der Kreuzung, –) */
    private class SlipTurn(val lat: Double, val lng: Double, val text: String, val until: Long,
                           /** Straße hinter der Kreuzung (Abschnitt nach der Spur) */
                           val after: List<com.mapbox.geojson.Point>,
                           var closest: Double = Double.MAX_VALUE, var spoken: Boolean = false)
    private var slipTurn: SlipTurn? = null
    /** Ansage, die Mapbox schon auf der Spur bringt – kommt erst nach „Jetzt … abbiegen“ */
    private var heldForTurn: Voice? = null
    /** Rohes GPS (jede Sekunde) – für den Abstand zur Kreuzung an der Abbiegespur */
    @Volatile private var rawLocation: com.mapbox.common.location.Location? = null
    private val locationObserver = object : com.mapbox.navigation.core.trip.session.LocationObserver {
        override fun onNewRawLocation(rawLocation: com.mapbox.common.location.Location) { this@NavigationController.rawLocation = rawLocation }
        override fun onNewLocationMatcherResult(locationMatcherResult: com.mapbox.navigation.core.trip.session.LocationMatcherResult) {}
    }

    private fun finishTurn(release: Boolean) {
        slipTurn = null
        val v = heldForTurn ?: return
        heldForTurn = null
        if (release) _progress.value?.let(MapboxRoute::legState)?.let { speak(v, it, isDeferred = false) }
        else Diag.log("Wartende Ansage verworfen: ${v.text}")
    }
    private var lastRouteId: String? = null
    private var deferredLate = false
    private var navigation: MapboxNavigation? = null

    /**
     * Kreuzungsbild an Autobahnkreuzen und -ausfahrten (Mapbox Junction Views; braucht ein dafür freigeschaltetes
     * Konto). iPhone, CarPlay und Android Auto zeigen es über die Mapbox-Bausteine von selbst – das Handy hier selbst.
     */
    private val _junction = MutableStateFlow<android.graphics.Bitmap?>(null)
    val junction: StateFlow<android.graphics.Bitmap?> = _junction
    private val junctionApi by lazy { com.mapbox.navigation.ui.maps.guidance.junction.api.MapboxJunctionApi() }
    private val bannerObserver = com.mapbox.navigation.core.trip.session.BannerInstructionsObserver { banner ->
        junctionApi.cancelAll()
        junctionApi.generateJunction(banner) { result -> _junction.value = result.value?.bitmap }
    }

    fun init(context: Context) {
        appContext = context.applicationContext
        if (speaker == null) { speaker = Speaker(context.applicationContext).also { it.mode = savedVoiceMode(context) }; NavigationNotification.start(context) }
        MapboxNavigationApp.registerObserver(this)
    }

    override fun onAttached(mapboxNavigation: MapboxNavigation) {
        navigation = mapboxNavigation
        mapboxNavigation.registerRouteProgressObserver(progressObserver)
        mapboxNavigation.registerVoiceInstructionsObserver(voiceObserver)
        mapboxNavigation.registerLocationObserver(locationObserver)
        mapboxNavigation.registerOffRouteObserver(offRouteObserver)
        mapboxNavigation.registerRoutesObserver(routesObserver)
        mapboxNavigation.registerBannerInstructionsObserver(bannerObserver)
    }

    override fun onDetached(mapboxNavigation: MapboxNavigation) {
        mapboxNavigation.unregisterRouteProgressObserver(progressObserver)
        mapboxNavigation.unregisterVoiceInstructionsObserver(voiceObserver)
        mapboxNavigation.unregisterLocationObserver(locationObserver)
        mapboxNavigation.unregisterOffRouteObserver(offRouteObserver)
        mapboxNavigation.unregisterRoutesObserver(routesObserver)
        mapboxNavigation.unregisterBannerInstructionsObserver(bannerObserver)
        junctionApi.cancelAll()
        _junction.value = null
        navigation = null
    }

    /**
     * Routen zum Ziel planen: schnellste zuerst, dazu bis zu zwei weitere (Kürzeste, Ohne Autobahn – RouteVariety).
     * `via` = Zwischenziele, z. B. Ladestopps (dann nur eine Route). Routenoptionen (Maut/Autobahn/Fähre meiden) gelten immer.
     */
    suspend fun plan(context: Context, from: Point, to: Destination, via: List<Point> = emptyList(),
                     mode: TravelMode = TravelMode.CAR): List<NavigationRoute> {
        // Hinterhof: zur Zufahrt an der Straße der Adresse statt zur nächstgelegenen Straße (wie iOS, 23.12.)
        val target = PlaceSearch.access(to.lat, to.lng, to.address) ?: Point.fromLngLat(to.lng, to.lat)
        val coords = listOf(from) + via + target
        // Namen der Zwischenstopps mitgeben (Ansage „Sie haben … erreicht“, bleiben beim Neuberechnen erhalten)
        val names = listOf("") + via.map { stopName(it) } + to.name
        if (mode != TravelMode.CAR) {
            // Rad/zu Fuß: eigenes Profil, ohne Routenoptionen (Maut/Autobahn) und ohne Auto-Varianten (wie iOS)
            return request(context, coords, alternatives = via.isEmpty(), null, names, mode)
        }
        var routes = request(context, coords, alternatives = via.isEmpty(), RoutePreferences.exclude, names)
        if (routes.isEmpty() && RoutePreferences.exclude != null) {
            // Ohne Maut/Autobahn/Fähre nicht erreichbar (z. B. Insel nur per Fähre): dann ohne Einschränkung
            routes = request(context, coords, alternatives = via.isEmpty(), null, names)
            if (routes.isNotEmpty()) { Diag.log("Route ${RoutePreferences.summary} nicht möglich – ohne Einschränkung"); return routes }
        }
        val fastest = routes.firstOrNull() ?: return routes
        if (via.isNotEmpty() || !RouteVariety.shouldWiden(fastest.directionsRoute)) return routes
        val extra = request(context, listOf(from, target), alternatives = false,
            listOfNotNull(RoutePreferences.exclude, "motorway").joinToString(",")).firstOrNull()
        return RouteVariety.pick(routes, extra)
    }

    /** Namen selbst gewählter Stopps (Treffpunkt, Pause) */
    private val stopNames = mutableListOf<Pair<Point, String>>()

    private fun stopName(p: Point): String =
        stopNames.firstOrNull { ChargePlanner.distance(it.first.latitude(), it.first.longitude(), p.latitude(), p.longitude()) < 150 }?.second
            ?: de.koeven.meeterz.ev.ChargingSession.plan?.stops?.firstOrNull { ChargePlanner.distance(it.site.lat, it.site.lng, p.latitude(), p.longitude()) < 300 }?.site?.title
            ?: ""

    private suspend fun request(context: Context, coordinates: List<Point>, alternatives: Boolean, exclude: String?,
                                names: List<String>? = null, mode: TravelMode = TravelMode.CAR): List<NavigationRoute> {
        val nav = navigation ?: return emptyList()
        val options = RouteOptions.builder()
            .applyDefaultNavigationOptions(mode.profile)
            .applyLanguageAndVoiceUnitOptions(context)
            .coordinatesList(coordinates)
            .alternatives(alternatives)
            .apply { if (exclude != null) exclude(exclude) }
            .apply { if (names != null && names.size == coordinates.size) waypointNamesList(names) }
            .build()
        return suspendCoroutine { cont ->
            nav.requestRoutes(options, object : NavigationRouterCallback {
                override fun onRoutesReady(routes: List<NavigationRoute>, routerOrigin: String) = cont.resume(routes)
                override fun onFailure(reasons: List<RouterFailure>, routeOptions: RouteOptions) {
                    Diag.log("Routenplanung fehlgeschlagen: ${reasons.joinToString { it.message }}")
                    cont.resume(emptyList())
                }
                override fun onCanceled(routeOptions: RouteOptions, routerOrigin: String) = cont.resume(emptyList())
            })
        }
    }

    private var appContext: Context? = null

    @SuppressLint("MissingPermission")
    fun start(routes: List<NavigationRoute>, destination: Destination, selected: Int = 0) {
        val nav = navigation ?: return
        announcer = Announcer()
        deferred = null
        friendNotice = null
        // Gewählte Route als Hauptroute; Alternativen nur aus derselben Antwort (die Route ohne Autobahn ist eine eigene)
        val main = routes.getOrNull(selected) ?: routes.first()
        nav.setNavigationRoutes(listOf(main) + routes.filter { it !== main && it.responseUUID == main.responseUUID })
        nav.startTripSession()
        _guidance.value = Guidance(destination)
        appContext?.let { de.koeven.meeterz.ev.ChargeMonitor.start(it) }
        AppState.meetups.announceDeparture(destination.lat, destination.lng)
        de.koeven.meeterz.suggest.Recents.record(destination.name, destination.address, destination.lat, destination.lng)
        de.koeven.meeterz.suggest.RouteSuggestions.clearCurrent()
        // Fußweg danach nur nach Parkplatz-Vorschlag (parkInstead) oder wenn die Route vor dem Ziel endet, wie iOS (30.12.)
        val end = main.directionsRoute.geometry()?.let { com.mapbox.geojson.LineString.fromPolyline(it, 6).coordinates().lastOrNull() }
        if (main.directionsRoute.routeOptions()?.profile()?.contains("driving") != false) {
            WalkOn.planned(destination.name, destination.lat, destination.lng, end?.latitude(), end?.longitude())
        } else WalkOn.forget()
        if (main.directionsRoute.routeOptions()?.profile()?.contains("driving") != false) {
            // Kacheln entlang der Route aufs Gerät (ohne Netz weiter navigieren, wie iOS)
            main.directionsRoute.geometry()?.let { OfflineMaps.route(com.mapbox.geojson.LineString.fromPolyline(it, 6)) }
        }
    }

    /**
     * Ziel als Zwischenstopp (wie addStop auf iOS): während der Führung vor dem eigentlichen Ziel einfügen,
     * sonst direkt dorthin losfahren.
     */
    /** Selbst gewählte Zwischenstopps (Treffpunkt, Konvoi-Pause): bleiben, wenn ein neuer Ladeplan übernommen wird */
    @Volatile var fixedStops: List<Point> = emptyList()
        private set

    fun isFixedStop(lat: Double, lng: Double) = fixedStops.any { ChargePlanner.distance(it.latitude(), it.longitude(), lat, lng) < 150 }

    /** Restliche Strecke ab der aktuellen Position (höchstens 300 Punkte) – für die Suche entlang der Route */
    fun routeAhead(lat: Double, lng: Double): List<Point>? {
        val geometry = progress.value?.navigationRoute?.directionsRoute?.geometry() ?: return null
        val coords = com.mapbox.geojson.LineString.fromPolyline(geometry, 6).coordinates()
        if (coords.size < 2) return null
        val start = coords.indices.minBy { ChargePlanner.distance(coords[it].latitude(), coords[it].longitude(), lat, lng) }
        val rest = coords.subList(start, coords.size)
        if (rest.size < 2) return null
        val step = maxOf(1, rest.size / 300)
        return (rest.indices step step).map { rest[it] } + listOfNotNull(rest.last().takeIf { (rest.size - 1) % step != 0 })
    }

    /** Noch vor mir liegende Zwischenziele der laufenden Route */
    fun remainingStops(): List<Point> {
        val p = progress.value ?: return emptyList()
        val coords = p.navigationRoute.directionsRoute.routeOptions()?.coordinatesList().orEmpty()
        val legIndex = p.currentLegProgress?.legIndex ?: 0
        return if (coords.size > 2) coords.subList(minOf(legIndex + 1, coords.size - 1), coords.size - 1) else emptyList()
    }

    /** Stopps nach ihrer Lage entlang der laufenden Route sortieren */
    private fun ordered(stops: List<Point>): List<Point> {
        val geometry = progress.value?.navigationRoute?.directionsRoute?.geometry() ?: return stops
        val shape = com.mapbox.geojson.LineString.fromPolyline(geometry, 6).coordinates()
        if (shape.size < 2) return stops
        val cumulative = DoubleArray(shape.size)
        for (i in 1 until shape.size) cumulative[i] = cumulative[i - 1] +
            ChargePlanner.distance(shape[i - 1].latitude(), shape[i - 1].longitude(), shape[i].latitude(), shape[i].longitude())
        fun along(p: Point) = cumulative[shape.indices.minBy { ChargePlanner.distance(shape[it].latitude(), shape[it].longitude(), p.latitude(), p.longitude()) }]
        return stops.sortedBy { along(it) }
    }

    /** Ladeplan übernehmen: Ladestopps neu, selbst gewählte Stopps bleiben (in Reihenfolge entlang der Route) */
    suspend fun applyChargeStops(context: Context, charge: List<Point>): Boolean {
        val keep = remainingStops().filter { isFixedStop(it.latitude(), it.longitude()) }
        val add = charge.filter { c -> keep.none { ChargePlanner.distance(it.latitude(), it.longitude(), c.latitude(), c.longitude()) < 300 } }
        return reroute(context, ordered(keep + add))
    }

    /** Zwischenstopp einfügen – an der passenden Stelle, vorhandene Zwischenstopps (auch Ladestopps) bleiben */
    suspend fun addStop(context: Context, name: String, lat: Double, lng: Double): Boolean {
        val stop = Point.fromLngLat(lng, lat)
        if (_guidance.value != null) {
            stopNames += stop to name
            val via = ordered(remainingStops().filter { ChargePlanner.distance(it.latitude(), it.longitude(), lat, lng) > 150 } + stop)
            if (!reroute(context, via)) return false
            fixedStops = fixedStops + stop
            Diag.log("Zwischenstopp $name eingefügt (${via.size} Stopps)")
            return true
        }
        val here = AppState.lastLocation?.let { Point.fromLngLat(it.longitude, it.latitude) } ?: return false
        val dest = Destination(name, lat, lng)
        val routes = plan(context, here, dest)
        if (routes.isEmpty()) return false
        start(routes, dest)
        return true
    }

    /** Parkhaus statt Ziel ansteuern (ParkingOffer); das eigentliche Ziel bleibt für den Fußweg danach (WalkOn, wie iOS) */
    suspend fun parkInstead(context: Context, lot: ParkingOffer.Lot, original: Destination): Boolean {
        val g = _guidance.value ?: return false
        val here = AppState.lastLocation?.let { Point.fromLngLat(it.longitude, it.latitude) } ?: return false
        val dest = Destination(lot.name, lot.lat, lot.lng)
        val routes = plan(context, here, dest, remainingStops())
        if (routes.isEmpty() || _guidance.value == null) return false
        announcer = Announcer()
        deferred = null
        navigation?.setNavigationRoutes(routes)
        _guidance.value = g.copy(destination = dest)
        WalkOn.driving(original.name, original.lat, original.lng)
        Diag.log("Parken am Ziel: ${lot.name} statt ${original.name}")
        return true
    }

    /** Laufende Führung ab hier neu über diese Zwischenziele (z. B. neuer Ladeplan unterwegs) */
    suspend fun reroute(context: Context, via: List<Point>): Boolean {
        val g = _guidance.value ?: return false
        val here = AppState.lastLocation?.let { Point.fromLngLat(it.longitude, it.latitude) } ?: return false
        val routes = plan(context, here, g.destination, via)
        if (routes.isEmpty() || _guidance.value == null) return false
        announcer = Announcer()
        deferred = null
        navigation?.setNavigationRoutes(routes)
        return true
    }

    /**
     * Angekommen, auch wenn Mapbox es nicht merkt: Wer am Ziel vorbeifährt, um einen Parkplatz zu suchen, kam nie ans
     * Ende der Route – Mapbox berechnete neu und führte zurück (wie iOS, 02.12.). Unter 30 m angekommen; oder bis auf
     * 100 m heran und danach wieder 40 m weiter weg. Nur auf der letzten Etappe und erst nach 300 m Fahrt.
     */
    private var arrivalDriven = false
    private var arrivalClosest = Double.MAX_VALUE
    private fun checkArrival(progress: com.mapbox.navigation.base.trip.model.RouteProgress, g: Guidance) {
        val legs = progress.navigationRoute.directionsRoute.legs()?.size ?: 1
        if ((progress.currentLegProgress?.legIndex ?: 0) != legs - 1) return
        if (progress.distanceTraveled > 300) arrivalDriven = true   // bleibt nach einer Neuberechnung (zählt neu)
        if (!arrivalDriven) return
        val here = rawLocation ?: return
        val d = FloatArray(1).also { android.location.Location.distanceBetween(here.latitude, here.longitude,
            g.destination.lat, g.destination.lng, it) }[0].toDouble()
        if (progress.distanceRemaining < 250 || d < 100) arrivalClosest = minOf(arrivalClosest, d)
        when {
            d <= 30 -> { Diag.log("Ziel erreicht (am Ziel, ${d.toInt()} m) – Navigation beendet"); stop() }
            // Nur wirklich vorbei (≤ 50 m) – nicht, wer die Seitenstraße zum Ziel verpasst hat (wie iOS, 14.12.)
            arrivalClosest <= 50 && d >= arrivalClosest + 40 -> {
                Diag.log("Ziel erreicht (vorbeigefahren, nächster Abstand ${arrivalClosest.toInt()} m) – Navigation beendet")
                stop()   // hält die Sprachausgabe an – darum erst danach ansagen
                speaker?.say(de.koeven.meeterz.tr("Du bist angekommen"))
            }
            nearArrival != null -> {
                // Kurz vor dem Ziel abgewichen: angekommen erst nach 15 s Stehen (geparkt); fährt man weiter weg, war es
                // eine verpasste Abbiegung – Mapbox führt zurück (wie iOS, 14.12.)
                val (since, start, stopped) = nearArrival!!
                val now = System.currentTimeMillis()
                val speed = here.speed ?: -1.0
                when {
                    d > maxOf(300.0, start + 150) || now - since > 180_000 -> {
                        Diag.log("Doch nicht angekommen (${d.toInt()} m vom Ziel, fährt weiter) – Navigation läuft weiter")
                        nearArrival = null
                    }
                    speed in 0.0..1.5 && d <= start + 50 -> {
                        if (stopped == null) nearArrival = Triple(since, start, now)
                        else if (now - stopped >= 15_000) {
                            Diag.log("Ziel erreicht (kurz vor dem Ziel abgebogen und angehalten, ${d.toInt()} m entfernt) – Navigation beendet")
                            stop()
                            speaker?.say(de.koeven.meeterz.tr("Du bist angekommen"))
                        }
                    }
                    else -> nearArrival = Triple(since, start, null)
                }
            }
        }
    }

    private var nearArrival: Triple<Long, Double, Long?>? = null

    /**
     * Kurz vor dem Ziel abgebogen (wie iOS, 03.12.: in die Einfahrt zum Parkplatz an der Arbeit, 200 m vor dem
     * Routenende) – Mapbox wollte neu berechnen und zurückführen. Auf der letzten Etappe unter 300 m vor dem Ende
     * abgewichen und höchstens 300 m vom Ziel entfernt = angekommen.
     */
    private val offRouteObserver = com.mapbox.navigation.core.trip.session.OffRouteObserver { offRoute ->
        if (!offRoute) return@OffRouteObserver
        etaBeforeReroute = _progress.value?.let { System.currentTimeMillis() + (it.durationRemaining * 1000).toLong() }
        Diag.log("Neuberechnung: von der Route abgekommen")
        announcer.rerouted = true
        val g = _guidance.value ?: return@OffRouteObserver
        val progress = _progress.value ?: return@OffRouteObserver
        val legs = progress.navigationRoute.directionsRoute.legs()?.size ?: 1
        if ((progress.currentLegProgress?.legIndex ?: 0) != legs - 1 || progress.distanceRemaining >= 300) return@OffRouteObserver
        val here = rawLocation ?: return@OffRouteObserver
        val d = FloatArray(1).also { android.location.Location.distanceBetween(here.latitude, here.longitude,
            g.destination.lat, g.destination.lng, it) }[0]
        if (d >= 300 || nearArrival != null) return@OffRouteObserver
        Diag.log("Kurz vor dem Ziel von der Route abgewichen (${d.toInt()} m) – angekommen, sobald angehalten wird")
        nearArrival = Triple(System.currentTimeMillis(), d.toDouble(), null)
    }

    fun stop() {
        nearArrival = null
        _junction.value = null
        arrivalDriven = false
        arrivalClosest = Double.MAX_VALUE
        if (_guidance.value != null) de.koeven.meeterz.data.ConvoyFeed.navigationEnded()
        fixedStops = emptyList()
        stopNames.clear()
        if (_guidance.value != null) AppState.scope.launch {
            runCatching { Backend.client.postgrest.rpc("clear_active_route") }
            // Freunde laden die Routen sofort neu, statt bis zu 30 s die alte Route zu zeigen (wie iOS)
            AppState.myId?.let { me -> AppState.hub.broadcast("route_end", kotlinx.serialization.json.buildJsonObject { put("userId", kotlinx.serialization.json.JsonPrimitive(me)) }) }
        }
        lastShare = 0L
        sharedRouteId = null
        navigation?.setNavigationRoutes(emptyList())
        speaker?.stop()
        deferred = null
        de.koeven.meeterz.ev.ChargeMonitor.stop()
        AppState.meetups.navigationEnded()
        IncidentWatcher.reset()
        de.koeven.meeterz.data.HazardStore.reset()
        ParkingOffer.reset()
        RightOfWaySigns.clear()
        _guidance.value = null
        _progress.value = null
    }

    /** Hinweis vorlesen (Musik wird leiser), ohne laufende Ansagen abzubrechen */
    fun announce(text: String) { speaker?.announce(text) }

    /** Wechsel der Ansagen – Handy und Android Auto zeigen jeweils den des anderen */
    val voiceChanges = kotlinx.coroutines.flow.MutableSharedFlow<Speaker.Mode>(extraBufferCapacity = 1)

    /** Alle Ansagen / Nur Warnungen / Aus (wie iOS; bleibt über Fahrten erhalten) */
    var voiceMode: Speaker.Mode
        get() = speaker?.mode ?: savedVoiceMode()
        set(value) {
            val was = voiceMode
            speaker?.mode = value
            appContext?.getSharedPreferences("app", 0)?.edit()?.putString("voice.mode", value.name)?.apply()
            if (value != Speaker.Mode.ALL) speaker?.stop()
            Diag.log("Sprachansagen: ${value.name}")
            voiceChanges.tryEmit(value)
            if (value == Speaker.Mode.ALL && was != Speaker.Mode.ALL) repeatCurrent()
        }
    val Speaker.Mode.title: String get() = when (this) {
        Speaker.Mode.ALL -> tr("Alle Ansagen"); Speaker.Mode.ALERTS_ONLY -> tr("Nur Warnungen"); Speaker.Mode.OFF -> tr("Ansagen aus")
    }
    private fun savedVoiceMode(context: Context? = appContext): Speaker.Mode {
        val p = context?.getSharedPreferences("app", 0) ?: return Speaker.Mode.ALL
        return p.getString("voice.mode", null)?.let { runCatching { Speaker.Mode.valueOf(it) }.getOrNull() }
            ?: if (p.getBoolean("voice.muted", false)) Speaker.Mode.OFF else Speaker.Mode.ALL
    }

    /** Einstellungen: Schalter an/aus */
    var muted: Boolean
        get() = voiceMode != Speaker.Mode.ALL
        set(value) { voiceMode = if (value) Speaker.Mode.OFF else Speaker.Mode.ALL }

    /** Ankunft vor dem Abkommen (Unix-ms) – zum Vergleich mit der neuen Route im Log */
    private var etaBeforeReroute: Long? = null

    private val routesObserver = RoutesObserver { result ->
        // Neue Route (auch Neuberechnung): Schrittnummern zählen neu – verschobene Ansagen und „Jetzt … abbiegen“ der
        // alten Route verwerfen, sonst kamen sie später an falscher Stelle (wie iOS, 27.11.)
        if (result.navigationRoutes.firstOrNull()?.id != lastRouteId) {
            lastRouteId = result.navigationRoutes.firstOrNull()?.id
            // Wie viel brachte die neue Route? (wie iOS, 27.12.)
            val before = etaBeforeReroute
            val route = result.navigationRoutes.firstOrNull()?.directionsRoute
            if (before != null && route != null) {
                val after = System.currentTimeMillis() + (route.duration() * 1000).toLong()
                val fmt = java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT)
                val minutes = Math.round((after - before) / 60_000.0)
                Diag.log("Neue Route: Ankunft ${fmt.format(java.util.Date(after))} statt ${fmt.format(java.util.Date(before))} (${if (minutes >= 0) "+" else ""}$minutes Min.), ${"%.1f".format(route.distance() / 1000)} km")
                etaBeforeReroute = null
            }
            deferred = null
            slipTurn = null
            heldForTurn = null
        }
        if (result.navigationRoutes.isEmpty()) { _progress.value = null; _faster.value = null; return@RoutesObserver }
        checkFaster(result.navigationRoutes)
    }

    /** Schnellere Alternative unterwegs (wie iOS: „x Min. sparen – wechseln?“), Antwort über [answerFaster] */
    data class FasterRoute(val route: NavigationRoute, val minutes: Int)
    private val _faster = MutableStateFlow<FasterRoute?>(null)
    val faster: StateFlow<FasterRoute?> = _faster
    private val offeredFaster = mutableSetOf<String>()

    /** Mapbox liefert unterwegs laufend Alternativen; ist eine mindestens 3 Min. schneller, fragen (einmal je Route) */
    private fun checkFaster(routes: List<NavigationRoute>) {
        val nav = navigation ?: return
        if (_guidance.value == null || routes.size < 2) return
        val left = _progress.value?.durationRemaining ?: return
        if (left < 600) return
        val primary = routes.first().directionsRoute.duration()
        val best = routes.drop(1).mapNotNull { alt ->
            val total = nav.getAlternativeMetadataFor(alt)?.infoFromStartOfPrimary?.duration ?: return@mapNotNull null
            alt to (primary - total)
        }.maxByOrNull { it.second } ?: return
        if (best.second < 180 || best.first.id in offeredFaster) return
        offeredFaster += best.first.id
        val minutes = maxOf(1, Math.round(best.second / 60).toInt())
        Diag.log("Schnellere Route gefunden: $minutes Min. sparen")
        _faster.value = FasterRoute(best.first, minutes)
        // Wie iOS: nur im Auto (Android Auto) fragen, sonst gleich wechseln
        if (!carConnected) answerFaster(true)
    }

    /** Android Auto verbunden (MeeterzCarSession) */
    @Volatile var carConnected = false

    /** „Wechseln“ / „Behalten“ */
    fun answerFaster(accept: Boolean) {
        val f = _faster.value ?: return
        _faster.value = null
        if (!accept) return
        val nav = navigation ?: return
        val current = nav.getNavigationRoutes()
        if (f.route !in current) return
        nav.setNavigationRoutes(listOf(f.route) + current.filter { it !== f.route })
        Diag.log("Auf schnellere Route gewechselt (${f.minutes} Min.)")
    }

    private var lastShare = 0L
    private var sharedRouteId: String? = null

    /** Fortbewegungsart der laufenden Führung (aus der Route; Android Auto: Auto) */
    val activeMode: TravelMode get() = navigation?.getNavigationRoutes()?.firstOrNull()?.directionsRoute?.routeOptions()?.profile()
        ?.let { p -> TravelMode.entries.firstOrNull { it.profile == p } } ?: TravelMode.CAR

    /** Freund, zu dem ich fahre: Id, zuletzt mitgeteilte Ankunft (Unix-s), „Bin gleich da“ schon raus */
    private data class FriendNotice(val id: String, var announced: Long, var soon: Boolean)
    private var friendNotice: FriendNotice? = null

    /**
     * Wie iOS (NavigationCoordinator.notifyFriend): Ziel ist der aktuelle Standort eines Freundes („Hinfahren“ setzt
     * seinen Namen als Ziel) → „Bin unterwegs zu dir – Ankunft ca. …“, ≥ 5 Min. später → neue Ankunft, 3 Min. vorher
     * → „Bin gleich da“. Nicht bei Inkognito.
     */
    private fun notifyFriend(destination: Destination, etaSeconds: Long, remaining: Double) {
        if (!de.koeven.meeterz.data.MessagesStore.autoOnTheWay) return
        val profile = (AppState.auth.state.value as? AuthRepository.State.Ready)?.profile
        if (profile?.isIncognito == true) return
        val id = friendNotice?.id ?: AppState.friends.value.firstOrNull { f ->
            val p = AppState.hub.positions.value[f.friendId] ?: return@firstOrNull false
            val d = FloatArray(1).also { android.location.Location.distanceBetween(p.lat, p.lng, destination.lat, destination.lng, it) }[0]
            f.isAccepted && f.displayName == destination.name && d < 300
        }?.friendId ?: return
        val at = java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(etaSeconds * 1000))
        val soonNow = remaining <= 180
        val notice = friendNotice
        val text = if (notice == null) {
            friendNotice = FriendNotice(id, etaSeconds, soonNow)
            if (soonNow) tr("Bin gleich da") else tr("Bin unterwegs zu dir – Ankunft ca. %@", at)
        } else when {
            notice.soon -> return
            soonNow -> { notice.soon = true; tr("Bin gleich da") }
            etaSeconds - notice.announced >= 5 * 60 -> {
                val minutes = Math.round((etaSeconds - notice.announced) / 60.0)
                notice.announced = etaSeconds
                tr("Ich komme ca. %lld Min. später – neue Ankunft %@", minutes, at)
            }
            else -> return
        }
        Diag.log("Bescheid an Freund, zu dem ich fahre: $text")
        AppState.scope.launch { AppState.messages.send(text, listOf(id), automatic = true) }
    }

    /** Eigene Route für Freunde (alle 60 s, wie iOS); nicht bei Inkognito oder verborgenen Routen */
    private fun share(progress: RouteProgress, destination: Destination) {
        val now = System.currentTimeMillis()
        // Neue Route (Umleitung, Zwischenstopp): sofort teilen und Freunde live anstoßen (wie iOS, 21.12.) –
        // vorher sahen sie bis zu einer Minute die alte Strecke
        val routeId = progress.navigationRoute.id
        val newRoute = sharedRouteId != null && sharedRouteId != routeId
        sharedRouteId = routeId
        if (!newRoute && now - lastShare < 60_000) return
        lastShare = now
        // Verspätung zum Treffpunkt automatisch melden (wie iOS: im Takt des Routen-Teilens)
        AppState.scope.launch { AppState.meetups.checkDelay(destination.lat, destination.lng, now / 1000 + (progress.durationRemaining + de.koeven.meeterz.ev.ChargingSession.remainingChargeTime(progress)).toLong()) }
        notifyFriend(destination, now / 1000 + (progress.durationRemaining + de.koeven.meeterz.ev.ChargingSession.remainingChargeTime(progress)).toLong(), progress.durationRemaining)
        val profile = (AppState.auth.state.value as? AuthRepository.State.Ready)?.profile ?: return
        if (profile.routesHidden || profile.isIncognito) return
        val samples = RouteSampler.samples(RouteSampler.pieces(progress.navigationRoute.directionsRoute))
        val points = RouteSampler.sharePoints(samples, progress.distanceTraveled.toDouble(), progress.durationRemaining, now / 1000.0)
        if (points.size < 2) return
        val params = buildJsonObject {
            put("destination_name", destination.name)
            put("dest_lat", destination.lat)
            put("dest_lng", destination.lng)
            put("eta_unix", now / 1000.0 + progress.durationRemaining + de.koeven.meeterz.ev.ChargingSession.remainingChargeTime(progress))
            put("points", JsonArray(points.map { p -> JsonArray(p.map { JsonPrimitive(it) }) }))
            put("travel_mode", activeMode.key)
        }
        AppState.scope.launch {
            runCatching { Backend.client.postgrest.rpc("set_active_route", params) }
            // erst nach dem Speichern anstoßen, sonst laden die Freunde noch die alte Route
            if (newRoute) AppState.myId?.let { me -> AppState.hub.broadcast("route_new", buildJsonObject { put("userId", JsonPrimitive(me)) }) }
        }
    }

    private val progressObserver = RouteProgressObserver { progress ->
        _progress.value = progress
        _guidance.value?.let { share(progress, it.destination) }
        val g = _guidance.value ?: return@RouteProgressObserver
        val banner = progress.bannerInstructions?.primary()?.text().orEmpty()
        _guidance.value = g.copy(
            instruction = banner,
            distanceToTurn = progress.currentLegProgress?.currentStepProgress?.distanceRemaining?.toDouble() ?: 0.0,
            remainingDistance = progress.distanceRemaining.toDouble(),
            remainingSeconds = progress.durationRemaining + de.koeven.meeterz.ev.ChargingSession.remainingChargeTime(progress),
        )
        IncidentWatcher.check(progress)
        de.koeven.meeterz.data.HazardStore.check(progress)   // von Fahrern gemeldete Gefahren
        ParkingOffer.check(progress, g.destination)          // kurz vor dem Ziel: Parkhaus anbieten
        RightOfWaySigns.update(progress)
        if (progress.currentState == RouteProgressState.COMPLETE) stop()
        else checkArrival(progress, g)
        // Abbiegespur: „Jetzt rechts abbiegen“ kurz vor der Kreuzung – am echten Abstand zum Abbiegepunkt gemessen, nicht
        // an Mapbox' Abschnitten: Mapbox wertet schon das Einfahren in die Spur als Abbiegen (wie iOS, 02.12.)
        slipTurn?.let { t ->
            val here = rawLocation ?: return@let
            val d = FloatArray(1).also { android.location.Location.distanceBetween(here.latitude, here.longitude, t.lat, t.lng, it) }[0].toDouble()
            t.closest = minOf(t.closest, d)
            when {
                System.currentTimeMillis() > t.until -> {
                    Diag.log("Abbiegespur: beendet (zu lange), wartende Ansage verworfen")
                    finishTurn(release = false)
                }
                d <= 35.0 && !t.spoken -> { t.spoken = true; speaker?.say(t.text) }
                t.closest < 60 && d > t.closest + 40 -> {
                    // Hinter der Kreuzung: wartende Ansage nur, wenn man wirklich auf der Route abgebogen ist – wer anders
                    // gefahren ist, bekommt kein „In 800 Metern links halten“ mehr (wie iOS, 02.12.)
                    val off = if (t.after.size < 2) Double.MAX_VALUE else com.mapbox.turf.TurfMisc.nearestPointOnLine(
                        com.mapbox.geojson.Point.fromLngLat(here.longitude, here.latitude), t.after,
                        com.mapbox.turf.TurfConstants.UNIT_METERS).getNumberProperty("dist")?.toDouble() ?: Double.MAX_VALUE
                    Diag.log("Abbiegespur: hinter der Kreuzung, ${off.toInt()} m neben der Route")
                    finishTurn(release = off <= 20)
                }
            }
        }
        // Verschobene Autobahnansage bei 2 km sprechen
        deferred?.let { (stepIndex, voice) ->
            val late = deferredLate
            val leg = MapboxRoute.legState(progress) ?: return@let
            if (leg.stepIndex != stepIndex) { deferred = null; return@let }
            if (if (late) FinalTurn.ready(leg) else leg.distanceRemaining <= MotorwayTiming.FIRST_DISTANCE + 30) {
                deferred = null
                speak(voice, leg, isDeferred = true)
            }
        }
    }

    private var lastInstruction: Pair<String, Long>? = null
    /** Zuletzt von Mapbox gekommene Ansage (auch stumm): Abschnitt und Route, für repeatCurrent */
    private var lastHeard: Triple<Voice, Int, String>? = null

    /** Wie iOS/Apple Karten: beim Einschalten der Ansagen gleich sagen, was als Nächstes kommt (Entfernung wie jetzt) */
    private fun repeatCurrent() {
        val p = _progress.value ?: return
        val leg = MapboxRoute.legState(p) ?: return
        val (voice, step, route) = lastHeard ?: return
        if (step != leg.stepIndex || route != p.navigationRoute.id) return
        Diag.log("Ansagen eingeschaltet: aktuelle Ansage wiederholen")
        lastInstruction = null
        speak(voice, leg, isDeferred = true)
    }
    private fun plain(t: String) = t.lowercase().filter { it.isLetterOrDigit() }

    private val voiceObserver = VoiceInstructionsObserver { v ->
        val leg = _progress.value?.let(MapboxRoute::legState)
        val voice = Voice(v.distanceAlongGeometry() ?: 0.0, v.announcement() ?: return@VoiceInstructionsObserver)
        _progress.value?.let { p -> leg?.let { lastHeard = Triple(voice, it.stepIndex, p.navigationRoute.id) } }
        // „X fahren. Dann <gerade Gesagtes>“ direkt danach: nichts Neues – auslassen (wie iOS, 09.12.)
        val last = lastInstruction
        val tail = voice.text.substringAfter(". Dann ", "")
        if (last != null && System.currentTimeMillis() - last.second < 30_000 && tail.isNotEmpty() && plain(tail) == plain(last.first)) {
            Diag.log("Ansage ausgelassen (wiederholt das gerade Gesagte): ${voice.text}")
            return@VoiceInstructionsObserver
        }
        lastInstruction = voice.text to System.currentTimeMillis()
        if (leg == null) { speaker?.say(voice.text); return@VoiceInstructionsObserver }
        speak(voice, leg, isDeferred = false)
    }

    private fun speak(voice: Voice, leg: LegState, isDeferred: Boolean) {
        if (slipTurn != null) {   // bis man hinter der Kreuzung ist, wartet alles Weitere (nur die neueste zählt)
            heldForTurn = voice
            Diag.log("Ansage wartet bis nach dem Abbiegen: ${voice.text}")
            return
        }
        when (val r = announcer.process(voice, leg, isDeferred)) {
            is Announcer.Result.Skip -> Diag.log("Ansage ausgelassen (${r.reason}): ${voice.text}")
            is Announcer.Result.Defer -> { deferred = leg.stepIndex to r.instruction; deferredLate = false; Diag.log("Ansage auf 2 km verschoben: ${voice.text}") }
            is Announcer.Result.Late -> {
                deferred = leg.stepIndex to r.instruction; deferredLate = true
                Diag.log("Letzte Ansage bis kurz vor die Abbiegung verschoben (${leg.distanceRemaining.toInt()} m): ${voice.text}")
            }
            is Announcer.Result.Speak -> {
                if (r.text != voice.text) Diag.log("Ansage angepasst: „${voice.text}“ → „${r.text}“")
                speaker?.say(r.text)
            }
            is Announcer.Result.SlipLane -> {
                Diag.log("Ansage jetzt: „${r.now}“, an der Abbiegung: „${r.atTurn}“")
                speaker?.say(r.now)
                leg.steps.getOrNull(r.laneStep + 1)?.let {
                    val after = _progress.value?.currentLegProgress?.routeLeg?.steps()?.getOrNull(r.laneStep + 1)?.geometry()
                        ?.let { g -> com.mapbox.geojson.LineString.fromPolyline(g, 6).coordinates() }.orEmpty()
                    slipTurn = SlipTurn(it.maneuverLat, it.maneuverLng, r.atTurn, System.currentTimeMillis() + 120_000, after)
                }
            }
        }
    }
}
