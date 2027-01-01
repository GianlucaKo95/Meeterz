import Foundation
import os
import UIKit
import Combine
import CoreLocation
import MapboxNavigationCore

/// Fahrt-Diagnose fürs Protokoll: Hängt der Hauptthread? Kommen Standort und Routenfortschritt regelmäßig?
/// Läuft, solange CarPlay verbunden ist, und schreibt nur Auffälligkeiten plus eine Zusammenfassung pro 5 Minuten.
@MainActor
final class DriveHealth {
    static let shared = DriveHealth()
    private var memoryWarning: NSObjectProtocol?

    private var running = false
    private var generation = 0
    private var progressSub: AnyCancellable?
    private var lastProgress: Date?
    private var maxProgressGap: TimeInterval = 0
    private var maxMainDelay: TimeInterval = 0
    private var stalls = 0
    private var summaryTimer: Timer?
    private var progressCheck: Timer?
    private var flyoverFrames = 0
    private var courseSub: AnyCancellable?
    private var lastMatched: (course: Double, at: Date)?
    private var lastFlipLog = Date.distantPast

    func start() {
        guard !running else { return }
        running = true
        if memoryWarning == nil {
            memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                   object: nil, queue: .main) { _ in
                Diag.log("Speicherwarnung von iOS: \(DriveHealth.memory)")
            }
        }
        generation += 1
        lastProgress = nil
        progressSub = navigationProvider.mapboxNavigation.navigation().routeProgress
            .map { $0?.routeProgress != nil }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasRoute in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Route beendet: Lücke bis zur nächsten Route ist kein Aussetzer. Vorher zählte sie mit
                    // („Routenfortschritt wieder da nach 224 s“ = Zeit zwischen zwei Routen, Fahrt am 27.10.).
                    guard hasRoute, AppModel.shared.navigation.isNavigating else { self.lastProgress = nil; return }
                    if let last = self.lastProgress {
                        let gap = Date().timeIntervalSince(last)
                        self.maxProgressGap = max(self.maxProgressGap, gap)
                        if gap > 6 {
                            Diag.log("Fahrt: Routenfortschritt wieder da nach \(Int(gap)) s (iPhone gesperrt: \(UIApplication.shared.isProtectedDataAvailable ? "nein" : "ja"), App \(UIApplication.shared.applicationState == .background ? "im Hintergrund" : "im Vordergrund"))")
                        }
                    }
                    self.lastProgress = Date()
                }
            }
        // Routenfortschritt bleibt aus (z. B. Abbiegeanzeige zählt nicht weiter)
        progressCheck = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated {
                let s = DriveHealth.shared
                guard AppModel.shared.navigation.isNavigating, let last = s.lastProgress else { return }
                let gap = Date().timeIntervalSince(last)
                guard gap > 6 else { return }
                let loc = AppModel.shared.location.lastLocation
                let age = loc.map { String(format: "%.0f s alt, ±%.0f m", Date().timeIntervalSince($0.timestamp), $0.horizontalAccuracy) } ?? "keiner"
                Diag.log("Fahrt: seit \(Int(gap)) s kein Routenfortschritt (Standort \(age))")
            }
        }
        summaryTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            MainActor.assumeIsolated { DriveHealth.shared.summary() }
        }
        // Pfeil dreht sich um (wirkt wie rückwärts fahren): Springt die Richtung des Pfeils in kurzer Zeit um mehr als
        // 150°, festhalten, ob das GPS selbst so meldet oder Mapbox' Straßenzuordnung die Richtung umdreht.
        courseSub = navigationProvider.mapboxNavigation.navigation().locationMatching
            .receive(on: DispatchQueue.main)
            .sink { state in
                MainActor.assumeIsolated { DriveHealth.shared.checkCourse(state.enhancedLocation) }
            }
        watchMainThread(generation)
    }

    func stop() {
        guard running else { return }
        summary()
        running = false
        progressSub = nil
        courseSub = nil
        lastMatched = nil
        summaryTimer?.invalidate(); summaryTimer = nil
        progressCheck?.invalidate(); progressCheck = nil
    }

    private func checkCourse(_ matched: CLLocation) {
        guard matched.course >= 0 else { return }
        defer { lastMatched = (matched.course, Date()) }
        guard let last = lastMatched, Date().timeIntervalSince(last.at) < 3 else { return }
        let jump = abs((matched.course - last.course + 540).truncatingRemainder(dividingBy: 360) - 180)
        guard jump > 150, Date().timeIntervalSince(lastFlipLog) > 10 else { return }
        lastFlipLog = Date()
        let raw = AppModel.shared.location.lastLocation
        let rawText = raw.map { String(format: "GPS-Richtung %.0f°, %.0f km/h, ±%.0f m", $0.course, max($0.speed, 0) * 3.6, $0.horizontalAccuracy) } ?? "GPS unbekannt"
        Diag.log(String(format: "Pfeil dreht um: %.0f° → %.0f° (Mapbox, %.0f km/h) · %@ · %@", last.course, matched.course,
                        max(matched.speed, 0) * 3.6, rawText, AppModel.shared.navigation.isNavigating ? "mit Route" : "ohne Route"))
    }

    /// Speicher der App und wie viel iOS ihr noch lässt – Abstürze am 30.12./01.01. kamen aus malloc (Speicher knapp?)
    nonisolated static var memory: String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let used = kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
        return "Speicher \(used) MB, frei \(Int(os_proc_available_memory() / 1_048_576)) MB"
    }

    /// Von der Flyover-Karte pro Bild gemeldet
    func frame() { flyoverFrames += 1 }

    private func summary() {
        guard running else { return }
        Diag.log(String(format: "Fahrt (5 Min.): Hauptthread max. %.2f s verzögert, %d Hänger > 0,3 s, Fortschritt max. %.1f s Abstand, Flyover %.0f fps, %@",
                        maxMainDelay, stalls, maxProgressGap, Double(flyoverFrames) / 300, Self.memory))
        maxMainDelay = 0
        stalls = 0
        maxProgressGap = 0
        flyoverFrames = 0
    }

    /// Misst im Hintergrund, wie schnell der Hauptthread reagiert
    private func watchMainThread(_ gen: Int) {
        DispatchQueue(label: "meeterz.drivehealth").async {
            while true {
                let running = DispatchQueue.main.sync { MainActor.assumeIsolated { DriveHealth.shared.running && DriveHealth.shared.generation == gen } }
                guard running else { return }
                let sent = Date()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                _ = done.wait(timeout: .now() + 10)
                let delay = Date().timeIntervalSince(sent)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let s = DriveHealth.shared
                        s.maxMainDelay = max(s.maxMainDelay, delay)
                        if delay > 0.3 {
                            s.stalls += 1
                            if delay > 1 { Diag.log(String(format: "Fahrt: Hauptthread %.1f s blockiert", delay)) }
                        }
                    }
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }
}
