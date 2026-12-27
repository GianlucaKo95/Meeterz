import AVFoundation
import CallKit
import AudioToolbox
import Combine
import CoreLocation
import MapboxDirections
import MapboxNavigationCore
import Turf

/// Sprachstimmen in der Sprache der App auf dem Gerät. Siri-Stimmen stellt Apple Apps nicht zur Verfügung;
/// wir nutzen die besten installierten Systemstimmen (Premium > Erweitert > Standard).
enum VoiceCatalog {
    static let key = "nav.voice"          // leer = automatisch die beste Stimme

    /// Sprache der Ansagen = Sprache der App (de, en, fr, es, pt, tr, it; sonst en)
    static var language: String { Locale.navigation.language.languageCode?.identifier ?? "en" }

    /// Nur die normalen Systemstimmen – ohne Spaß-Stimmen wie „Eddy“ oder „Grandma“
    static var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) }
            .filter { $0.identifier.contains("com.apple.voice") || $0.identifier.contains("ttsbundle") }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    static var best: AVSpeechSynthesisVoice? {
        // Bevorzugt die Variante der eigenen Region (z. B. de-DE, en-GB, pt-BR), sonst die beste der Sprache
        let region = Locale.current.region?.identifier ?? ""
        return voices.first(where: { $0.language == "\(language)-\(region)" }) ?? voices.first
    }

    /// Gewählte Stimme, sonst die beste verfügbare
    static var selected: AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: key), !id.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: id),
           voice.language.hasPrefix(language) { return voice }   // gewählte Stimme passt nicht mehr zur Sprache → automatisch
        return best
    }

    static var hasBetterThanDefault: Bool { voices.contains { $0.quality.rawValue >= AVSpeechSynthesisVoiceQuality.enhanced.rawValue } }

    static func label(for quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: String(localized: "Premium")
        case .enhanced: String(localized: "Erweitert")
        default: String(localized: "Standard")
        }
    }
}

/// Sprachansagen der Navigation mit der gewählten Stimme (iPhone und CarPlay teilen sich diese Instanz).
@MainActor
final class MeeterzSpeechSynthesizer: NSObject, SpeechSynthesizing {
    static let shared = MeeterzSpeechSynthesizer()

    private let subject = PassthroughSubject<VoiceInstructionEvent, Never>()
    var voiceInstructions: AnyPublisher<VoiceInstructionEvent, Never> { subject.eraseToAnyPublisher() }

    /// Wie Apple Karten: alle Ansagen, nur Warnungen (Unfall, Stau, Sperrung) oder keine – bleibt über Fahrten erhalten
    enum VoiceMode: String, CaseIterable {
        case all, alertsOnly, off
        var next: VoiceMode { self == .all ? .alertsOnly : (self == .alertsOnly ? .off : .all) }
        var symbol: String {
            switch self {
            case .all: "speaker.wave.2.fill"
            case .alertsOnly: "speaker.badge.exclamationmark.fill"
            case .off: "speaker.slash.fill"
            }
        }
        var title: String {
            switch self {
            case .all: String(localized: "Alle Ansagen")
            case .alertsOnly: String(localized: "Nur Warnungen")
            case .off: String(localized: "Ansagen aus")
            }
        }
    }
    static let modeKey = "nav.voiceMode"
    /// Knöpfe auf iPhone und CarPlay zeigen den Wechsel des jeweils anderen
    static let modeChanged = Notification.Name("MeeterzVoiceModeChanged")
    static let mutedKey = "nav.muted"   // alter Schalter (an/aus) – beim ersten Lesen übernommen

    var mode: VoiceMode = {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: MeeterzSpeechSynthesizer.modeKey), let m = VoiceMode(rawValue: raw) { return m }
        return d.bool(forKey: MeeterzSpeechSynthesizer.mutedKey) ? .off : .all
    }() {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            if mode != .all, isSpeaking { interruptSpeaking() }
            Diag.log("Sprachansagen: \(mode.rawValue)")
            NotificationCenter.default.post(name: Self.modeChanged, object: nil)
            if mode == .all, oldValue != .all { repeatCurrent() }
        }
    }

    /// Für Mapbox (SpeechSynthesizing): stumm = keine Abbiegeansagen
    var muted: Bool {
        get { mode != .all }
        set { mode = newValue ? .off : .all }
    }
    var volume: VolumeMode = .system
    var isSpeaking: Bool { playing != nil }
    var locale: Locale? = Locale.navigation
    var managesAudioSession = true

    // Ansagen werden erst vollständig in Ton umgerechnet und dann selbst abgespielt (statt direkt über
    // AVSpeechSynthesizer zu sprechen). Ursache der Probleme vom 28.10.: Mit dem direkten Sprechen schaltete Meeterz die
    // Audiositzung ein, bevor die Stimme überhaupt Ton lieferte (Stimme laden, Satz berechnen). Das Auto schaltete die
    // Musik stumm, und es kam erst nichts – darum gab es einen festen Vorlauf von 2 s, der jede Ansage verspätete und
    // die erste trotzdem nicht rettete. Jetzt ist der Ton fertig, bevor die Musik leiser wird; die Audiositzung ist
    // genau so lange aktiv, wie die Ansage dauert – das Auto sieht klar, wann sie beginnt und endet.
    private let renderer = AVSpeechSynthesizer()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var playerFormat: AVAudioFormat?

    private struct Item {
        let id = UUID()
        var text: String
        let instruction: SpokenInstruction?
    }
    private var queue: [Item] = []
    /// Auf 2 km verschobene Autobahn-Ansage und das Abo auf den Fortschritt, das sie zur richtigen Stelle auslöst
    private var speakingDeferred = false
    private var deferredSubscription: AnyCancellable?
    /// Abbiegung, deren erste Ansage schon „Am Ende der Straße …“ / „An der Ampel …“ war
    private var landmarkAnnounced: String?

    private func deferUntil2km(_ instruction: SpokenInstruction, stepIndex: Int) {
        deferUntil(instruction, stepIndex: stepIndex) { $0.distanceRemaining <= MotorwayTiming.firstDistance + 30 }
    }

    /// Ansage zurückhalten, bis `ready` für den Abschnitt zutrifft
    private func deferUntil(_ instruction: SpokenInstruction, stepIndex: Int, ready: @escaping (RouteStepProgress) -> Bool) {
        let routeId = navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress.routeId
        deferredSubscription = navigationProvider.mapboxNavigation.navigation().routeProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, let progress = state?.routeProgress else { return }
                    let leg = progress.currentLegProgress
                    // Schritt vorbei oder neue Route (gleiche Schrittnummer reicht nicht)
                    guard leg.stepIndex == stepIndex, progress.routeId == routeId else { self.deferredSubscription = nil; return }
                    guard ready(leg.currentStepProgress) else { return }
                    self.deferredSubscription = nil
                    self.speakingDeferred = true
                    self.speak(instruction, during: leg, locale: self.locale)
                    self.speakingDeferred = false
                }
            }
    }
    /// „Jetzt rechts abbiegen“, sobald man auf der Abbiegespur kurz vor der Kreuzung ist
    private var slipLaneSubscription: AnyCancellable?
    /// Ansagen, die Mapbox schon auf der Spur bringt – kommen erst nach „Jetzt … abbiegen“
    private var heldForTurn: (SpokenInstruction, RouteLegProgress, Locale?)?

    /// Gemessen am echten Abstand zum Abbiegepunkt der Kreuzung, nicht an Mapbox' Abschnitten: Mapbox wertet schon das
    /// Einfahren in die Spur als Abbiegen, springt weiter und sagte „In 800 Metern links halten“, bevor man überhaupt
    /// abgebogen war; „Jetzt rechts abbiegen“ fiel dann ganz weg (Lütticher Str., 29.11./02.12.)
    private func turnAtIntersection(side: String, laneStepIndex: Int) {
        let navigation = navigationProvider.mapboxNavigation.navigation()
        guard let progress = navigation.currentRouteProgress?.routeProgress,
              laneStepIndex + 1 < progress.currentLegProgress.leg.steps.count else { return }
        let next = progress.currentLegProgress.leg.steps[laneStepIndex + 1]
        let corner = CLLocation(latitude: next.maneuverLocation.latitude, longitude: next.maneuverLocation.longitude)
        let routeId = progress.routeId
        let until = Date().addingTimeInterval(120)
        var closest = Double.infinity
        var turnSpoken = false
        slipLaneSubscription = navigation.locationMatching
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let here = state.location
                    let distance = here.distance(from: corner)
                    closest = min(closest, distance)
                    if navigation.currentRouteProgress?.routeProgress.routeId != routeId || Date() > until {
                        Diag.log("Abbiegespur: beendet (neue Route oder zu lange), wartende Ansage verworfen")
                        self.finishTurn(release: false)
                    } else if distance <= 35, !turnSpoken {
                        turnSpoken = true
                        self.announce("Jetzt \(side) abbiegen.")
                    } else if closest < 60, distance > closest + 40 {
                        // Hinter der Kreuzung: wartende Ansage nur, wenn man wirklich auf der Route abgebogen ist –
                        // wer anders gefahren ist, bekommt kein „In 800 Metern links halten“ mehr (02.12.)
                        let off = next.shape
                            .flatMap { $0.closestCoordinate(to: here.coordinate) }
                            .map { $0.coordinate.distance(to: here.coordinate) } ?? .infinity
                        Diag.log("Abbiegespur: hinter der Kreuzung, \(Int(off)) m neben der Route")
                        self.finishTurn(release: off <= 20)
                    }
                }
            }
    }

    private func finishTurn(release: Bool) {
        slipLaneSubscription = nil
        guard let (instruction, leg, locale) = heldForTurn else { return }
        heldForTurn = nil
        if release {
            // Was Mapbox inzwischen schon sagen wollte (z. B. die nächste Abbiegung) jetzt nachholen
            speak(instruction, during: leg, locale: locale)
        } else {
            Diag.log("Wartende Ansage verworfen: \(instruction.text)")
        }
    }
    private var playing: Item?
    private var lastEndedAt = Date.distantPast

    override private init() {
        super.init()
        engine.attach(player)
        renderer.delegate = self
        // Stimme während der Fahrt warm halten: Nach ~30 s ohne Ansage brauchte das Umrechnen oft über 1,5 s
        // („Ansage-Berechnung hängt“, 10 von 64 Ansagen im Log 06.–08.12., immer nach einer Pause) – dann kam die Ansage
        // spät, auf der Autobahn 100–300 m nach der angezeigten Entfernung. Ein kurzer verworfener Satz alle 20 s hält
        // sie geladen.
        keepWarm = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Den Umrechner selbst warm halten – ein zweiter Synthesizer half nicht (09.12.: trotzdem „hängt“ mitten
                // in der Fahrt, 18:20). Auch schon mit CarPlay ohne Navigation, sonst hängt die erste Ansage nach dem Start.
                guard let self, self.mode != .off,
                      AppModel.shared.navigation.isNavigating || CarPlayController.shared.isConnected,
                      self.playing == nil, self.rendering == nil, Date().timeIntervalSince(self.warmedAt) > 18 else { return }
                self.warmedAt = Date()
                let utterance = AVSpeechUtterance(string: Self.warmText)
                utterance.voice = VoiceCatalog.selected ?? AVSpeechSynthesisVoice(language: VoiceCatalog.language)
                self.renderer.write(utterance) { _ in }
            }
        }
        callObserver.setDelegate(self, queue: .main)
        // Audioweg geändert (z. B. CarPlay getrennt): Engine hält an – beim nächsten Mal neu verbinden
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engineReconfigured() }
        }
    }

    // MARK: Telefonat

    /// Während eines Telefonats (auch FaceTime/WhatsApp über CallKit) schweigt die Navigation – wie bei Apple Karten.
    /// Unsere Audiositzung mischt sich mit anderen (damit Musik nur leiser wird); deshalb unterbricht iOS sie bei einem
    /// Anruf nicht von selbst, und die Ansage lief mitten ins Gespräch.
    private let callObserver = CXCallObserver()
    var inCall: Bool { callObserver.calls.contains { !$0.hasEnded } }

    /// Neue Route: Stimme schon jetzt laden. Die erste Berechnung dauerte 2,5–5 s, und die nächste Ansage kam oft
    /// vorher und ersetzte sie – die erste Ansage nach Start oder Neuberechnung fiel weg (Log 23.11.).
    func prepareIncomingSpokenInstructions(_ instructions: [SpokenInstruction], locale: Locale?) {
        guard mode != .off, Date().timeIntervalSince(warmedAt) > 600 else { return }
        warmedAt = Date()
        let utterance = AVSpeechUtterance(string: "Los")
        utterance.voice = VoiceCatalog.selected ?? AVSpeechSynthesisVoice(language: VoiceCatalog.language)
        warmer.write(utterance) { _ in }   // eigener Synthesizer, der Ton wird verworfen
    }
    private let warmer = AVSpeechSynthesizer()
    private var keepWarm: Timer?
    /// Am Ziel angekommen: die nächsten 15 s keine Abbiegehinweise mehr (Nachzügler der letzten Neuberechnung).
    /// Zeitlich statt „bis zur nächsten Fahrt“ – sonst könnte die erste Ansage einer neuen Fahrt verloren gehen.
    var arrivedAt: Date = .distantPast
    /// Neu berechnet: die erste Ansage der neuen Route ohne Losfahr-Satz (RerouteStart)
    var rerouted = false
    private var lastInstruction: (text: String, at: Date)?
    /// Zuletzt von Mapbox gekommene Ansage (auch stumm) – wird beim Einschalten für den aktuellen Abschnitt wiederholt
    private var lastHeard: (instruction: SpokenInstruction, stepIndex: Int, route: String)?

    /// Wie Apple Karten: beim Einschalten der Ansagen gleich sagen, was als Nächstes kommt (Entfernung wie jetzt)
    private func repeatCurrent() {
        guard let progress = navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress,
              let last = lastHeard, last.stepIndex == progress.currentLegProgress.stepIndex,
              last.route == "\(progress.routeId)" else { return }
        Diag.log("Ansagen eingeschaltet: aktuelle Ansage wiederholen")
        lastInstruction = nil
        speakingDeferred = true
        speak(last.instruction, during: progress.currentLegProgress, locale: locale)
        speakingDeferred = false
    }
    nonisolated static func plain(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }
    private var arrived: Bool { Date().timeIntervalSince(arrivedAt) < 15 }
    nonisolated static let warmText = "Los, los."
    private var warmedAt = Date.distantPast

    func speak(_ instruction: SpokenInstruction, during legProgress: RouteLegProgress, locale: Locale?) {
        if arrived {
            Diag.log("Ansage verworfen (schon angekommen): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        if let route = navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress.routeId {
            lastHeard = (instruction, legProgress.stepIndex, "\(route)")
        }
        // „X fahren. Dann <gerade Gesagtes>“ direkt nach dem Gesagten: nichts Neues – auslassen (09.12. 17:19: erst
        // „Auf die Auffahrt … abbiegen“, 4 s später „Auf Brüsseler Straße … fahren. Dann Auf die Auffahrt … abbiegen“)
        if let last = lastInstruction, Date().timeIntervalSince(last.at) < 30,
           let tail = instruction.text.range(of: ". Dann ").map({ String(instruction.text[$0.upperBound...]) }),
           Self.plain(tail) == Self.plain(last.text) {
            Diag.log("Ansage ausgelassen (wiederholt das gerade Gesagte): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        lastInstruction = (instruction.text, Date())
        // Abbiegespur: bis man hinter der Kreuzung ist, wartet alles Weitere (nur die neueste Ansage zählt)
        if slipLaneSubscription != nil {
            heldForTurn = (instruction, legProgress, locale)
            Diag.log("Ansage wartet bis nach dem Abbiegen: \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        guard !muted, !inCall else {
            if inCall, !muted {
                // Wie Apple Karten: statt der Ansage nur ein kurzer Ton, der das Gespräch kaum stört
                AudioServicesPlaySystemSound(1103)
                Diag.log("Ansage im Telefonat durch kurzen Ton ersetzt: \(instruction.text)")
            }
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        // An Autobahnkreuzen kein „Auf A 57 links halten“, wenn man auf derselben Autobahn bleibt
        if MotorwayContinuation.staysOnMotorway(legProgress) {
            Diag.log("Ansage ausgelassen (bleibt auf der Autobahn): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        // Autobahn: erste Ansage einer Ausfahrt erst bei 2 km (Mapbox sagt sie schon bei ~3 km)
        if !speakingDeferred, let decision = MotorwayTiming.decide(instruction, legProgress: legProgress) {
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            switch decision {
            case .skip:
                Diag.log("Ansage ausgelassen (Autobahn, erst ab 2 km): \(instruction.text)")
            case .later(let later):
                Diag.log("Ansage auf 2 km verschoben: \(instruction.text)")
                deferUntil2km(later, stepIndex: legProgress.stepIndex)
            }
            return
        }
        let position = StepAnnouncements.position(of: instruction, in: legProgress)
        let maneuverKey = legProgress.upcomingStep.map { "\(legProgress.stepIndex)|\($0.maneuverLocation.latitude),\($0.maneuverLocation.longitude)" }
        // Mittlere Ansage („In 400 Metern …“) entfällt auf Abschnitten unter 1 km – und wenn die erste schon
        // „Am Ende der Straße …“ / „An der Ampel …“ war (05.11.: drei Ansagen auf kurzen Stücken waren zu viel)
        if !speakingDeferred, !position.first, !position.last,
           legProgress.currentStep.distance < StepAnnouncements.shortStep || (maneuverKey != nil && maneuverKey == landmarkAnnounced) {
            Diag.log("Ansage ausgelassen (schon angekündigt): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        // Erste und letzte Ansage kaum auseinander: nur die letzte (Flughafen, 27.12.: 164 m und 153 m)
        if !speakingDeferred, position.first, !position.last, legProgress.currentStep.maneuverType != .depart,
           (legProgress.currentStep.instructionsSpokenAlongStep ?? []).contains(where: {
               $0.distanceAlongStep < instruction.distanceAlongStep
                   && instruction.distanceAlongStep - $0.distanceAlongStep < StepAnnouncements.closePair }) {
            Diag.log("Ansage ausgelassen (gleich danach die nächste): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        // Autobahn: nach der Ansage bei 2 km nur noch die an der Ausfahrt – „In 800 Metern …“ dazwischen ist überflüssig (24.11.)
        if !speakingDeferred, !position.last, MotorwayTiming.announcedAt2km(instruction, legProgress: legProgress) {
            Diag.log("Ansage ausgelassen (Autobahn, schon bei 2 km angesagt): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        // Abbiegespur: beim Einfädeln nur „Rechts einordnen“, das „Jetzt rechts abbiegen“ an der Kreuzung selbst
        if position.last, !speakingDeferred, let side = SlipLane.side(legProgress) {
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            Diag.log("Abbiegespur: „\(instruction.text)“ → einordnen, Abbiegen an der Kreuzung")
            announce(side.prefix(1).uppercased() + side.dropFirst() + " einordnen.")
            turnAtIntersection(side: side, laneStepIndex: legProgress.stepIndex + 1)
            return
        }
        // „Jetzt rechts abbiegen“ erst an der Abbiegung: Mapbox sagt die letzte Ansage je nach Tempo 89–190 m vorher –
        // innerorts ist man da gerade erst auf der Abbiegespur, an der Kreuzung kam dann nichts mehr (Lütticher Str.,
        // 23./24.11.). Rund 5 s bzw. 65 m vor der Abbiegung (40 m war zu spät, 30.11.).
        if position.last, !speakingDeferred, !(legProgress.currentStep.maneuverType == .depart && position.first),
           let ready = FinalTurn.lateEnough(legProgress) {
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            Diag.log("Letzte Ansage bis kurz vor die Abbiegung verschoben (\(Int(legProgress.currentStepProgress.distanceRemaining)) m): \(instruction.text)")
            deferUntil(instruction, stepIndex: legProgress.stepIndex, ready: ready)
            return
        }
        subject.send(VoiceInstructionEvents.WillSpeak(instruction: instruction))

        // Wie Apple: „An der nächsten Ampel rechts abbiegen“, wenn die Abbiegung an einer Ampel/einem Stoppschild liegt.
        // Schon in der ersten Ansage (bis 1 km), dann ohne die mittlere „In 400 Metern …“
        let landmark = LandmarkInstructions.rewrite(instruction, legProgress: legProgress,
                                                    maxDistance: position.first ? StepAnnouncements.landmarkFirstDistance : 800)
        if landmark != nil, position.first, !position.last { landmarkAnnounced = maneuverKey }
        // Mapbox' Doppel-Leerzeichen („Richtung A 44,  A 52“) stören die Muster dahinter
        var text = (landmark ?? instruction.text).replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        if rerouted, position.first, legProgress.currentStep.maneuverType == .depart {
            rerouted = false
            if let trimmed = RerouteStart.trim(text) {
                guard !trimmed.isEmpty else {
                    Diag.log("Ansage ausgelassen (Losfahr-Satz nach Neuberechnung): \(instruction.text)")
                    subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
                    return
                }
                text = trimmed
            }
        }
        // Abseits der Autobahn: „In 800 Metern rechts abbiegen“ statt „800 Meter weiter der Route folgen“ – vor der
        // Autobahn-Formulierung, damit die Auffahrt in 1 km und in 400 m gleich heißt (27.12.)
        text = ContinueInstructions.apply(to: text, legProgress: legProgress)
        // Auffahrt („rechts auf die Auffahrt A 42 Richtung Dortmund fahren“) und „… weiter der A 42 folgen“
        text = MotorwayPhrases.apply(to: text, legProgress: legProgress)
        // Wechsel oder Ausfahrt von der Autobahn: die Richtung schon bei der ersten Ansage, nicht erst bei der letzten
        if let withDirection = MotorwayDirection.add(to: text, legProgress: legProgress,
                                                    distanceAlongStep: instruction.distanceAlongStep) { text = withDirection }
        // Vom Schild nur das erste Ziel („Richtung Arnhem“ statt „Richtung Arnhem, Hannover“)
        text = MotorwayDirection.splitTarget(in: text, legProgress: legProgress)
        // Innerorts mit Straßennamen: „auf Hauptstraße“ statt „auf Hauptstraße/L 91“
        text = RoadNames.dropCodes(in: text, legProgress: legProgress)
        // Autobahnen mit A-Nummer, nie mit der Europastraße („A 3“, nicht „A 3/E 35“ oder „E 35“)
        text = RoadNames.dropEuropeanCodes(in: text, legProgress: legProgress)
        // „Jetzt rechts abbiegen, dann links abbiegen“ nur, wenn die zweite Abbiegung sofort folgt
        text = ThenInstructions.apply(to: text, legProgress: legProgress, isLast: position.last)
        // Straßenname nur in der ersten Ansage einer Abbiegung
        if !position.first, let next = legProgress.upcomingStep {
            text = StepAnnouncements.withoutStreet(text, name: next.names?.first, code: next.codes?.first)
        }
        // Letzte Ansage an der Abbiegung: nur „Jetzt rechts abbiegen“ (auch an Ampeln)
        text = FinalTurn.apply(to: text, instruction: instruction, legProgress: legProgress)
        text = TurnPhrases.polish(text)
        // Entfernung wie auf dem Bildschirm (Mapbox rundet „1,7 km“ zu „2 Kilometern“, 03.12.)
        text = SpokenDistance.actual(in: text, distance: legProgress.currentStepProgress.distanceRemaining)
        // Nach dem Kürzen blieb nur „Weiter.“ – sagt nichts (Moers, 27.12.)
        if text.trimmingCharacters(in: .whitespaces).range(of: #"^Weiter\.?$"#, options: .regularExpression) != nil {
            Diag.log("Ansage ausgelassen (nichts Neues): \(instruction.text)")
            subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction))
            return
        }
        if text != instruction.text { Diag.log("Ansage angepasst: „\(instruction.text)“ → „\(text)“") }
        // Losfahren mit gleich folgender Abbiegung („… Dann, in 100 Metern, rechts auf Lütticher Straße abbiegen“): Mapbox
        // sagt für so kurze Stücke nur diese eine Ansage, an der Abbiegung kam nichts mehr (24.11.)
        if position.first, position.last, legProgress.currentStep.maneuverType == .depart,
           FinalTurn.lateEnough(legProgress) != nil, let next = legProgress.upcomingStep,
           let direction = LandmarkInstructions.directionText(next.maneuverDirection) {
            turnAtIntersection(side: direction, laneStepIndex: legProgress.stepIndex)
        }

        // Eine neue Abbiegeansage ersetzt eine wartende oder noch nicht hörbare. Eine schon hörbare läuft zu Ende,
        // die neue folgt direkt danach – vorher brach z. B. die erste Ansage nach Start oder Neuberechnung mittendrin ab,
        // weil Sekunden später schon die nächste kam (21.11.).
        queue.removeAll { $0.instruction != nil }
        if let previous = playing, let old = previous.instruction, rendering != nil {
            subject.send(VoiceInstructionEvents.DidInterrupt(interruptedInstruction: old, interruptingInstruction: instruction))
            stopCurrent()
        }
        warmedAt = Date()   // die Stimme ist jetzt ohnehin geladen
        queue.insert(Item(text: text, instruction: instruction), at: 0)
        pump()
    }

    /// Eigene Ansage (z. B. „Unfall in 3 Kilometern“) in der Navigationsstimme. Unterbricht keine Abbiegeansage,
    /// sondern reiht sich dahinter ein.
    func announce(_ text: String) {
        guard mode != .off, !inCall else { return }
        queue.append(Item(text: text, instruction: nil))
        pump()
    }

    func stopSpeaking() { interruptSpeaking() }

    func interruptSpeaking() {
        queue.removeAll()
        stopCurrent()
        finishSession()
    }

    // MARK: Ablauf

    private func pump() {
        // Abbiegehinweise nach dem Ende der Navigation verwerfen: Nach „Du bist angekommen“ kam noch „Am Ende der
        // Straße links abbiegen“ aus der letzten Neuberechnung (09.12. 09:36)
        if arrived { queue.removeAll { $0.instruction != nil } }
        guard playing == nil, !queue.isEmpty else { return }
        let item = queue.removeFirst()
        playing = item
        render(item)
    }

    /// Satz in Ton umrechnen (ohne abzuspielen) – erst danach geht die Audiositzung an
    private var rendering: (item: Item, buffers: [AVAudioPCMBuffer], started: Date)?

    private func render(_ item: Item) {
        var utterance = AVSpeechUtterance(string: item.text)
        utterance.voice = VoiceCatalog.selected ?? AVSpeechSynthesisVoice(language: VoiceCatalog.language)
        rendering = (item, [], Date())
        let id = item.id
        renderer.write(utterance) { [weak self] buffer in
            let pcm = buffer as? AVAudioPCMBuffer
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(pcm, id: id) } }
        }
        // Ersatzweg: Hängt das Umrechnen (bei gesperrtem iPhone bis zu 97 s, Log 21.11.), die Ansage direkt sprechen
        // lassen – sonst kam die erste Ansage nach einer Neuberechnung gar nicht. Nur dann geht die Musik schon leiser,
        // bevor Ton kommt; im Normalfall bleibt es beim fertig berechneten Ton.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let now = self.rendering, now.item.id == id, now.buffers.isEmpty else { return }
                self.rendering = nil
                self.renderer.stopSpeaking(at: .immediate)
                // Entfernung neu, wie sie jetzt ist (die Wartezeit sind auf der Autobahn ~50 m)
                var late = item
                if item.instruction != nil,
                   let step = navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress.currentLegProgress.currentStepProgress {
                    let text = SpokenDistance.actual(in: item.text, distance: step.distanceRemaining)
                    if text != item.text {
                        late.text = text   // gleiche id: playing/Abschluss passen weiter
                        utterance = AVSpeechUtterance(string: text)
                        utterance.voice = VoiceCatalog.selected ?? AVSpeechSynthesisVoice(language: VoiceCatalog.language)
                    }
                }
                if self.playing?.id == late.id { self.playing = late }
                Diag.log("Ansage-Berechnung hängt – direkt gesprochen: \(late.text)")
                self.speakDirectly(late, utterance: utterance)
            }
        }
    }

    private lazy var direct = DirectVoice()

    private func speakDirectly(_ item: Item, utterance: AVSpeechUtterance) {
        activateAudio()
        playGeneration += 1
        let generation = playGeneration
        direct.speak(utterance) { [weak self] in
            guard let self, self.playGeneration == generation else { return }
            self.finish(item)
        }
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ", ")
        Diag.log("Ansage über \(route) (direkt): \(item.text)")
    }

    private func received(_ buffer: AVAudioPCMBuffer?, id: UUID) {
        guard rendering?.item.id == id else { return }
        if let buffer, buffer.frameLength > 0 {
            rendering?.buffers.append(buffer)
        } else {
            renderDone()   // leerer Puffer = Satz fertig
        }
    }

    /// Nach der Meldung „fertig“: abspielen, sobald Puffer da sind und 0,25 s lang keine neuen kamen (höchstens 3 s)
    private func renderSettled(id: UUID, attempt: Int = 0) {
        guard let count = rendering.flatMap({ $0.item.id == id ? $0.buffers.count : nil }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let now = self.rendering, now.item.id == id else { return }   // Endmarke kam inzwischen
                if (now.buffers.isEmpty || now.buffers.count != count) && attempt < 12 {
                    self.renderSettled(id: id, attempt: attempt + 1)
                } else {
                    self.renderDone()
                }
            }
        }
    }

    /// Fertig berechnet (Endmarke oder – je nach iOS-Version – nur die Meldung „fertig“): abspielen
    private func renderDone() {
        guard let done = rendering else { return }
        rendering = nil
        guard playing?.id == done.item.id else { return }
        let seconds = Date().timeIntervalSince(done.started)
        if seconds > 0.5 { Diag.log("Ansage berechnet in \(String(format: "%.1f", seconds)) s") }
        play(done.buffers, item: done.item)
    }

    /// Ton der laufenden Ansage – falls iOS die Engine mittendrin anhält, wird sie damit neu gestartet
    private var playingBuffers: [AVAudioPCMBuffer] = []
    /// Nur der Abschluss des jüngsten Abspielens zählt (nach einem Neustart meldet sich der alte nicht mehr)
    private var playGeneration = 0

    /// Audioweg umgeschaltet: iOS hält dann die Engine an, die eingereihten Puffer gehen verloren und ihr
    /// „fertig“ kommt nie. Folge (05.11.): die erste Ansage nach dem Start blieb stumm, die Musik leise bis zur
    /// nächsten Ansage – das Umschalten aufs Navigationsprofil im Auto passiert genau beim ersten Mal.
    private func engineReconfigured() {
        playerFormat = nil
        guard let item = playing, rendering == nil, !playingBuffers.isEmpty, !engine.isRunning else { return }
        Diag.log("Ansage: Audioweg gewechselt – neu gestartet")
        play(playingBuffers, item: item)
    }

    private func play(_ buffers: [AVAudioPCMBuffer], item: Item) {
        guard let format = buffers.first?.format else {
            Diag.log("Ansage ohne Ton übersprungen (nichts berechnet): \(item.text)")
            finish(item); return
        }
        playingBuffers = buffers
        playGeneration += 1
        let generation = playGeneration
        let wasActive = engine.isRunning
        activateAudio()
        if playerFormat != format {
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            playerFormat = format
        }
        if !engine.isRunning {
            do { try engine.start() } catch {
                Diag.log("Ansage: Audio ließ sich nicht starten (\(error.localizedDescription))")
                finish(item)
                return
            }
        }
        // Kurze Stille vorweg, wenn der Ton gerade erst angeht: Das Auto schaltet auf den Navigationskanal um und
        // verschluckt sonst die ersten Silben. Folgen Ansagen direkt aufeinander, entfällt sie.
        if !wasActive, let silence = Self.silence(format: format, seconds: 0.35) {
            player.scheduleBuffer(silence)
        }
        for (index, buffer) in buffers.enumerated() {
            if index == buffers.count - 1 {
                player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.playGeneration == generation else { return }
                            self.finish(item)
                        }
                    }
                }
            } else {
                player.scheduleBuffer(buffer)
            }
        }
        player.play()
        // Ende auch aus der bekannten Länge: Die Rückmeldung „abgespielt“ blieb manchmal aus (Audioweg-Wechsel bei
        // gesperrtem iPhone) – dann galt die Ansage als laufend, und alle folgenden Ansagen blieben stumm, bis CarPlay
        // getrennt wurde und die alte noch einmal über den Lautsprecher kam (Log 23.11. 18:05–18:13).
        let seconds = buffers.reduce(0.0) { $0 + Double($1.frameLength) / $1.format.sampleRate } + (wasActive ? 0 : 0.35)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.playGeneration == generation, self.playing?.id == item.id else { return }
                Diag.log("Ansage: Ende ohne Rückmeldung – nach \(String(format: "%.1f", seconds)) s abgeschlossen")
                self.player.stop()
                self.finish(item)
            }
        }
        // Jede Ansage vollständig ins Log (vorher nur die ersten 40 Zeichen) – um sie nachträglich prüfen zu können
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ", ")
        Diag.log("Ansage über \(route): \(item.text)")
    }

    private static func silence(format: AVAudioFormat, seconds: Double) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate * seconds)) else { return nil }
        buffer.frameLength = buffer.frameCapacity
        let frames = Int(buffer.frameLength)
        let channels = format.isInterleaved ? 1 : Int(format.channelCount)
        let perFrame = format.isInterleaved ? Int(format.channelCount) : 1
        if let data = buffer.floatChannelData {
            for c in 0..<channels { memset(data[c], 0, frames * perFrame * MemoryLayout<Float>.size) }
        } else if let data = buffer.int16ChannelData {
            for c in 0..<channels { memset(data[c], 0, frames * perFrame * MemoryLayout<Int16>.size) }
        } else if let data = buffer.int32ChannelData {
            for c in 0..<channels { memset(data[c], 0, frames * perFrame * MemoryLayout<Int32>.size) }
        }
        return buffer
    }

    private func finish(_ item: Item) {
        guard playing?.id == item.id else { return }
        playing = nil
        playingBuffers = []
        if let instruction = item.instruction { subject.send(VoiceInstructionEvents.DidSpeak(instruction: instruction)) }
        if queue.isEmpty { finishSession() } else { pump() }
    }

    /// Laufende Ansage abbrechen (Berechnung und Wiedergabe)
    private func stopCurrent() {
        rendering = nil
        renderer.stopSpeaking(at: .immediate)
        direct.stop()
        playGeneration += 1   // Abschluss des abgebrochenen Abspielens ignorieren
        player.stop()
        playing = nil
        playingBuffers = []
    }

    /// Ansage zu Ende: Ton aus und dem Auto melden, dass die Musik wieder laut darf
    private func finishSession() {
        guard engine.isRunning || audioActive else { return }
        player.stop()
        engine.stop()
        deactivateAudio()
        lastEndedAt = Date()
    }

    // MARK: Audio

    private var audioActive = false

    /// Andere Musik leiser stellen, solange die Ansage läuft (Navigationsansage: das Auto blendet sie als solche ein)
    private func activateAudio() {
        guard managesAudioSession, !audioActive else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        audioActive = true
    }

    private func deactivateAudio() {
        guard managesAudioSession, audioActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        audioActive = false
    }
}

/// Direkt sprechender Synthesizer für den Ersatzweg; meldet das Ende (auch bei Abbruch) genau einmal
@MainActor
final class DirectVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var done: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
    }

    func speak(_ utterance: AVSpeechUtterance, done: @escaping () -> Void) {
        self.done = done
        synthesizer.speak(utterance)
    }

    func stop() {
        done = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { end() }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { end() }

    nonisolated private func end() {
        DispatchQueue.main.async { MainActor.assumeIsolated {
            let callback = self.done
            self.done = nil
            callback?()
        } }
    }
}

extension MeeterzSpeechSynthesizer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        // Der Warmhalte-Satz gehört zu keiner Ansage – sein „fertig“ darf eine gerade begonnene nicht abschließen
        if utterance.speechString == Self.warmText { return }
        // „Fertig“ kann vor den Puffern ankommen (eigene Warteschlange). Protokoll 09./12.11.: „Ansage berechnet“,
        // aber kein Ton – abgespielt wurde eine leere Liste, gerade bei der ersten Ansage, wenn die Stimme erst lädt.
        // Daher warten, bis Puffer da sind und keine mehr nachkommen.
        DispatchQueue.main.async { MainActor.assumeIsolated {
            if let id = self.rendering?.item.id { self.renderSettled(id: id) }
        } }
    }
}

/// An Autobahnkreuzen und -dreiecken nur ansagen, wenn man die Autobahn wechselt oder verlässt – nicht, wenn man auf
/// derselben bleibt („Auf A 57 links halten“). Das Bild zeigt die Spur weiterhin.
enum MotorwayContinuation {
    static func staysOnMotorway(_ legProgress: RouteLegProgress) -> Bool {
        let current = legProgress.currentStep
        guard let next = legProgress.upcomingStep else { return false }
        guard [.reachFork, .continue, .useLane, .passNameChange].contains(next.maneuverType) else { return false }
        // Gabelung, an der man sich links/rechts halten muss, um auf der Autobahn zu bleiben: ansagen. Vorher wurde
        // „Auf A 44 links halten“ dreimal ausgelassen – ohne jede Ansage an der Gabelung (09.12. 17:34). Nur wenn es
        // geradeaus weitergeht, ist es nichts zum Ansagen.
        if [.reachFork, .useLane].contains(next.maneuverType),
           let direction = next.maneuverDirection, direction != .straightAhead { return false }
        let onMotorway = (current.intersections ?? []).contains { $0.outletRoadClasses?.contains(.motorway) == true }
        let staysMotorway = next.intersections?.first?.outletRoadClasses?.contains(.motorway) == true
        guard onMotorway, staysMotorway else { return false }
        let before = Set((current.codes ?? []).map { $0.replacingOccurrences(of: " ", with: "") })
        let after = Set((next.codes ?? []).map { $0.replacingOccurrences(of: " ", with: "") })
        if !before.isEmpty, !after.isEmpty { return !before.isDisjoint(with: after) }
        // Ohne Nummer: gleicher Straßenname
        let names = Set(current.names ?? []), nextNames = Set(next.names ?? [])
        return !names.isEmpty && !names.isDisjoint(with: nextNames)
    }
}

/// Autobahnwechsel und Ausfahrten: Mapbox nennt die Richtung („Richtung Köln“) oft erst in der letzten Ansage kurz vor
/// dem Kreuz. Gerade an großen Kreuzen bleibt dann kaum Zeit, sich einzuordnen. Fehlt sie, hängen wir sie an jede
/// Ansage dieses Manövers an – wie Apple Karten.
enum MotorwayDirection {
    /// Erst ab dieser Entfernung zum Manöver (die „In 3 Kilometern …“-Ansage). Weiter vorher hieß es sonst
    /// „7 Kilometer weiter der Route folgen, Richtung Krefeld“ – die Richtung gehörte da noch zu nichts (28.10.).
    static let maxDistance: Double = 3_200

    static func add(to text: String, legProgress: RouteLegProgress, distanceAlongStep: Double) -> String? {
        // Nicht bei der Abfahrtsansage („Auf A 3, E 34 Richtung Nordwesten fahren“ – sonst zweimal „Richtung“, 31.10.)
        guard legProgress.currentStep.maneuverType != .depart,
              distanceAlongStep <= maxDistance, let next = legProgress.upcomingStep,
              [.reachFork, .takeOffRamp, .takeOnRamp, .useLane, .continue, .merge].contains(next.maneuverType) else { return nil }
        let current = legProgress.currentStep
        let onMotorway = (current.intersections ?? []).contains { $0.outletRoadClasses?.contains(.motorway) == true }
        guard onMotorway else { return nil }
        // Richtung nur in der ersten Ansage dieses Manövers (Ansagen über 2,4 km sagt MotorwayTiming erst bei 2 km)
        let spokenBefore = (current.instructionsSpokenAlongStep ?? []).contains {
            $0.distanceAlongStep > distanceAlongStep + 1 && $0.distanceAlongStep <= MotorwayTiming.deferAbove
        }
        if spokenBefore { return shortExit(withoutDirection(text)) }
        guard let first = branchTarget(legProgress) ?? joinFragments(next.destinations ?? []).first else { return nil }
        // Mapbox' eigene Richtung kommt zerstückelt („in Richtung Duisburg, -Baerl“) und deckte sich dann nicht mit
        // unserer – beide standen hintereinander (04.11.). Erst reparieren, dann vergleichen.
        let text = splitTarget(in: repairFragments(in: text), legProgress: legProgress)
        // Steht die Richtung schon drin (meist in der letzten Ansage), nichts doppelt
        if text.range(of: first, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return text }
        return insert(String(localized: "Richtung \(first)"), into: text)
    }

    /// Richtung direkt hinter das erste Manöver setzen – nicht hinter ein angehängtes „Dann …“, sonst klang es, als
    /// gehöre sie zum zweiten Manöver („… Ausfahrt 13. Dann rechts halten auf A 57, Richtung Krefeld“)
    static func insert(_ direction: String, into text: String) -> String {
        var head = text.trimmingCharacters(in: .whitespaces)
        var tail = ""
        if let range = head.range(of: #"[.,]\s+dann[\s,]"#, options: [.regularExpression, .caseInsensitive]) {
            tail = String(head[range.lowerBound...])
            head = String(head[..<range.lowerBound])
        }
        let period = tail.isEmpty && head.hasSuffix(".")
        if period { head.removeLast() }
        return head + ", " + direction + (period ? "." : "") + tail
    }

    /// Mapbox trennt Ziele am Komma; Ortsteile kommen als „Duisburg“, „-Baerl“, „-Homberg“ an.
    /// Gemeint ist „Duisburg-Baerl“ und „Duisburg-Homberg“ – jeder Ortsteil hängt an der Stadt davor.
    static func joinFragments(_ raw: [String]) -> [String] {
        var out: [String] = []
        var city: String?
        for part in raw.map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            if part.hasPrefix("-"), let city {
                if out.last == city { out.removeLast() }
                out.append(city + part)
            } else {
                out.append(part)
                city = part
            }
        }
        return out
    }

    /// „…, Richtung Köln“ / „in Richtung Köln, Krefeld“ weg – die Richtung stand schon in der ersten Ansage
    static func withoutDirection(_ text: String) -> String {
        let word = #"[\p{Lu}0-9][\p{L}0-9\-]*"#
        // Auch „Mülheim an der Ruhr“, „Frankfurt am Main“ (27.12.: „Richtung A 40 an der Ruhr“)
        let name = "\(word)(?:(?: (?:an|am|im|in|bei|der|den|dem|ob|vor|auf|zum|zur|unter))* \(word))*"
        return repairFragments(in: text).replacingOccurrences(of: ",? (?:in )?Richtung \(name)(?:, \(name))*", with: "",
                                                               options: .regularExpression)
    }

    /// „Auf A 57 über die Ausfahrt 8 abfahren“ → „An der Ausfahrt 8 abfahren“
    static func shortExit(_ text: String) -> String {
        text.replacingOccurrences(of: #"Auf [AB] ?\d+(?:, [AE] ?\d+)? über die Ausfahrt (\S+) abfahren"#,
                                  with: "An der Ausfahrt $1 abfahren", options: .regularExpression)
    }

    /// „Richtung Arnhem, Hannover“ → „Richtung Arnhem“: alle Ziele des Schilds vorzulesen dauerte zu lang (04.11.)
    /// Abfahrt, die sich gleich danach teilt (≤ 1 km): Seite und Richtung des Zweigs, den die Route nimmt. Das Schild
    /// der Abfahrt nennt beide Zweige – „Richtung Köln, Arnheim“ –, gekürzt auf das erste Ziel hieß es „Richtung Köln“,
    /// die Route wollte nach Arnheim (27.12.). Android gleich (MotorwayDirection.split).
    static func split(_ leg: RouteLegProgress) -> (side: String, target: String)? {
        guard let ramp = leg.upcomingStep, let fork = leg.followOnStep,
              ramp.maneuverType == .takeOffRamp, fork.maneuverType == .reachFork, ramp.distance <= 1000,
              let side = ThenInstructions.side(fork.maneuverDirection),
              let target = joinFragments(fork.destinations ?? []).first else { return nil }
        return (side, target)
    }

    /// Ziel des Zweigs – nur wenn das Schild der Abfahrt mehrere Ziele nennt und der Zweig auf eine Fernstraße führt
    /// („A 3: Köln, Arnheim“). „Düsseldorf Flughafen, Lichtenbroich“ und danach „Ankunft“ bleibt beim Schild der Abfahrt.
    static func branchTarget(_ leg: RouteLegProgress) -> String? {
        guard let ramp = leg.upcomingStep, let fork = leg.followOnStep, joinFragments(ramp.destinations ?? []).count >= 2,
              !((fork.destinationCodes ?? []) + (fork.codes ?? [])).isEmpty else { return nil }
        return split(leg)?.target
    }

    /// „Richtung Köln, Arnheim“ → Richtung des Zweigs (siehe `split`); sonst nur das erste Ziel
    static func splitTarget(in text: String, legProgress: RouteLegProgress) -> String {
        guard let target = branchTarget(legProgress) else { return firstTargetOnly(in: text) }
        let word = #"[\p{Lu}0-9][\p{L}0-9\-]*"#
        let name = "\(word)(?:(?: (?:an|am|im|in|bei|der|den|dem|ob|vor|auf|zum|zur|unter))* \(word))*"
        return repairFragments(in: text).replacingOccurrences(
            of: "Richtung \(name)(?:, \(name))*", with: NSRegularExpression.escapedTemplate(for: "Richtung \(target)"),
            options: .regularExpression)
    }

    static func firstTargetOnly(in text: String) -> String {
        let word = #"[\p{Lu}0-9][\p{L}0-9\-]*"#
        // Auch „Mülheim an der Ruhr“, „Frankfurt am Main“ (27.12.: „Richtung A 40 an der Ruhr“)
        let name = "\(word)(?:(?: (?:an|am|im|in|bei|der|den|dem|ob|vor|auf|zum|zur|unter))* \(word))*"
        return repairFragments(in: text).replacingOccurrences(of: "(Richtung \(name))(?:, \(name))+", with: "$1",
                                                               options: .regularExpression)
    }

    /// Dasselbe im Ansagetext: „in Richtung Duisburg, -Baerl, -Homberg“ → „in Richtung Duisburg-Baerl, Duisburg-Homberg“
    static func repairFragments(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"([\p{L}][\p{L}\-]*)((?:,\s*-[\p{L}]+)+)"#) else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let all = Range(match.range, in: text), let cityRange = Range(match.range(at: 1), in: text),
                  let restRange = Range(match.range(at: 2), in: text) else { continue }
            let city = String(text[cityRange])
            let parts = text[restRange].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            result.replaceSubrange(all, with: joinFragments([city] + parts).joined(separator: ", "))
        }
        return result
    }
}

/// Hat eine Straße einen Namen, nennt die Ansage nur den Namen – nicht zusätzlich die Nummer („Hauptstraße/L 91“,
/// „L 91 (Hauptstraße)“). Autobahnen und Straßen ohne Namen behalten ihre Nummer.
enum RoadNames {
    static func dropCodes(in text: String, legProgress: RouteLegProgress) -> String {
        var result = text
        for step in [legProgress.upcomingStep, legProgress.currentStep].compactMap({ $0 }) {
            let names = (step.names ?? []).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard !names.isEmpty, let codes = step.codes, !codes.isEmpty else { continue }
            let motorway = (step.intersections ?? []).contains { $0.outletRoadClasses?.contains(.motorway) == true }
            guard !motorway else { continue }
            for code in codes { result = remove(code: code, from: result) }
        }
        return result
    }

    /// Autobahnnummer bevorzugen: „A 3“ vor „E 35“ (Europastraßen nur, wenn es keine A-Nummer gibt, z. B. Dänemark)
    static func preferredCode(_ codes: [String]?) -> String? {
        let list = (codes ?? []).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return list.first(where: isNational) ?? list.first
    }

    static func isNational(_ code: String) -> Bool { code.range(of: #"^A ?\d+"#, options: .regularExpression) != nil }

    /// E-Nummern aus der Ansage nehmen, wenn die Autobahn eine A-Nummer hat:
    /// „Auf A 3/E 35 fahren“ → „Auf A 3 fahren“, „Auf E 35 fahren“ (Schritt kennt A 3) → „Auf A 3 fahren“
    static func dropEuropeanCodes(in text: String, legProgress: RouteLegProgress) -> String {
        let steps = [legProgress.priorStep, legProgress.currentStep, legProgress.upcomingStep, legProgress.followOnStep].compactMap { $0 }
        let known = steps.flatMap { ($0.codes ?? []) + ($0.destinationCodes ?? []) }.filter(isNational)
        return dropEuropeanCodes(in: text, national: known)
    }

    static func dropEuropeanCodes(in text: String, national known: [String]) -> String {
        let eCodes = matches(#"\bE ?\d+\b"#, in: text)
        guard !eCodes.isEmpty else { return text }
        var out = text
        if matches(#"\bA ?\d+\b"#, in: text).isEmpty {
            // Nur die E-Nummer im Text: durch die A-Nummer ersetzen, wenn eindeutig bekannt
            guard let a = Set(known.map { $0.replacingOccurrences(of: " ", with: "") }).first, Set(known.map { $0.replacingOccurrences(of: " ", with: "") }).count == 1,
                  let digits = a.range(of: #"\d+"#, options: .regularExpression).map({ String(a[$0]) }) else { return text }
            let national = "A \(digits)"
            out = out.replacingOccurrences(of: eCodes[0], with: national)
            for e in eCodes.dropFirst() { out = remove(code: e, from: out) }
            return out
        }
        for e in eCodes { out = remove(code: e, from: out) }
        return out
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// Nummer samt Trennzeichen entfernen: „Name/L 91“, „L 91/Name“, „Name (L 91)“, „Name, L 91“
    static func remove(code: String, from text: String) -> String {
        let parts = code.split(whereSeparator: { $0 == " " }).map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !parts.isEmpty else { return text }
        let token = "\\b" + parts.joined(separator: "\\s?") + "\\b"
        var out = text
        for pattern in ["\\s*\\(\\s*\(token)\\s*\\)", "\\s*[/,;]\\s*\(token)", "\(token)\\s*[/,;]\\s*"] {
            out = out.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return out
    }
}

/// Hörprobe in den Einstellungen
@MainActor
final class VoicePreview {
    static let shared = VoicePreview()
    private let synthesizer = AVSpeechSynthesizer()

    func play(_ voice: AVSpeechSynthesisVoice?) {
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: String(localized: "In 300 Metern links abbiegen, dann haben Sie Ihr Ziel erreicht."))
        utterance.voice = voice ?? VoiceCatalog.best ?? AVSpeechSynthesisVoice(language: VoiceCatalog.language)
        synthesizer.speak(utterance)
    }
}

extension MeeterzSpeechSynthesizer: CXCallObserverDelegate {
    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard !call.hasEnded else { return }
        MainActor.assumeIsolated {
            // Anruf beginnt (eingehend oder ausgehend): laufende und wartende Ansage sofort beenden
            if isSpeaking { Diag.log("Ansage wegen Telefonat abgebrochen") }
            interruptSpeaking()
        }
    }
}
