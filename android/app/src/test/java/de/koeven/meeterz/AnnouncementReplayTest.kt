package de.koeven.meeterz

import com.mapbox.api.directions.v5.models.DirectionsResponse
import de.koeven.meeterz.nav.Announcer
import de.koeven.meeterz.nav.FinalTurn
import de.koeven.meeterz.nav.LegState
import de.koeven.meeterz.nav.MapboxRoute
import de.koeven.meeterz.nav.MotorwayTiming
import de.koeven.meeterz.nav.Voice
import de.koeven.meeterz.nav.meters
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Ansagen-Nachfahrt („Weniger Überraschungen auf der Fahrt“, 27.12.): fährt echte Mapbox-Routen aus testdata/routes
 * Ansage für Ansage nach – mit denselben Regeln wie im Auto (Announcer) und denselben Zeitpunkten wie der
 * NavigationController (Mapbox-Auslöser, verschobene Autobahnansage bei 2 km, letzte Ansage bei 65 m/5 s, Abbiegespur).
 *
 * Das Protokoll je Route steht in testdata/routes/<route>.ansagen.txt. Weicht es ab, schlägt der Test fehl und zeigt
 * die Unterschiede – eine Regeländerung ändert so sichtbar, was im Auto gesagt wird. Neue Erwartung: das Protokoll aus
 * build/replay/ (im Android-Bericht unter replay/) prüfen und nach testdata/routes/ übernehmen.
 */
class AnnouncementReplayTest {
    private val routes = File("../../testdata/routes")
    private val out = File("build/replay").apply { mkdirs() }

    @Test fun replayMatchesExpectation() {
        // Wie auf einem deutschen Handy – einige Regeln (Abbiegespur, „rechts abbiegen Richtung …“) gelten nur auf Deutsch
        java.util.Locale.setDefault(java.util.Locale.GERMANY)
        val files = routes.listFiles { f -> f.name.endsWith(".json") }.orEmpty().sortedBy { it.name }
        if (files.isEmpty()) fail("Keine Routen in ${routes.absolutePath}")
        val problems = mutableListOf<String>()
        for (file in files) {
            val name = file.nameWithoutExtension
            val transcript = replay(file.readText(), name)
            File(out, "$name.ansagen.txt").writeText(transcript)
            val expected = File(routes, "$name.ansagen.txt")
            if (!expected.exists()) { problems += "$name: keine Erwartung (neu)"; continue }
            val diff = diff(expected.readText().trimEnd().lines(), transcript.trimEnd().lines())
            if (diff.isNotEmpty()) problems += "$name:\n" + diff.joinToString("\n")
        }
        if (problems.isNotEmpty()) fail("Ansagen weichen ab:\n" + problems.joinToString("\n\n"))
    }

    /** Nachfahrt einer Route (erste Etappe) – gibt das Protokoll zurück */
    fun replay(json: String, name: String): String {
        val route = DirectionsResponse.fromJson(json).routes().first()
        val raw = route.legs()!!.first().steps()!!
        val steps = raw.map(MapboxRoute::step)
        val durations = raw.map { it.duration() }
        val announcer = Announcer()
        val lines = mutableListOf("# $name – ${"%.1f".format(route.distance() / 1000)} km, ${steps.size} Abschnitte")
        var pending: Triple<Int, Voice, Boolean>? = null          // Abschnitt, Ansage, erst kurz vor der Abbiegung
        var turn: Pair<Int, String>? = null                       // Abbiegespur: Abschnitt, an dessen Ende es gesagt wird
        var held: Voice? = null
        var lastSpoken: String? = null

        for (i in steps.indices) {
            val step = steps[i]
            fun leg(d: Double) = LegState(steps, i, d, intersectionIndex(step, step.distance - d),
                if (step.distance > 0) durations[i] * d / step.distance else 0.0)
            fun line(d: Double, spoken: String?, note: String?, original: String) {
                val head = "#$i ${d.toInt().toString().padStart(5)} m  "
                lines += head + when {
                    spoken == null -> "–  ($note)  ⟵ „$original“"
                    spoken == original -> "„$spoken“"
                    else -> "„$spoken“  ⟵ „$original“"
                }
                if (spoken != null) lastSpoken = spoken
            }
            fun handle(voice: Voice, d: Double, deferred: Boolean) {
                if (turn != null) { held = voice; line(d, null, "wartet bis nach dem Abbiegen", voice.text); return }
                when (val r = announcer.process(voice, leg(d), deferred)) {
                    is Announcer.Result.Skip -> line(d, null, r.reason, voice.text)
                    is Announcer.Result.Defer -> { pending = Triple(i, r.instruction, false); line(d, null, "auf 2 km verschoben", voice.text) }
                    is Announcer.Result.Late -> { pending = Triple(i, r.instruction, true); line(d, null, "bis kurz vor die Abbiegung verschoben", voice.text) }
                    is Announcer.Result.Speak -> line(d, r.text, null, voice.text)
                    is Announcer.Result.SlipLane -> { line(d, r.now, null, voice.text); turn = r.laneStep to r.atTurn }
                }
            }

            // Abbiegespur: „Jetzt … abbiegen“ an der Kreuzung (Ende des Spur-Abschnitts), danach die wartende Ansage
            turn?.let { (laneStep, text) ->
                if (i > laneStep) {
                    lines += "#$i     0 m  „$text“  (an der Kreuzung)"
                    lastSpoken = text; turn = null
                    held?.let { h -> held = null; handle(h, step.distance, true) }
                }
            }

            // Zeitpunkte im Abschnitt: Mapbox-Auslöser und die Schwellen, an denen Verschobenes gesprochen wird
            val ready = maxOf(65.0, if (durations[i] > 0) 5 * step.distance / durations[i] else 0.0)
            // (je Auslöser auch 1 m danach: dort prüft der NavigationController beim nächsten Fortschritt das Verschobene)
            val points = (step.voice.flatMap { listOf(it.distanceAlongStep, it.distanceAlongStep - 1) } +
                (MotorwayTiming.FIRST_DISTANCE + 30) + ready)
                .filter { it <= step.distance + 0.5 }.distinct().sortedDescending()
            for (d in points) {
                pending?.let { (s, voice, late) ->
                    if (s != i) { pending = null; return@let }
                    if (if (late) FinalTurn.ready(leg(d)) else d <= MotorwayTiming.FIRST_DISTANCE + 30) {
                        pending = null
                        handle(voice, d, true)
                    }
                }
                for (voice in step.voice.filter { kotlin.math.abs(it.distanceAlongStep - d) < 0.01 }) {
                    // Wie NavigationController: „X fahren. Dann <gerade Gesagtes>“ bringt nichts Neues
                    val tail = voice.text.substringAfter(". Dann ", "")
                    if (tail.isNotEmpty() && plain(tail) == lastSpoken?.let(::plain)) {
                        line(d, null, "wiederholt das gerade Gesagte", voice.text); continue
                    }
                    handle(voice, d, false)
                }
            }
        }
        return lines.joinToString("\n") + "\n"
    }

    /** Zuletzt passierte Kreuzung nach [traveled] Metern im Abschnitt (Abstände entlang der Kreuzungspunkte) */
    private fun intersectionIndex(step: de.koeven.meeterz.nav.Step, traveled: Double): Int {
        var along = 0.0
        var index = 0
        for (k in 1 until step.junctions.size) {
            val a = step.junctions[k - 1]; val b = step.junctions[k]
            along += meters(a.lat, a.lng, b.lat, b.lng)
            if (along <= traveled) index = k else break
        }
        return index
    }

    private fun plain(t: String) = t.lowercase().filter { it.isLetterOrDigit() }

    /** Zeilen, die fehlen (-) oder neu sind (+) – reicht, um eine Änderung im Bericht zu sehen */
    private fun diff(expected: List<String>, actual: List<String>): List<String> {
        val e = expected.toSet(); val a = actual.toSet()
        return expected.filter { it !in a }.map { "- $it" } + actual.filter { it !in e }.map { "+ $it" }
    }
}
