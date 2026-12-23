package de.koeven.meeterz.car

import de.koeven.meeterz.tr
import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import androidx.car.app.CarAppService
import androidx.car.app.CarToast
import androidx.car.app.AppManager
import androidx.car.app.model.Action
import androidx.car.app.model.Alert
import androidx.car.app.model.CarText
import androidx.car.app.versioning.CarAppApiLevels
import de.koeven.meeterz.ev.ChargeMonitor
import androidx.car.app.CarContext
import androidx.car.app.Screen
import androidx.car.app.ScreenManager
import androidx.car.app.Session
import androidx.car.app.validation.HostValidator
import androidx.core.content.ContextCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import com.mapbox.maps.MapInitOptions
import com.mapbox.maps.extension.androidauto.MapboxCarMap
import com.mapbox.navigation.core.lifecycle.MapboxNavigationApp
import com.mapbox.navigation.ui.androidauto.map.MapboxCarMapLoader
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import de.koeven.meeterz.nav.NavigationController
import kotlinx.coroutines.launch

/** Android Auto (Gegenstück zu CarPlay) */
class MeeterzCarAppService : CarAppService() {
    // ponytail: alle Hosts zulassen, bis die App bei Google eingereicht wird – dann HostValidator mit Googles Liste
    override fun createHostValidator() = HostValidator.ALLOW_ALL_HOSTS_VALIDATOR

    override fun onCreateSession(): Session = MeeterzCarSession()
}

/**
 * Eigene Bildschirme (statt Mapbox' fertiger), damit die Ansagen mit unseren Regeln laufen – Mapbox' eigene
 * Sprachausgabe käme sonst doppelt – und damit Freunde auf der Karte und im Menü erscheinen.
 * Karte, Pfeil, Routenlinie, Kamera und Abbiegeanzeige kommen weiter aus Mapbox' Android-Auto-Bausteinen.
 */
class MeeterzCarSession : Session() {
    private fun showSuggestion(sg: ChargeMonitor.Suggestion) {
        val plan = sg.plan
        if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5 || plan == null) {
            CarToast.makeText(carContext, "${sg.title} – ${sg.subtitle}", CarToast.LENGTH_LONG).show()
            NavigationController.announce(sg.title)
            return
        }
        val alert = Alert.Builder(1, CarText.create(sg.title), 20_000)
            .setSubtitle(CarText.create(sg.subtitle))
            .addAction(Action.Builder().setTitle(tr("Übernehmen")).setOnClickListener {
                carContext.getCarService(AppManager::class.java).dismissAlert(1)
                AppState.scope.launch { ChargeMonitor.adopt(carContext, plan) }
            }.build())
            .addAction(Action.Builder().setTitle(tr("Nein")).setOnClickListener {
                carContext.getCarService(AppManager::class.java).dismissAlert(1)
            }.build())
            .build()
        carContext.getCarService(AppManager::class.java).showAlert(alert)
        NavigationController.announce(sg.title)
    }

    private var navigationEndedAt = 0L

    private fun showRouteSuggestion(s: de.koeven.meeterz.suggest.RouteSuggestions.Suggestion) {
        if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) {
            CarToast.makeText(carContext, "${s.title} – ${s.subtitle}", CarToast.LENGTH_LONG).show()
            return
        }
        val manager = carContext.getCarService(AppManager::class.java)
        val alert = Alert.Builder(3, CarText.create(tr("Nach %@?", s.title)), 15_000)
            .setSubtitle(CarText.create(listOf(s.destinationText, s.detailText).filter { it.isNotEmpty() }.joinToString(" · ")))
            .addAction(Action.Builder().setTitle(tr("Los")).setOnClickListener {
                manager.dismissAlert(3)
                carNavigateTo(carContext, s.name.ifEmpty { s.title }, s.lat, s.lng)
            }.build())
            .addAction(Action.Builder().setTitle(tr("Nein")).setOnClickListener {
                manager.dismissAlert(3); de.koeven.meeterz.suggest.RouteSuggestions.dismissCurrent()
            }.build())
            .build()
        manager.showAlert(alert)
    }

    /**
     * „Fährt Annika bei dir mit?“ – Ja: gehört zum Konvoi und verschwindet von der Karte. Auch während der Führung
     * (vorher nie – wer erst nach dem Losfahren erkannt wurde, blieb draußen), nur nicht in der Minute nach ihrem Ende.
     */
    private fun askPassenger(f: de.koeven.meeterz.data.FriendRow): Boolean {
        if (System.currentTimeMillis() - navigationEndedAt < 60_000) return false
        if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) return false
        Diag.log("Mitfahrer-Frage: ${f.displayName}")
        val manager = carContext.getCarService(AppManager::class.java)
        val alert = Alert.Builder(2, CarText.create(tr("Fährt %@ bei dir mit?", f.firstName)), 20_000)
            .setSubtitle(CarText.create(tr("Dann gehört %@ zum Konvoi und verschwindet von der Karte", f.firstName)))
            .addAction(Action.Builder().setTitle(tr("Ja, fährt mit")).setOnClickListener {
                manager.dismissAlert(2); de.koeven.meeterz.social.Passengers.setRiding(f.friendId, true)
            }.build())
            .addAction(Action.Builder().setTitle(tr("Nein")).setOnClickListener { manager.dismissAlert(2) }.build())
            .build()
        manager.showAlert(alert)
        return true
    }

    val carMap = MapboxCarMap()
    private val mapLoader = MapboxCarMapLoader()
    private val trafficLayer = de.koeven.meeterz.ui.TrafficLayer.Car()

    init {
        lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onCreate(owner: LifecycleOwner) {
                NavigationController.carConnected = true
                de.koeven.meeterz.live.PushService.setInCar(true)   // Pushes zeigt jetzt das Auto (wie iOS, 22.12.)
                // Neue Fahrt; läuft schon eine Navigation (am Handy gestartet), setzt clearCurrent die Sperre gleich wieder (wie iOS)
                de.koeven.meeterz.suggest.RouteSuggestions.driveStart = null
                if (NavigationController.guidance.value == null) de.koeven.meeterz.suggest.RouteSuggestions.navigatedThisDrive = false
                MapboxNavigationApp.attach(owner)
                carMap.setup(carContext, MapInitOptions(carContext))
                carMap.registerObserver(mapLoader)
                carMap.registerObserver(trafficLayer)
                // Freie Fahrt: Standort auf der Straße auch ohne Route (wie CarPlay)
                if (ContextCompat.checkSelfPermission(carContext, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED) {
                    @Suppress("MissingPermission")
                    MapboxNavigationApp.current()?.startTripSession()
                }
            }

            override fun onDestroy(owner: LifecycleOwner) {
                NavigationController.carConnected = false
                de.koeven.meeterz.live.PushService.setInCar(false)
                de.koeven.meeterz.social.Passengers.reset()   // Mitfahrer gelten bis zum Trennen (wie CarPlay)
                de.koeven.meeterz.suggest.RouteSuggestions.newDrive()
                // Nur im Stand: Trennen während der Fahrt (Kabel, Funkloch) merkte sonst mitten auf der Straße einen
                // Parkplatz (wie iOS, 02.12.)
                val here = AppState.lastLocation
                if (here != null && here.hasSpeed() && here.speed > 2f)
                    de.koeven.meeterz.Diag.log("Android Auto während der Fahrt getrennt (${(here.speed * 3.6f).toInt()} km/h) – kein Parkplatz")
                else de.koeven.meeterz.suggest.Parking.save(here, "Android Auto")
                carMap.unregisterObserver(mapLoader)
                carMap.unregisterObserver(trafficLayer)
                MapboxNavigationApp.detach(owner)
            }
        })
    }

    override fun onNewIntent(intent: Intent) { handleNavigate(intent) }

    /**
     * Sprachbefehl über Assistant (iOS: „Mit Meeterz zu Lisa / nach Zuhause“): geo:-Adresse mit Koordinaten oder
     * Suchtext. Freunde (Live-Position), Favoriten und zuletzt angefahrene Ziele gehen vor, sonst Ortssuche.
     */
    private fun handleNavigate(intent: Intent) {
        if (intent.action != CarContext.ACTION_NAVIGATE) return
        val uri = intent.data ?: return
        val query = uri.getQueryParameter("q")?.trim().orEmpty()
        val coords = uri.schemeSpecificPart.substringBefore("?").split(",").mapNotNull { it.trim().toDoubleOrNull() }
        Diag.log("Sprachbefehl Navigation: ${query.ifEmpty { coords.joinToString() }}")
        // „Navigiere zur Tankstelle / Ladesäule / zum Café“: Liste entlang der Route statt irgendeines Treffers
        // (wie iOS „Tankstelle auf dem Weg mit Meeterz“; eigene Sätze erlaubt Android Auto nicht)
        stopCategory(query)?.let { category ->
            carContext.getCarService(ScreenManager::class.java).push(CarStopScreen(carContext, category))
            return
        }
        lifecycleScope.launch {
            val target = resolveVoiceTarget(query, coords)
            if (target == null) { CarToast.makeText(carContext, tr("Nichts gefunden: %@", query), CarToast.LENGTH_LONG).show(); return@launch }
            carNavigateTo(carContext, target.first, target.second, target.third)
        }
    }

    private fun stopCategory(query: String): de.koeven.meeterz.nav.PlaceSearch.Category? {
        val q = query.lowercase()
        return when {
            listOf("tankstelle", "tanken", "gas station", "station-service", "gasolinera", "benzinlik", "distributore").any { q.contains(it) } -> de.koeven.meeterz.nav.PlaceSearch.Category.GAS
            listOf("ladesäule", "ladestation", "ladepunkt", "charging", "borne de recharge", "punto de carga", "şarj", "ricarica").any { q.contains(it) } -> de.koeven.meeterz.nav.PlaceSearch.Category.CHARGING
            listOf("raststätte", "rastplatz", "rest area", "aire de repos", "área de servicio", "dinlenme", "area di servizio").any { q.contains(it) } -> de.koeven.meeterz.nav.PlaceSearch.Category.REST_AREA
            else -> null
        }
    }

    private suspend fun resolveVoiceTarget(query: String, coords: List<Double>): Triple<String, Double, Double>? {
        if (query.isEmpty()) return if (coords.size == 2 && (coords[0] != 0.0 || coords[1] != 0.0)) Triple(tr("Ziel"), coords[0], coords[1]) else null
        val q = query.lowercase()
        val live = AppState.hub.positions.value
        AppState.friends.value.filter { it.isAccepted }.firstOrNull { f ->
            f.displayName.lowercase() == q || f.firstName.lowercase() == q || f.handle.lowercase() == q
        }?.let { f -> live[f.friendId]?.let { return Triple(f.displayName, it.lat, it.lng) } }
        val home = setOf("zuhause", "nach hause", "home", "maison", "casa", "ev")
        AppState.favorites.items.value.firstOrNull { it.label.lowercase() == q || (q in home && it.kind == "home") || (q in setOf("arbeit", "work") && it.kind == "work") }
            ?.let { return Triple(it.label, it.lat, it.lng) }
        de.koeven.meeterz.suggest.Recents.items.value.firstOrNull { it.name.lowercase() == q }?.let { return Triple(it.name, it.lat, it.lng) }
        if (coords.size == 2 && (coords[0] != 0.0 || coords[1] != 0.0)) return Triple(query, coords[0], coords[1])
        val me = AppState.lastLocation
        return de.koeven.meeterz.nav.PlaceSearch.search(query, me?.latitude, me?.longitude).firstOrNull()?.let { Triple(it.name, it.lat, it.lng) }
    }

    override fun onCreateScreen(intent: Intent): Screen {
        handleNavigate(intent)
        // Führung beginnt oder endet (auch vom Handy aus): Bildschirm wechseln – erst nach dem Start-Bildschirm
        lifecycleScope.launch {
            var guidingShown = false
            NavigationController.guidance.collect { g ->
                val guiding = g != null
                if (guiding == guidingShown) return@collect
                guidingShown = guiding
                if (!guiding) { navigationEndedAt = System.currentTimeMillis(); de.koeven.meeterz.social.Convoy.reset() }
                val sm = carContext.getCarService(ScreenManager::class.java)
                sm.popToRoot()
                if (guiding) sm.push(GuidanceScreen(carContext, carMap))
            }
        }
        // Nachricht eines Freundes: kurz anzeigen und vorlesen (wie CarPlay)
        lifecycleScope.launch {
            AppState.messages.received.collect { m ->
                de.koeven.meeterz.Diag.log("Nachricht von ${m.firstName} angekommen (Auto verbunden)")   // wie iOS, 21.12.
                CarToast.makeText(carContext, "${m.firstName}: ${m.body}", CarToast.LENGTH_LONG).show()
                // Automatische Verspätung: kam sie gerade schon als Moment „verspätet sich“, nicht noch einmal vorlesen
                if (m.automatic) {
                    if (de.koeven.meeterz.sound.SoundMoments.lateRecentlyNotified(m.otherId)) return@collect
                    de.koeven.meeterz.sound.SoundMoments.noteLateNotified(m.otherId)
                }
                NavigationController.announce(tr("%@ schreibt: %@", m.firstName, m.body))
            }
        }
        // Story eines Freundes: im Auto nur ein kurzer Hinweis, nie das Bild (wie CarPlay)
        lifecycleScope.launch {
            de.koeven.meeterz.data.StoriesStore.received.collect { st ->
                CarToast.makeText(carContext, listOfNotNull(tr("%@ hat eine Story geteilt", st.firstName), st.placeName).joinToString(" · "),
                    CarToast.LENGTH_LONG).show()
            }
        }
        // Sound-Pack-Momente: kurzer Hinweis (CarPlay: friendNotice)
        lifecycleScope.launch {
            de.koeven.meeterz.sound.SoundMoments.notices.collect { n -> CarToast.makeText(carContext, n.text, CarToast.LENGTH_LONG).show() }
        }
        // Mitfahrer alle 10 s (schneller erkannt, wie CarPlay 09.12.)
        lifecycleScope.launch {
            while (true) {
                kotlinx.coroutines.delay(10_000)
                de.koeven.meeterz.social.Passengers.check { askPassenger(it) }
            }
        }
        // Alle 30 s (wie der CarPlay-Takt): „fährt auch hierher“, Konvoi
        lifecycleScope.launch {
            while (true) {
                kotlinx.coroutines.delay(30_000)
                de.koeven.meeterz.social.Convoy.announceHeadingHere { title, subtitle, _ ->
                    CarToast.makeText(carContext, "$title – $subtitle", CarToast.LENGTH_LONG).show()
                }
                de.koeven.meeterz.social.Convoy.check { text, _ -> CarToast.makeText(carContext, text, CarToast.LENGTH_LONG).show() }
            }
        }
        // Konvoi-Pause: Vorschlag eines Mitfahrenden mit „Dabei“ / „Nein“, Rückmeldungen als kurzer Hinweis
        lifecycleScope.launch {
            de.koeven.meeterz.social.ConvoyPause.prompt.collect { p ->
                if (p == null || carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) return@collect
                val manager = carContext.getCarService(AppManager::class.java)
                manager.showAlert(Alert.Builder(4, CarText.create(de.koeven.meeterz.social.ConvoyPause.title(p)), 45_000)
                    .setSubtitle(CarText.create(de.koeven.meeterz.social.ConvoyPause.subtitle(p)))
                    .addAction(Action.Builder().setTitle(tr("Dabei")).setOnClickListener {
                        manager.dismissAlert(4); de.koeven.meeterz.social.ConvoyPause.answer(p, true)
                    }.build())
                    .addAction(Action.Builder().setTitle(tr("Nein")).setOnClickListener {
                        manager.dismissAlert(4); de.koeven.meeterz.social.ConvoyPause.answer(p, false)
                    }.build())
                    .build())
            }
        }
        lifecycleScope.launch {
            AppState.routes.ended.collect { CarToast.makeText(carContext, it, CarToast.LENGTH_LONG).show() }
        }
        // Schnellere Route unterwegs (wie CarPlay): „x Min. sparen“ mit „Wechseln“ / „Behalten“, ohne Antwort behalten
        lifecycleScope.launch {
            NavigationController.faster.collect { f ->
                if (f == null) return@collect
                if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) { NavigationController.answerFaster(true); return@collect }
                val manager = carContext.getCarService(AppManager::class.java)
                manager.showAlert(Alert.Builder(5, CarText.create(tr("Schnellere Route – %lld Min. sparen", f.minutes)), 12_000)
                    .setSubtitle(CarText.create(tr("Auf die schnellere Route wechseln?")))
                    .addAction(Action.Builder().setTitle(tr("Wechseln")).setOnClickListener {
                        manager.dismissAlert(5); NavigationController.answerFaster(true)
                    }.build())
                    .addAction(Action.Builder().setTitle(tr("Behalten")).setOnClickListener {
                        manager.dismissAlert(5); NavigationController.answerFaster(false)
                    }.build())
                    .setCallback(object : androidx.car.app.model.AlertCallback {
                        override fun onCancel(reason: Int) = NavigationController.answerFaster(false)
                        override fun onDismiss() = Unit
                    })
                    .build())
            }
        }
        lifecycleScope.launch {
            de.koeven.meeterz.social.ConvoyPause.notices.collect { CarToast.makeText(carContext, it, CarToast.LENGTH_LONG).show() }
        }
        // Routenvorschlag (Termin oder häufiges Ziel): Hinweis mit „Los“ / „Nein“ (CarPlay: Vorschlagskarte)
        lifecycleScope.launch {
            AppState.scope.launch { de.koeven.meeterz.suggest.RouteSuggestions.refresh(force = true) }
            var shown: String? = null
            de.koeven.meeterz.suggest.RouteSuggestions.current.collect { s ->
                if (s == null || s.id == shown || NavigationController.guidance.value != null) return@collect
                shown = s.id
                showRouteSuggestion(s)
            }
        }
        // Nach dem Vorbeifahren an einer gemeldeten Gefahr: „Noch da?“ (wie CarPlay askStillThere)
        lifecycleScope.launch {
            de.koeven.meeterz.data.HazardStore.stillThere.collect { (id, kind) ->
                if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) return@collect
                val manager = carContext.getCarService(AppManager::class.java)
                manager.showAlert(Alert.Builder(4, CarText.create(tr("%@ noch da?", kind.title)), 12_000)
                    .setSubtitle(CarText.create(tr("Deine Antwort hilft anderen Fahrern")))
                    .addAction(Action.Builder().setTitle(tr("Noch da")).setOnClickListener {
                        manager.dismissAlert(4); AppState.scope.launch { de.koeven.meeterz.data.HazardStore.confirm(id, true) }
                    }.build())
                    .addAction(Action.Builder().setTitle(tr("Weg")).setOnClickListener {
                        manager.dismissAlert(4); AppState.scope.launch { de.koeven.meeterz.data.HazardStore.confirm(id, false) }
                    }.build())
                    .build())
            }
        }
        // Kurz vor dem Ziel: „Parken in der Nähe von X?“ – „Zeigen“ öffnet die Liste (wie CarPlay offerParking)
        lifecycleScope.launch {
            de.koeven.meeterz.nav.ParkingOffer.offers.collect { (lots, destination) ->
                if (carContext.carAppApiLevel < CarAppApiLevels.LEVEL_5) return@collect
                val manager = carContext.getCarService(AppManager::class.java)
                manager.showAlert(Alert.Builder(5, CarText.create(tr("Parken in der Nähe von %@?", destination.name)), 15_000)
                    .setSubtitle(CarText.create(tr("%lld Parkmöglichkeiten in der Nähe", lots.size)))
                    .addAction(Action.Builder().setTitle(tr("Zeigen")).setOnClickListener {
                        manager.dismissAlert(5)
                        carContext.getCarService(androidx.car.app.ScreenManager::class.java)
                            .push(de.koeven.meeterz.car.CarParkingScreen(carContext, lots, destination))
                    }.build())
                    .addAction(Action.Builder().setTitle(tr("Nein")).setOnClickListener { manager.dismissAlert(5) }.build())
                    .build())
            }
        }
        // Neuer Ladeplan unterwegs: Hinweis mit „Übernehmen“ (CarPlay: Navigationshinweis)
        lifecycleScope.launch {
            ChargeMonitor.suggestions.collect { sg -> showSuggestion(sg) }
        }
        return FreeDriveScreen(carContext, carMap)
    }
}
