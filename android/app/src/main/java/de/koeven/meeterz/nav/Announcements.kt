package de.koeven.meeterz.nav

import java.text.Normalizer

/*
 * Ansage-Regeln – 1:1 aus der iOS-App (LandmarkInstructions.swift, MeeterzSpeechSynthesizer.swift).
 * Änderungen hier immer auch dort nachziehen (und umgekehrt).
 */

private val THEN = Regex("""[,.]?\s+dann[\s,]""", RegexOption.IGNORE_CASE)
private val THEN_TAIL = Regex("""[,.]?\s+dann[\s,].*$""", RegexOption.IGNORE_CASE)
private val TURN_DIRECTIONS = setOf(Direction.LEFT, Direction.RIGHT, Direction.SHARP_LEFT, Direction.SHARP_RIGHT)

/** „An der nächsten Ampel rechts abbiegen“, „Am Ende der Straße rechts abbiegen“ (wie Apple Karten) */
object LandmarkInstructions {
    enum class Landmark { TRAFFIC_LIGHT, STOP_SIGN }

    const val JUNCTION_RADIUS = 50.0
    /** Bis hierhin gehören zwei Knoten zur selben Kreuzung (z. B. getrennte Fahrbahnen) */
    const val SAME_JUNCTION = 20.0

    fun rewrite(instruction: Voice, leg: LegState, maxDistance: Double = 800.0): String? {
        val upcoming = leg.upcoming ?: return null
        if (upcoming.type != ManeuverType.TURN && upcoming.type != ManeuverType.END_OF_ROAD) return null
        val direction = directionText(upcoming.direction) ?: return null
        if (instruction.distanceAlongStep <= 60 || leg.distanceRemaining >= maxDistance) return null
        if (instruction.text.contains("ampel", ignoreCase = true)) return null
        // Auffahrt: „links auf die Auffahrt A 59 Richtung Düsseldorf“ ist wichtiger als die Ampel (Nachfahrt 27.12.)
        if (instruction.text.contains("Auffahrt", ignoreCase = true)) return null

        // Kreuzungen vom aktuellen Standort bis einschließlich der Abbiegung
        val all = leg.current.junctions + upcoming.junctions.take(1)
        val maneuver = all.lastOrNull() ?: return null
        val ahead = all.dropLast(1).drop(minOf(leg.intersectionIndex + 1, maxOf(all.size - 1, 0)))

        fun mark(x: Junction) = if (x.trafficSignal) Landmark.TRAFFIC_LIGHT else if (x.stopSign) Landmark.STOP_SIGN else null
        fun dist(a: Junction, b: Junction) = meters(a.lat, a.lng, b.lat, b.lng)

        var found = mark(maneuver)
        var afterIt = false
        if (found == null) {
            val index = ahead.indexOfLast { mark(it) != null && dist(it, maneuver) <= JUNCTION_RADIUS }
            if (index >= 0) {
                val node = ahead[index]
                found = mark(node)
                val between = ahead.drop(index + 1)
                val isJunction = { x: Junction -> x.headings.size >= 3 }
                afterIt = dist(node, maneuver) > SAME_JUNCTION &&
                    (isJunction(node) || between.any { isJunction(it) && dist(it, maneuver) > SAME_JUNCTION })
            }
        }
        val road = upcoming.names.firstOrNull { it.isNotEmpty() }
        val onRoad = road?.let { " auf $it" } ?: ""
        val landmark = found ?: run {
            // Keine Ampel, kein Stoppschild, aber die Straße endet an der Abbiegung
            if (upcoming.direction !in TURN_DIRECTIONS || !roadEnds(maneuver) || instruction.text.contains("Ende", ignoreCase = true)) return null
            return "Am Ende der Straße $direction abbiegen$onRoad"
        }

        // Ampeln davor zählen – mehrere markierte Knoten derselben Kreuzung (≤ 50 m auseinander) als eine
        var before = 0
        var last: Junction? = null
        for (x in ahead) {
            if (dist(x, maneuver) <= JUNCTION_RADIUS) continue
            val marked = if (landmark == Landmark.TRAFFIC_LIGHT) x.trafficSignal else x.stopSign
            if (!marked) continue
            if (last != null && dist(last, x) <= JUNCTION_RADIUS) continue
            before++
            last = x
        }
        if (afterIt) {
            if (before != 0) return null
            val place = if (landmark == Landmark.TRAFFIC_LIGHT) "Direkt nach der Ampel" else "Direkt nach dem Stoppschild"
            return "$place $direction abbiegen$onRoad"
        }
        return phrase(landmark, before + 1, direction, road)
    }

    /** Endet die Straße hier? Ja, wenn keine Straße in Fahrtrichtung weitergeht (höchstens 35° Abweichung) */
    fun roadEnds(x: Junction): Boolean {
        val approach = x.approachIndex ?: return false
        if (approach !in x.headings.indices) return false
        val travel = (x.headings[approach] + 180) % 360
        x.headings.forEachIndexed { i, h -> if (i != approach && angleDiff(h, travel) <= 35) return false }
        return x.headings.size >= 2
    }

    fun phrase(landmark: Landmark, ordinal: Int, direction: String, road: String?): String? {
        val ordinals = listOf("nächsten", "zweiten", "dritten")
        if (ordinal !in 1..3) return null
        val place = when (landmark) {
            Landmark.TRAFFIC_LIGHT -> "An der ${ordinals[ordinal - 1]} Ampel"
            Landmark.STOP_SIGN -> "Am ${ordinals[ordinal - 1]} Stoppschild"
        }
        return "$place $direction abbiegen" + (road?.let { " auf $it" } ?: "")
    }

    fun directionText(d: Direction?) = when (d) {
        Direction.LEFT -> "links"; Direction.RIGHT -> "rechts"
        Direction.SLIGHT_LEFT -> "leicht links"; Direction.SLIGHT_RIGHT -> "leicht rechts"
        Direction.SHARP_LEFT -> "scharf links"; Direction.SHARP_RIGHT -> "scharf rechts"
        else -> null
    }
}

/** „Jetzt rechts abbiegen, dann links abbiegen“ nur, wenn die zweite Abbiegung sofort folgt (≤ 80 m) */
object ThenInstructions {
    const val MAX_GAP = 80.0
    /** Bis zu diesem Abstand wird eine zweite Abbiegung ohne eigene Vorankündigung mit angesagt */
    const val UNWARNED_GAP = 300.0

    /** [last]: letzte Ansage vor der Abbiegung – nur dort kommt die zweite Abbiegung ohne Vorankündigung dazu */
    fun apply(text: String, leg: LegState, last: Boolean = true): String {
        val first = leg.upcoming ?: return text
        if (leg.current.type == ManeuverType.DEPART) return text
        val hasThen = THEN.containsMatchIn(text)
        // Die Seite des Ziels („Dann befindet sich das Ziel auf der rechten Seite“) bleibt
        if (leg.followOn?.type == ManeuverType.ARRIVE) return text
        // Abfahrt, die sich gleich teilt: der Zweig gehört in die letzte Ansage (A 3 Köln/Arnheim, 27.12.)
        if (last) MotorwayDirection.split(leg)?.let { (side, target) ->
            val base = withoutThen(text).trimEnd('.', ' ')
            return base + if (base.contains(target, ignoreCase = true)) ", dann $side halten." else ", dann $side halten Richtung $target."
        }
        val second = leg.followOn
        if (second == null || !isTurn(second)) return if (hasThen) withoutThen(text) else text
        val direction = LandmarkInstructions.directionText(second.direction)
        // Zweite Abbiegung ohne eigene Vorankündigung (Mapbox sagt dort nur die letzte, und die kommt erst kurz davor als
        // „Jetzt links abbiegen“) – dann gehört sie hierher, auch mit mehr Abstand (Moers, 27.12. 14:57)
        if (last && isTurn(first) && direction != null && first.distance > MAX_GAP && first.distance <= UNWARNED_GAP && first.voice.size <= 1) {
            val at = if (first.junctions.drop(1).any { it.trafficSignal }) "an der Ampel " else ""
            return withoutThen(text).trimEnd('.', ' ') + ", dann $at$direction abbiegen."
        }
        if (!isTurn(first) || first.distance > MAX_GAP || direction == null) return if (hasThen) withoutThen(text) else text
        // Zweimal dieselbe Seite so kurz hintereinander ist in Wirklichkeit eine Abbiegung (wie iOS, 23.11.)
        if (side(first.direction) == side(second.direction)) return if (hasThen) withoutThen(text) else text
        if (hasThen) return text
        var base = text.trim()
        val period = base.endsWith(".")
        if (period) base = base.dropLast(1)
        return "$base, dann $direction abbiegen" + if (period) "." else ""
    }

    fun side(d: Direction?) = when (d) {
        Direction.RIGHT, Direction.SHARP_RIGHT, Direction.SLIGHT_RIGHT -> "rechts"
        Direction.LEFT, Direction.SHARP_LEFT, Direction.SLIGHT_LEFT -> "links"
        else -> null
    }

    fun isTurn(step: Step) = (step.type == ManeuverType.TURN || step.type == ManeuverType.END_OF_ROAD) && step.direction in TURN_DIRECTIONS

    fun withoutThen(text: String): String {
        val period = text.trim().endsWith(".")
        val cut = text.replace(THEN_TAIL, "")
        return cut + if (period && !cut.endsWith(".")) "." else ""
    }
}

/** Abseits der Autobahn gleich die nächste Abbiegung: „In 800 Metern rechts auf Hafenstraße abbiegen“ */
/**
 * Letzter Schliff (wie iOS, 23.11.): „In 400 Metern In Richtung A 40 nach Rechts abbiegen“ → „In 400 Metern rechts
 * abbiegen Richtung A 40“.
 */
/** Abbiegespur: kurzer Schritt auf die Spur, dann die eigentliche Abbiegung zur selben Seite (wie iOS SlipLane) */
object SlipLane {
    fun side(leg: LegState): String? {
        if (java.util.Locale.getDefault().language != "de") return null
        val lane = leg.upcoming ?: return null
        val turn = leg.followOn ?: return null
        if (lane.type !in listOf(ManeuverType.TURN, ManeuverType.CONTINUE, ManeuverType.END_OF_ROAD) || !ThenInstructions.isTurn(turn)
            || lane.distance > ThenInstructions.MAX_GAP) return null
        // Spur mit eigenen Ansagen: das Abbiegen sagt Mapbox selbst an (sonst doppelt, wie iOS 01.12.)
        if (lane.voice.isNotEmpty()) return null
        val side = ThenInstructions.side(lane.direction) ?: return null
        return side.takeIf { it == ThenInstructions.side(turn.direction) }
    }
}

object TurnPhrases {
    private val toward = Regex("""\b[Ii]n Richtung (.+?),? nach ([Ll]inks|[Rr]echts) abbiegen""")
    fun polish(text: String): String {
        if (java.util.Locale.getDefault().language != "de") return text
        val out = toward.find(text)?.let { m ->
            val dir = m.groupValues[2].lowercase()
            val target = m.groupValues[1].split(", ").first()
            val word = if (m.range.first == 0) dir.replaceFirstChar { it.uppercase() } else dir
            text.replaceRange(m.range, "$word abbiegen Richtung $target")
        } ?: text
        return out
    }
}

object ContinueInstructions {
    private val pattern = Regex("""^\s*(einen|einem|[0-9]+(?:[.,][0-9]+)?) (Meter|Metern|Kilometer|Kilometern) weiter (der Route folgen|auf [^,.]+)""", RegexOption.IGNORE_CASE)
    private val lowerFirst = setOf("Rechts", "Links", "Leicht", "Scharf", "Wenden", "An", "Am", "Auf", "Geradeaus", "Bei", "Im", "Nach", "Die", "Den", "Der")

    fun apply(text: String, leg: LegState): String {
        val onMotorway = leg.current.onMotorway || Regex("""auf der [AE] ?\d+""").containsMatchIn(text)
        val next = leg.upcoming ?: return text
        if (onMotorway || next.type == ManeuverType.ARRIVE) return text
        val maneuver = leg.current.voice.minByOrNull { it.distanceAlongStep }?.text ?: return text
        return rewrite(text, maneuver) ?: text
    }

    fun rewrite(text: String, maneuver: String): String? {
        val m = pattern.find(text) ?: return null
        var turn = maneuver.trim()
        // Keine Entfernung in der Abbiegeansage („In 400 Metern …“) – „In Richtung A 40 … abbiegen“ ist gut (27.12.)
        if (Regex("""^in [0-9]""").containsMatchIn(turn.lowercase()) || turn.lowercase().contains("weiter der route")) return null
        THEN_TAIL.find(turn)?.let { turn = turn.substring(0, it.range.first) + "." }
        val first = turn.split(" ").firstOrNull()
        if (first != null && first in lowerFirst) turn = first.lowercase() + turn.drop(first.length)
        val amount = m.groupValues[1].lowercase()
        val km = m.groupValues[2].lowercase().startsWith("kilo")
        val distance = if (amount == "einen" || amount == "einem") (if (km) "In einem Kilometer" else "In einem Meter")
        else "In $amount " + if (km) "Kilometern" else "Metern"
        return "$distance $turn"
    }
}

/** Autobahn: „rechts auf die Auffahrt A 42 Richtung Dortmund fahren“, „7 Kilometer weiter auf der A 42 fahren“ */
object MotorwayPhrases {
    fun apply(text: String, leg: LegState) = followRoad(onRamp(text, leg), leg)

    fun onRamp(text: String, leg: LegState): String {
        val next = leg.upcoming ?: return text
        if (!text.contains("Auffahrt", true) || text.contains("Ausfahrt", true)) return text
        val code = RoadNames.preferredCode(next.destinationCodes) ?: Regex("""\b[AE] ?\d+\b""").find(text)?.value ?: return text
        val side = when (next.direction) {
            Direction.RIGHT, Direction.SLIGHT_RIGHT, Direction.SHARP_RIGHT -> "rechts"
            Direction.LEFT, Direction.SLIGHT_LEFT, Direction.SHARP_LEFT -> "links"
            else -> null
        }
        return phrase(text, side, code, MotorwayDirection.joinFragments(next.destinations))
    }

    fun phrase(original: String, side: String?, code: String, targets: List<String>): String {
        var head = original.trim()
        var tail = ""
        Regex("""[.,]\s+dann[\s,]""", RegexOption.IGNORE_CASE).find(head)?.let {
            tail = head.substring(it.range.first); head = head.substring(0, it.range.first)
        }
        val prefix = Regex("""^In ([0-9.,]+|einem|einen) (Metern|Kilometern|Kilometer|Meter)""").find(head)?.value
        var core = listOfNotNull(side, "auf die Auffahrt", code).joinToString(" ")
        // Ein Ziel genügt, und nie die Autobahn selbst
        targets.firstOrNull { it.replace(" ", "") != code.replace(" ", "") }?.let { core += " Richtung $it" }
        core += " fahren"
        val sentence = prefix?.let { "$it $core" } ?: (core.take(1).uppercase() + core.drop(1))
        return sentence + tail.ifEmpty { "." }
    }

    fun followRoad(text: String, leg: LegState): String {
        if (!text.contains("der Route folgen", true)) return text
        val rampCode = RoadNames.preferredCode(leg.prior?.destinationCodes)?.takeIf { it.startsWith("A") || it.startsWith("E") }
        val code = RoadNames.preferredCode(leg.current.codes) ?: rampCode ?: return text
        if (!leg.current.onMotorway && code != rampCode) return text
        return text.replace(Regex("der Route folgen", RegexOption.IGNORE_CASE), "auf der $code fahren")
    }
}

/** Letzte Ansage an der Abbiegung: nur „Jetzt rechts abbiegen“ */
object FinalTurn {
    fun ready(leg: LegState) = leg.distanceRemaining <= 65 || leg.durationRemaining <= 5
    fun tooEarly(leg: LegState) = !(leg.current.onMotorway && leg.current.type != ManeuverType.OFF_RAMP) &&
        leg.upcoming?.let(::isTurn) == true && !ready(leg)

    fun apply(text: String, instruction: Voice, leg: LegState): String {
        val spoken = leg.current.voice
        val d = instruction.distanceAlongStep
        val isLast = spoken.none { it.distanceAlongStep < d - 1 }
        val isFirst = spoken.none { it.distanceAlongStep > d + 1 }
        val next = leg.upcoming ?: return text
        if (!isTurn(next)) return text
        val direction = LandmarkInstructions.directionText(next.direction) ?: return text
        if (Regex("^In [0-9]").containsMatchIn(instruction.text) || !isLast) return text
        if (leg.current.type == ManeuverType.DEPART && isFirst) return text
        return short(direction, text)
    }

    fun isTurn(step: Step) = ThenInstructions.isTurn(step) || (step.type == ManeuverType.CONTINUE && step.direction in TURN_DIRECTIONS)

    fun short(direction: String, text: String): String {
        var tail = ""
        THEN_TAIL.find(text)?.let { m ->
            var then = m.value.trim(' ', ',', '.')
            // „Dann, in 200 Metern, …“ kommt nicht gleich danach – und „Jetzt links abbiegen, dann in 200 Metern, Rechts
            // abbiegen“ war kein Satz (Nachfahrt 27.12.)
            if (Regex("""^dann,? in [0-9]""", RegexOption.IGNORE_CASE).containsMatchIn(then)) return "Jetzt $direction abbiegen."
            if (then.lowercase().startsWith("dann")) then = "dann" + then.drop(4)
            then = then.replace("dann, ", "dann ")
            val first = then.drop(5).firstOrNull()
            if (first != null && first.isUpperCase()) then = "dann " + then.drop(5).take(1).lowercase() + then.drop(6)
            tail = ", $then"
        }
        return "Jetzt $direction abbiegen$tail."
    }
}

/** Autobahn: erste Ansage einer Ausfahrt erst bei 2 km statt bei 3 km */
object MotorwayTiming {
    const val FIRST_DISTANCE = 2000.0
    const val DEFER_ABOVE = 2400.0

    sealed interface Decision {
        data object Skip : Decision
        data class Later(val instruction: Voice) : Decision
    }

    /** Auf der Autobahn gab es für diesen Abschnitt schon eine Ansage um 2 km (von Mapbox oder auf 2 km verschoben) */
    fun announcedAt2km(instruction: Voice, leg: LegState) =
        instruction.distanceAlongStep < 1600 && leg.current.onMotorway && leg.current.voice.any {
            // nur echte Vorankündigungen (ab 1 km, auch „In 1,5 km“ nach einem Kreuz), nicht „25 Kilometer weiter …“
            // am Abschnittsanfang (wie iOS, 01.12. / 08.12.)
            it.distanceAlongStep in 1000.0..5000.0 && it.distanceAlongStep < leg.current.distance - 100 &&
                it.distanceAlongStep > instruction.distanceAlongStep + 300
        }

    fun decide(instruction: Voice, leg: LegState): Decision? {
        val next = leg.upcoming ?: return null
        if (instruction.distanceAlongStep <= DEFER_ABOVE || next.type == ManeuverType.ARRIVE || !leg.current.onMotorway) return null
        val range = Regex("""^In [0-9.,]+ (Kilometern|Kilometer)""").find(instruction.text) ?: return null
        if (leg.current.voice.any { it.distanceAlongStep >= 1600 && it.distanceAlongStep < DEFER_ABOVE }) return Decision.Skip
        return Decision.Later(Voice(FIRST_DISTANCE, instruction.text.replaceRange(range.range, "In 2 Kilometern")))
    }
}

/** Mehrere Ansagen zur selben Abbiegung: Straßenname nur in der ersten; mittlere entfällt auf kurzen Stücken */
object StepAnnouncements {
    const val SHORT_STEP = 1000.0
    /** Erste und letzte Ansage eines Abschnitts näher beisammen als das: nur die letzte */
    const val CLOSE_PAIR = 40.0
    const val LANDMARK_FIRST_DISTANCE = 1000.0

    data class Position(val first: Boolean, val last: Boolean)

    fun position(instruction: Voice, leg: LegState): Position {
        val d = instruction.distanceAlongStep
        val motorway = leg.current.onMotorway
        val first = leg.current.voice.none { it.distanceAlongStep > d + 1 && (!motorway || it.distanceAlongStep <= MotorwayTiming.DEFER_ABOVE) }
        val last = leg.current.voice.none { it.distanceAlongStep < d - 1 }
        return Position(first, last)
    }

    fun withoutStreet(text: String, name: String?, code: String?): String {
        var out = text
        val n = name?.takeIf { it.isNotEmpty() }?.let { Regex.escape(it) }
        val c = code?.takeIf { it.isNotEmpty() && !it.startsWith("A") && !it.startsWith("E") }?.let { Regex.escape(it) }
        val patterns = mutableListOf<String>()
        if (n != null && c != null) patterns += listOf(" auf $n,? $c", " auf $c,? $n")
        if (n != null) patterns += " auf $n"
        if (c != null) patterns += " auf $c"
        for (p in patterns) out = out.replace(Regex(p + """(?=[\s.,]|$)"""), "")
        return out
    }
}

/** An Autobahnkreuzen kein „Auf A 57 links halten“, wenn man auf derselben Autobahn bleibt */
object MotorwayContinuation {
    fun staysOnMotorway(leg: LegState): Boolean {
        val next = leg.upcoming ?: return false
        if (next.type !in setOf(ManeuverType.FORK, ManeuverType.CONTINUE, ManeuverType.USE_LANE, ManeuverType.NEW_NAME)) return false
        // Gabelung mit links/rechts halten, um auf der Autobahn zu bleiben: ansagen (wie iOS, 09.12. A 44)
        if ((next.type == ManeuverType.FORK || next.type == ManeuverType.USE_LANE) &&
            next.direction != null && next.direction != Direction.STRAIGHT) return false
        if (!leg.current.onMotorway || next.junctions.firstOrNull()?.motorway != true) return false
        val before = leg.current.codes.map { it.replace(" ", "") }.toSet()
        val after = next.codes.map { it.replace(" ", "") }.toSet()
        if (before.isNotEmpty() && after.isNotEmpty()) return before.intersect(after).isNotEmpty()
        val names = leg.current.names.toSet()
        return names.isNotEmpty() && names.intersect(next.names.toSet()).isNotEmpty()
    }
}

/** Richtung bei Autobahnwechseln und Ausfahrten – nur in der ersten Ansage, nur das erste Ziel */
object MotorwayDirection {
    const val MAX_DISTANCE = 3200.0
    private const val WORD = """[\p{Lu}0-9][\p{L}0-9\-]*"""
    /** Ortsname, auch „Mülheim an der Ruhr“, „Frankfurt am Main“ (27.12.: „Richtung A 40 an der Ruhr“) */
    private const val NAME = "$WORD(?:(?: (?:an|am|im|in|bei|der|den|dem|ob|vor|auf|zum|zur|unter))* $WORD)*"
    private val directionTypes = setOf(ManeuverType.FORK, ManeuverType.OFF_RAMP, ManeuverType.ON_RAMP, ManeuverType.USE_LANE, ManeuverType.CONTINUE, ManeuverType.MERGE)

    fun add(text: String, leg: LegState, distanceAlongStep: Double): String? {
        if (leg.current.type == ManeuverType.DEPART || distanceAlongStep > MAX_DISTANCE) return null
        val next = leg.upcoming ?: return null
        if (next.type !in directionTypes || !leg.current.onMotorway) return null
        val spokenBefore = leg.current.voice.any { it.distanceAlongStep > distanceAlongStep + 1 && it.distanceAlongStep <= MotorwayTiming.DEFER_ABOVE }
        if (spokenBefore) return shortExit(withoutDirection(text))
        val first = branchTarget(leg) ?: joinFragments(next.destinations).firstOrNull() ?: return null
        val repaired = splitTarget(repairFragments(text), leg)
        if (fold(repaired).contains(fold(first))) return repaired
        return insert("Richtung $first", repaired)
    }

    private fun fold(s: String) = Normalizer.normalize(s, Normalizer.Form.NFD).replace(Regex("\\p{M}"), "").lowercase()

    fun insert(direction: String, text: String): String {
        var head = text.trim()
        var tail = ""
        Regex("""[.,]\s+dann[\s,]""", RegexOption.IGNORE_CASE).find(head)?.let {
            tail = head.substring(it.range.first); head = head.substring(0, it.range.first)
        }
        val period = tail.isEmpty() && head.endsWith(".")
        if (period) head = head.dropLast(1)
        return head + ", " + direction + (if (period) "." else "") + tail
    }

    fun joinFragments(raw: List<String>): List<String> {
        val out = mutableListOf<String>()
        var city: String? = null
        for (part in raw.map { it.trim() }.filter { it.isNotEmpty() }) {
            val c = city
            if (part.startsWith("-") && c != null) {
                if (out.lastOrNull() == c) out.removeAt(out.lastIndex)
                out += c + part
            } else {
                out += part
                city = part
            }
        }
        return out
    }

    fun withoutDirection(text: String) = repairFragments(text).replace(Regex(",? (?:in )?Richtung $NAME(?:, $NAME)*"), "")

    fun shortExit(text: String) = text.replace(Regex("""Auf [AB] ?\d+(?:, [AE] ?\d+)? über die Ausfahrt (\S+) abfahren"""), "An der Ausfahrt $1 abfahren")

    fun firstTargetOnly(text: String) = repairFragments(text).replace(Regex("(Richtung $NAME)(?:, $NAME)+"), "$1")

    /**
     * Abfahrt, die sich gleich danach teilt (≤ 1 km): Seite und Richtung des Zweigs, den die Route nimmt. Das Schild der
     * Abfahrt nennt beide Zweige – „Richtung Köln, Arnheim“ –, gekürzt auf das erste Ziel hieß es „Richtung Köln“,
     * die Route wollte nach Arnheim (27.12.).
     */
    fun split(leg: LegState): Pair<String, String>? {
        val ramp = leg.upcoming ?: return null
        val fork = leg.followOn ?: return null
        if (ramp.type != ManeuverType.OFF_RAMP || fork.type != ManeuverType.FORK || ramp.distance > 1000) return null
        val side = ThenInstructions.side(fork.direction) ?: return null
        return side to (joinFragments(fork.destinations).firstOrNull() ?: return null)
    }

    /**
     * Ziel des Zweigs – nur wenn das Schild der Abfahrt mehrere Ziele nennt und der Zweig auf eine Fernstraße führt
     * („A 3: Köln, Arnheim“). „Düsseldorf Flughafen, Lichtenbroich“ und danach „Ankunft“ bleibt beim Schild der Abfahrt.
     */
    private fun branchTarget(leg: LegState): String? {
        val ramp = leg.upcoming ?: return null
        val fork = leg.followOn ?: return null
        if (joinFragments(ramp.destinations).size < 2 || (fork.destinationCodes + fork.codes).isEmpty()) return null
        return split(leg)?.second
    }

    /** „Richtung Köln, Arnheim“ → Richtung des Zweigs (siehe [split]); sonst nur das erste Ziel */
    fun splitTarget(text: String, leg: LegState): String {
        val target = branchTarget(leg) ?: return firstTargetOnly(text)
        return repairFragments(text).replace(Regex("Richtung $NAME(?:, $NAME)*")) { "Richtung $target" }
    }

    fun repairFragments(text: String): String {
        val regex = Regex("""(\p{L}[\p{L}\-]*)((?:,\s*-\p{L}+)+)""")
        var result = text
        for (m in regex.findAll(text).toList().reversed()) {
            val parts = m.groupValues[2].split(",").map { it.trim() }
            result = result.replaceRange(m.range, joinFragments(listOf(m.groupValues[1]) + parts).joinToString(", "))
        }
        return result
    }
}

/** Nur den Straßennamen ansagen, nicht zusätzlich die Nummer; Autobahnen mit A-, nie mit E-Nummer */
object RoadNames {
    fun dropCodes(text: String, leg: LegState): String {
        var result = text
        for (step in listOfNotNull(leg.upcoming, leg.current)) {
            if (step.names.none { it.isNotBlank() } || step.codes.isEmpty() || step.onMotorway) continue
            for (code in step.codes) result = remove(code, result)
        }
        return result
    }

    fun preferredCode(codes: List<String>?): String? {
        val list = codes.orEmpty().filter { it.isNotBlank() }
        return list.firstOrNull(::isNational) ?: list.firstOrNull()
    }

    fun isNational(code: String) = Regex("""^A ?\d+""").containsMatchIn(code)

    fun dropEuropeanCodes(text: String, leg: LegState): String {
        val known = listOfNotNull(leg.prior, leg.current, leg.upcoming, leg.followOn).flatMap { it.codes + it.destinationCodes }.filter(::isNational)
        return dropEuropeanCodes(text, known)
    }

    fun dropEuropeanCodes(text: String, national: List<String>): String {
        val eCodes = Regex("""\bE ?\d+\b""").findAll(text).map { it.value }.toList()
        if (eCodes.isEmpty()) return text
        var out = text
        if (!Regex("""\bA ?\d+\b""").containsMatchIn(text)) {
            val known = national.map { it.replace(" ", "") }.toSet()
            if (known.size != 1) return text
            val digits = Regex("""\d+""").find(known.first())?.value ?: return text
            out = out.replaceFirst(eCodes[0], "A $digits")
            for (e in eCodes.drop(1)) out = remove(e, out)
            return out
        }
        for (e in eCodes) out = remove(e, out)
        return out
    }

    /** Nummer samt Trennzeichen entfernen: „Name/L 91“, „L 91/Name“, „Name (L 91)“, „Name, L 91“ */
    fun remove(code: String, text: String): String {
        val parts = code.split(" ").filter { it.isNotEmpty() }.map { Regex.escape(it) }
        if (parts.isEmpty()) return text
        val token = "\\b" + parts.joinToString("\\s?") + "\\b"
        var out = text
        for (p in listOf("\\s*\\(\\s*$token\\s*\\)", "\\s*[/,;]\\s*$token", "$token\\s*[/,;]\\s*")) out = out.replace(Regex(p), "")
        return out
    }
}

/**
 * Ablauf wie MeeterzSpeechSynthesizer.speak auf iOS: entscheidet je Mapbox-Ansage, ob sie entfällt, später kommt
 * oder mit welchem Text sie gesprochen wird.
 */
class Announcer {
    sealed interface Result {
        data class Skip(val reason: String) : Result
        data class Defer(val instruction: Voice) : Result
        data class Speak(val text: String) : Result
        /** Abbiegespur: jetzt „Rechts einordnen“, „Jetzt rechts abbiegen“ erst an der Kreuzung (Schritt laneStep) */
        data class SlipLane(val now: String, val atTurn: String, val laneStep: Int) : Result
        /** Letzte Ansage erst kurz vor der Abbiegung (FinalTurn.ready) */
        data class Late(val instruction: Voice) : Result
    }

    /** Abbiegung, deren erste Ansage schon „Am Ende der Straße …“ / „An der Ampel …“ war */
    private var landmarkAnnounced: String? = null
    /** Neu berechnet: erste Ansage der neuen Route ohne Losfahr-Satz (RerouteStart) */
    @Volatile var rerouted = false

    fun process(instruction: Voice, leg: LegState, deferred: Boolean = false): Result {
        if (MotorwayContinuation.staysOnMotorway(leg)) return Result.Skip("bleibt auf der Autobahn")
        if (!deferred) when (val d = MotorwayTiming.decide(instruction, leg)) {
            MotorwayTiming.Decision.Skip -> return Result.Skip("Autobahn, erst ab 2 km")
            is MotorwayTiming.Decision.Later -> return Result.Defer(d.instruction)
            null -> Unit
        }
        val position = StepAnnouncements.position(instruction, leg)
        val key = leg.upcoming?.let { "${leg.stepIndex}|${it.maneuverLat},${it.maneuverLng}" }
        if (!deferred && !position.first && !position.last && (leg.current.distance < StepAnnouncements.SHORT_STEP || (key != null && key == landmarkAnnounced))) {
            return Result.Skip("schon angekündigt")
        }
        // Erste und letzte Ansage kaum auseinander: nur die letzte (Flughafen, 27.12.: 164 m und 153 m)
        if (!deferred && position.first && !position.last && leg.current.type != ManeuverType.DEPART &&
            leg.current.voice.any { it.distanceAlongStep < instruction.distanceAlongStep && instruction.distanceAlongStep - it.distanceAlongStep < StepAnnouncements.CLOSE_PAIR })
            return Result.Skip("gleich danach die nächste")
        // Autobahn: nach der Ansage bei 2 km nur noch die an der Ausfahrt (wie iOS, 24.11.)
        if (!deferred && !position.last && MotorwayTiming.announcedAt2km(instruction, leg)) return Result.Skip("Autobahn, schon bei 2 km angesagt")
        // Abbiegespur (wie iOS, 24.11.): „Jetzt rechts abbiegen“ kam schon beim Einfädeln, an der Kreuzung nichts mehr
        if (position.last) SlipLane.side(leg)?.let { side ->
            return Result.SlipLane(side.replaceFirstChar { it.uppercase() } + " einordnen.", "Jetzt $side abbiegen.", leg.stepIndex + 1)
        }
        // „Jetzt rechts abbiegen“ erst an der Abbiegung (wie iOS): Mapbox sagt sie je nach Tempo 89–190 m vorher –
        // innerorts ist man da gerade erst auf der Abbiegespur (Lütticher Str., 24.11.)
        // Losfahr-Ansage („Auf X fahren. Dann rechts abbiegen“) nicht – die gehört an den Start
        if (position.last && !deferred && !(leg.current.type == ManeuverType.DEPART && position.first) && FinalTurn.tooEarly(leg))
            return Result.Late(instruction)
        val landmark = LandmarkInstructions.rewrite(instruction, leg,
            if (position.first) StepAnnouncements.LANDMARK_FIRST_DISTANCE else 800.0)
        if (landmark != null && position.first && !position.last) landmarkAnnounced = key
        // Mapbox' Doppel-Leerzeichen („Richtung A 44,  A 52“) stören die Muster dahinter
        var text = (landmark ?: instruction.text).replace(Regex("""\s{2,}"""), " ")
        if (rerouted && position.first && leg.current.type == ManeuverType.DEPART) {
            rerouted = false
            RerouteStart.trim(text)?.let { trimmed ->
                if (trimmed.isEmpty()) return Result.Skip("Losfahr-Satz nach Neuberechnung")
                text = trimmed
            }
        }
        // Erst die Abbiegung nach vorn holen, dann die Autobahn-Formulierung – so heißt die Auffahrt in 1 km und in 400 m
        // gleich (27.12.)
        text = ContinueInstructions.apply(text, leg)
        text = MotorwayPhrases.apply(text, leg)
        MotorwayDirection.add(text, leg, instruction.distanceAlongStep)?.let { text = it }
        text = MotorwayDirection.splitTarget(text, leg)
        text = RoadNames.dropCodes(text, leg)
        text = RoadNames.dropEuropeanCodes(text, leg)
        text = ThenInstructions.apply(text, leg, last = position.last)
        if (!position.first) leg.upcoming?.let { text = StepAnnouncements.withoutStreet(text, it.names.firstOrNull(), it.codes.firstOrNull()) }
        text = FinalTurn.apply(text, instruction, leg)
        text = TurnPhrases.polish(text)
        // Entfernung wie auf dem Bildschirm (Mapbox rundet „1,7 km“ zu „2 Kilometern“ – wie iOS, 03.12.)
        text = SpokenDistance.actual(text, leg.distanceRemaining)
        // Nach dem Kürzen blieb nur „Weiter.“ – sagt nichts (Moers, 27.12.)
        if (Regex("""^Weiter\.?$""").matches(text.trim())) return Result.Skip("nichts Neues")
        // Losfahren mit gleich folgender Abbiegung: Mapbox sagt für kurze Stücke nur diese eine Ansage – an der
        // Abbiegung selbst noch „Jetzt rechts abbiegen“ (wie iOS, 24.11.)
        if (position.first && position.last && leg.current.type == ManeuverType.DEPART && FinalTurn.tooEarly(leg))
            LandmarkInstructions.directionText(leg.upcoming?.direction)?.let { return Result.SlipLane(text, "Jetzt $it abbiegen.", leg.stepIndex) }
        return Result.Speak(text)
    }
}

/**
 * Die Zahl in der Ansage zur echten Entfernung bis zum Manöver, gerundet wie die Anzeige (wie iOS SpokenDistance):
 * Mapbox rundet im Text („In 2 Kilometern“ bei 1,7 km auf dem Bildschirm), und eine verschobene oder kurz verzögerte
 * Ansage nannte die Entfernung vom Auslösen, nicht vom Sprechen (03.12.).
 */
object SpokenDistance {
    private val inPattern = Regex("""^In ([0-9]+(?:[.,][0-9]+)?|einem|einen) (Kilometern|Kilometer|Metern|Meter)(?=[ ,.])""")
    private val alongPattern = Regex("""^([0-9]+(?:[.,][0-9]+)?|einen|Einen) (Kilometer|Meter)(?= weiter)""")

    fun actual(text: String, distance: Double): String {
        if (distance <= 0) return text
        inPattern.find(text)?.let { return text.replaceRange(it.range, "In " + phrase(distance, dative = true)) }
        alongPattern.find(text)?.let { return text.replaceRange(it.range, phrase(distance, dative = false).replaceFirstChar { c -> c.uppercase() }) }
        return text
    }

    /** Rundung wie ManeuverGuidance.rounded auf iOS: ab 10 km ganze km, ab 1 km eine Nachkommastelle, sonst 50/25/10 m */
    fun phrase(meters: Double, dative: Boolean): String {
        if (meters >= 1_000) {
            val km = if (meters >= 10_000) Math.round(meters / 1_000).toDouble() else Math.round(meters / 100) / 10.0
            // Ab 2 km krumme Werte als „ungefähr“ (wie iOS, 26.12.)
            if (km >= 2 && km != Math.floor(km)) return "ungefähr ${Math.round(km)}" + if (dative) " Kilometern" else " Kilometer"
            if (kotlin.math.abs(km - 1) < 0.05) return if (dative) "einem Kilometer" else "einen Kilometer"
            val number = if (km == Math.floor(km)) km.toInt().toString() else String.format(java.util.Locale.GERMANY, "%.1f", km)
            return number + if (dative) " Kilometern" else " Kilometer"
        }
        val step = if (meters > 300) 50 else if (meters > 100) 25 else 10
        return (Math.round(meters / step) * step).toString() + if (dative) " Metern" else " Meter"
    }
}

/** Nach einer Neuberechnung kein „Auf X Richtung Osten fahren“ (wie iOS RerouteStart, 26.12.) */
object RerouteStart {
    private val depart = Regex("""^[^.]*Richtung (?:Norden|Süden|Osten|Westen|Nordosten|Nordwesten|Südosten|Südwesten) fahren\.\s*""")
    private val inDistance = Regex("""^in [^,]+?(Metern|Kilometern|Kilometer),\s*""")

    /** null: Text übernehmen; "": Ansage entfällt */
    fun trim(text: String): String? {
        val m = depart.find(text) ?: return null
        var rest = text.substring(m.range.last + 1).trim()
        if (!rest.startsWith("Dann")) return rest
        rest = rest.removePrefix("Dann").trim(' ', ',')
        inDistance.find(rest)?.let { d ->
            val head = rest.substring(0, d.range.last + 1).replace(Regex(""",\s*$"""), " ")
            val tail = rest.substring(d.range.last + 1)
            rest = head + tail.replaceFirstChar { it.lowercase() }
        }
        return rest.replaceFirstChar { it.uppercase() }
    }
}
