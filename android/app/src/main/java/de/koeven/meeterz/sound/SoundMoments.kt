package de.koeven.meeterz.sound

import de.koeven.meeterz.tr
import de.koeven.meeterz.Diag
import android.location.Location
import de.koeven.meeterz.AppState
import de.koeven.meeterz.data.FriendRow
import de.koeven.meeterz.data.LivePosition
import de.koeven.meeterz.ev.ChargePlanner
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import java.text.DateFormat
import java.util.Date
import kotlin.math.abs

/**
 * Wann ein Sound-Pack-Moment fällig ist – dieselben Regeln wie AppModel.checkSoundMoments / checkMeetupJourneys
 * und Passengers.encounter auf iOS. Läuft bei jeder eigenen Positionsmeldung und bei jeder Aktualisierung (30 s).
 */
object SoundMoments {
    /** Hinweis für Android Auto (CarPlay: friendNotice) */
    data class Notice(val moment: SoundMoment, val friend: FriendRow, val text: String)
    private val _notices = MutableSharedFlow<Notice>(extraBufferCapacity = 8)
    val notices: SharedFlow<Notice> = _notices

    // Begegnungen: zeitgleicher Abstand je Freund (seine Position gegen meine Position zu seinem Zeitstempel)
    private data class Sample(val ts: Double, val distance: Double, val sameDirection: Boolean?, val moving: Boolean, val friendMoving: Boolean,
                              val headingDiff: Double? = null)
    private val samples = mutableMapOf<String, MutableList<Sample>>()
    private val lastEncounter = mutableMapOf<String, Long>()

    // Treffen
    /** Schon abgespielte Momente je Treffen – über Neustarts hinweg (wie iOS, 09.12.) */
    private val announced: MutableSet<String> = object : java.util.LinkedHashSet<String>(
        AppState.appContextOrNull()?.getSharedPreferences("app", 0)?.getStringSet("sound.announced", null) ?: emptySet()) {
        override fun add(element: String): Boolean = super.add(element).also { if (it) save() }
        fun save() { AppState.appContextOrNull()?.getSharedPreferences("app", 0)?.edit()?.putStringSet("sound.announced", toList().takeLast(300).toSet())?.apply() }
    }
    private val departedPending = mutableSetOf<String>()
    private val lateSeen = mutableSetOf<String>()
    private val arrivedSeen = mutableSetOf<String>()
    private val meetupAway = mutableSetOf<String>()
    private val meetupDistance = mutableMapOf<String, Double>()
    private val journeyRoute = mutableMapOf<String, Boolean>()
    private val lateAnnounced = mutableMapOf<String, Long>()
    private val lateNotified = mutableMapOf<String, Long>()

    fun reset() {
        samples.clear(); lastFix.clear(); myAtLastFix.clear(); passedAt.clear(); lastEncounter.clear(); announced.clear(); meetupAway.clear(); meetupDistance.clear()
        journeyRoute.clear(); lateAnnounced.clear(); lateNotified.clear(); departedPending.clear(); lateSeen.clear(); arrivedSeen.clear()
    }

    /** Kam für diesen Freund gerade (≤ 3 Min.) schon eine Verspätung? Dann wird die automatische Nachricht nicht vorgelesen. */
    fun lateRecentlyNotified(id: String) = System.currentTimeMillis() - (lateNotified[id] ?: 0) < 180_000
    fun noteLateNotified(id: String) { lateNotified[id] = System.currentTimeMillis() }

    private fun clock(seconds: Long) = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(seconds * 1000))

    private suspend fun fire(moment: SoundMoment, f: FriendRow, text: String, cooldown: Long = 0, key: String = "") {
        Diag.log("Moment ${moment.raw}: $text")
        _notices.tryEmit(Notice(moment, f, text))
        SoundStore.trigger(moment, f.friendId, f.firstName, cooldown, key)
    }

    // Begegnung

    private val lastFix = mutableMapOf<String, Triple<Double, Double, Double>>()
    private val myAtLastFix = mutableMapOf<String, Pair<Double, Double>>()
    private val passedAt = mutableMapOf<String, Double>()


    private fun observe(id: String, p: LivePosition) {
        val list = samples.getOrPut(id) { mutableListOf() }
        if (list.isNotEmpty() && p.ts <= list.last().ts + 1) return
        val me = AppState.locationAt(p.ts) ?: return
        var same: Boolean? = null
        var headingDiff: Double? = null
        // Richtung des Freundes: gemeldeter Kurs, sonst aus seiner Spur – ohne Richtung wurde Aufholen in gleicher
        // Richtung als „an dir vorbeigefahren“ gemeldet (wie iOS, 22.11.)
        var heading = p.heading?.takeIf { it >= 0 }
        val prev = lastFix[id]
        if (heading == null && prev != null && p.ts - prev.third < 120 && ChargePlanner.distance(prev.first, prev.second, p.lat, p.lng) > 30)
            heading = ChargePlanner.bearing(prev.first, prev.second, p.lat, p.lng)
        val myPrev = myAtLastFix[id]
        if (prev != null && myPrev != null &&
            passedBetween(prev.first to prev.second, p.lat to p.lng, myPrev, me.latitude to me.longitude, p.ts - prev.third)) passedAt[id] = p.ts
        lastFix[id] = Triple(p.lat, p.lng, p.ts)
        myAtLastFix[id] = me.latitude to me.longitude
        if (heading != null && me.hasBearing() && me.speed > 2) {
            val diff = abs(((heading - me.bearing + 540) % 360) - 180)
            same = diff < 50
            headingDiff = diff
        }
        list += Sample(p.ts, ChargePlanner.distance(p.lat, p.lng, me.latitude, me.longitude), same, me.speed > 4, (p.speed ?: 0.0) > 3, headingDiff)
        list.removeAll { p.ts - it.ts > 600 }
    }

    /**
     * Fährt dicht mit mir (Mitfahrer): die letzten zeitgleichen Messpunkte (≥ 2) alle unter 150 m, mindestens einer in
     * Fahrt. Ein Halt (Ampel, Stau) unterbricht die Reihe nicht mehr – vorher dauerte die Erkennung oft 15 Min. (wie iOS).
     */
    fun isCompanion(id: String, minSamples: Int = 2, minSpan: Double = 0.0): Boolean {
        val list = samples[id] ?: return false
        val close = list.asReversed().takeWhile { it.distance < 150 && it.sameDirection != false }
        if (close.size < minSamples || close.none { it.moving }) return false
        // Wer in den letzten 5 Min. fahrend weit weg war, hat aufgeholt – fährt aber nicht bei mir mit (wie iOS)
        val newest = close.first().ts
        if (list.any { newest - it.ts < 300 && it.distance > 800 && it.friendMoving }) return false
        return newest - close.last().ts >= minSpan
    }

    /** Letzter zeitgleicher Abstand zu diesem Freund (Meter) */
    fun lastDistance(id: String): Double? = samples[id]?.lastOrNull()?.distance

    private enum class Encounter { PASS, CATCH_UP }

    /**
     * Strenger seit 09.12. („im Zweifel nichts“, wie iOS): vorbei nur bei echtem Gegenverkehr (≥ 135°) unter 150 m;
     * holt auf nur, wenn man danach zusammen fährt (zwei Messpunkte ≥ 20 s auseinander unter 150 m, ≤ 35°) und
     * vorher fahrend über 800 m weg war. Richtung unbekannt → nichts.
     */
    private fun encounter(id: String): Encounter? {
        val list = samples[id] ?: return null
        val now = list.lastOrNull() ?: return null
        if (!now.moving || !now.friendMoving || System.currentTimeMillis() / 1000.0 - now.ts > 60) return null
        if ((now.headingDiff ?: 0.0) >= 135 && now.distance < 150 && !isCompanion(id)) return Encounter.PASS
        if (passedAt[id]?.let { now.ts - it < 1 } == true && !isCompanion(id)) return Encounter.PASS
        if (list.size < 2) return null
        val prev = list[list.size - 2]
        val together = listOf(prev, now).all { it.distance < 150 && (it.headingDiff?.let { d -> d <= 35 } ?: false) && it.moving } &&
            now.ts - prev.ts >= 20
        if (!together) return null
        val wasFar = list.dropLast(2).any { prev.ts - it.ts < 300 && it.distance > 800 && it.friendMoving }
        return if (wasFar) Encounter.CATCH_UP else null
    }

    /** Bei jeder eigenen Positionsmeldung */
    suspend fun onLocation(loc: Location) {
        AppState.recordLocation(loc)
        de.koeven.meeterz.suggest.RouteSuggestions.arrivedCheck(loc.latitude, loc.longitude, loc.accuracy)
        val myMoving = loc.speed > 3
        val now = System.currentTimeMillis()
        checkJourneys()
        val live = AppState.hub.positions.value
        val riding = de.koeven.meeterz.social.Passengers.riding
        for (f in AppState.friends.value.filter { it.isAccepted && it.friendId !in riding }) {
            val p = live[f.friendId] ?: continue
            if (p.ageSeconds >= 45) continue
            val id = f.friendId
            observe(id, p)
            val speed = p.speed ?: 0.0

            // 1. Begegnung – höchstens alle 15 Min. je Freund
            if (myMoving && speed > 3 && p.ageSeconds < 30 && now - (lastEncounter[id] ?: 0) > 15 * 60_000) {
                encounter(id)?.let { e ->
                    lastEncounter[id] = now
                    if (e == Encounter.PASS) fire(SoundMoment.PASS, f, tr("%@ fährt gerade an dir vorbei", f.firstName), 15 * 60_000)
                    else fire(SoundMoment.CATCH_UP, f, tr("%@ fährt jetzt mit dir", f.firstName), 15 * 60_000)
                }
            }

            // 2./3. Treffpunkt: gleich da / angekommen – nur anstehende Treffen, nur wenn er vorher weg war
            for (m in AppState.meetups.accepted.filter { AppState.meetups.isPartner(id, it) && !AppState.routes.withdrew(id, it.lat, it.lng) }) {
                val at = m.meetAtSeconds
                if (at != null && abs(at - now / 1000) > 3 * 3600) continue
                val key = "${m.id}-$id"
                val d = m.distanceTo(p.lat, p.lng)
                val previous = meetupDistance[key]
                meetupDistance[key] = d
                if (d > 300) meetupAway += key
                if (key !in meetupAway) continue
                // Angekommen: zweimal in Folge unter 100 m oder dort stehend – nicht beim Vorbeifahren (wie iOS)
                val confirmed = d < 100 && (key in arrivedSeen || speed < 2)
                if (d < 100) arrivedSeen += key else arrivedSeen -= key
                if (confirmed && "arrived-$key" !in announced) {
                    announced += "arrived-$key"; announced += "soon-$key"
                    fire(SoundMoment.ARRIVED, f, tr("%@ ist am Treffpunkt angekommen", f.firstName), key = m.id)
                } else if (d > 150 && "soon-$key" !in announced) {
                    val route = AppState.routes.routes.value[id]?.takeIf { ChargePlanner.distance(it.destLat, it.destLng, m.lat, m.lng) < 300 }
                    // Nur aus seiner geteilten Route, und nur wenn er fährt und näher kommt (Luftlinien-Schätzung raus, wie iOS)
                    val eta = route?.let { (it.eta.epochSecond - now / 1000).toDouble() }
                    val approaching = previous != null && d < previous - 20
                    if (eta != null && eta > 60 && eta < 330 && speed > 2 && approaching) {
                        announced += "soon-$key"
                        fire(SoundMoment.SOON, f, tr("%@ ist in ca. 5 Min. am Treffpunkt", f.firstName), key = m.id)
                    }
                }
            }
        }
    }

    /** „Ist losgefahren“ und „verspätet sich“ aus den geteilten Routen der Treffpartner (auch im Stand) */
    suspend fun checkJourneys() {
        val nowS = System.currentTimeMillis() / 1000
        val friends = AppState.friends.value.associateBy { it.friendId }
        val routes = AppState.routes.routes.value
        val live = AppState.hub.positions.value
        for (m in AppState.meetups.accepted) {
            val at = m.meetAtSeconds
            if (at != null && abs(at - nowS) > 3 * 3600) continue
            for (id in AppState.meetups.partners(m)) {
                val f = friends[id] ?: continue
                val key = "${m.id}-$id"
                val route = routes[id]?.takeIf { ChargePlanner.distance(it.destLat, it.destLng, m.lat, m.lng) < 300 }
                val had = journeyRoute[key]
                journeyRoute[key] = route != null
                if (route == null) { departedPending -= key; continue }
                val eta = route.eta.epochSecond
                if (eta <= nowS) { departedPending -= key; continue }
                // Verspätet: nur bei verabredeter Uhrzeit und beim zweiten Blick in Folge (wie iOS, 09.12.)
                var isLate = false
                if (at != null) {
                    val reference = lateAnnounced[key] ?: at
                    val over = eta - reference >= if (lateAnnounced[key] == null) 5 * 60 else 10 * 60
                    isLate = over && key in lateSeen
                    if (over) lateSeen += key else lateSeen -= key
                }

                // Losgefahren: neue Route und er fährt wirklich (frische Position, > 10 km/h)
                val p = live[id]
                val alreadyThere = p?.let { m.distanceTo(it.lat, it.lng) < 300 } ?: false
                if (had == false && "departed-$key" !in announced && !alreadyThere) departedPending += key
                if (key in departedPending) {
                    if (alreadyThere || "departed-$key" in announced) departedPending -= key
                    else if (p != null && p.ageSeconds < 120 && (p.speed ?: 0.0) > 3) {
                        departedPending -= key
                        announced += "departed-$key"
                        if (!isLate) {
                            fire(SoundMoment.DEPARTED, f, tr("%@ ist losgefahren – Ankunft %@", f.firstName, clock(eta)), key = m.id)
                            continue
                        }
                    }
                }
                if (isLate) {
                    lateSeen -= key
                    lateAnnounced[key] = eta
                    if (lateRecentlyNotified(id)) continue
                    noteLateNotified(id)
                    fire(SoundMoment.LATE, f, tr("%@ verspätet sich – Ankunft %@", f.firstName, clock(eta)), key = "${m.id}-$eta")
                }
            }
        }
    }

    /** Mein Vorschlag wurde angenommen */
    suspend fun accepted(friendId: String, meetupId: String) {
        if (!announced.add("accepted-$meetupId")) return   // je Treffen einmal, auch über Neustarts
        val f = AppState.friends.value.firstOrNull { it.friendId == friendId } ?: return
        fire(SoundMoment.ACCEPTED, f, tr("%@ hat dein Treffen angenommen", f.firstName), key = meetupId)
    }
}

/**
 * Zwischen zwei Freundesmeldungen aneinander vorbeigefahren? (wie iOS Passengers.passedBetween, 09.12.)
 * Relative Bewegung als Gerade über ≤ 45 s: kleinster Abstand < 150 m, vorher aufeinander zu, danach auseinander,
 * beide Bewegungen ≥ 135° gegeneinander und je ≥ 100 m. Punkte als (lat, lng).
 */
fun passedBetween(f1: Pair<Double, Double>, f2: Pair<Double, Double>, m1: Pair<Double, Double>, m2: Pair<Double, Double>, seconds: Double): Boolean {
    if (seconds <= 0 || seconds > 45) return false
    val kx = 111_320 * kotlin.math.cos(Math.toRadians(m2.first))
    fun xy(p: Pair<Double, Double>) = (p.second - m2.second) * kx to (p.first - m2.first) * 111_320
    val a1 = xy(f1); val a2 = xy(f2); val b1 = xy(m1); val b2 = xy(m2)
    val fx = a2.first - a1.first; val fy = a2.second - a1.second
    val mx = b2.first - b1.first; val my = b2.second - b1.second
    val fl = kotlin.math.hypot(fx, fy); val ml = kotlin.math.hypot(mx, my)
    if (fl < 100 || ml < 100) return false
    if ((fx * mx + fy * my) / (fl * ml) > kotlin.math.cos(Math.toRadians(135.0))) return false
    val r1x = a1.first - b1.first; val r1y = a1.second - b1.second
    val r2x = a2.first - b2.first; val r2y = a2.second - b2.second
    val dx = r2x - r1x; val dy = r2y - r1y
    if (r1x * dx + r1y * dy >= 0 || r2x * dx + r2y * dy <= 0) return false
    val t = (-(r1x * dx + r1y * dy) / (dx * dx + dy * dy)).coerceIn(0.0, 1.0)
    return kotlin.math.hypot(r1x + t * dx, r1y + t * dy) < 150
}
