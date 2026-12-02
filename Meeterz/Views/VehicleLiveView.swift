import SwiftUI

/// Einstellungen → E-Auto → Live-Daten: Gerätetoken fürs Home-Assistant-Add-on und aktueller Stand
struct VehicleLiveView: View {
    @Environment(AppModel.self) private var app
    @State private var busy = false
    @State private var confirmDisconnect = false

    private var store: VehicleStore { app.vehicle }

    var body: some View {
        Form {
            if let status = store.status {
                Section("Aktuell") {
                    if let soc = status.soc { LabeledContent("Akkustand", value: "\(Int(soc.rounded())) %") }
                    if let range = status.rangeKm { LabeledContent("Reichweite laut Auto", value: "\(Int(range)) km") }
                    if status.charging == true {
                        LabeledContent("Lädt", value: status.powerKw.map { "\(Int(abs($0).rounded())) kW" } ?? String(localized: "ja"))
                    }
                    if let t = status.extTemp { LabeledContent("Außentemperatur", value: "\(Int(t.rounded())) °C") }
                    LabeledContent("Stand", value: Self.relative(status.measuredAt))
                }
                .listRowBackground(Theme.panel)
            }

            if let vehicle = EVSettings.vehicle {
                let buckets = ConsumptionLearner.buckets(for: vehicle)
                Section {
                    ForEach(0..<3, id: \.self) { i in
                        let b = buckets[i]
                        LabeledContent(ConsumptionLearner.bandNames[i],
                                       value: b.per100.map { String(format: "%.1f kWh/100 km · %.0f km", locale: .current, $0, b.km) } ?? String(localized: "noch keine Daten"))
                    }
                } header: {
                    Text("Dein Verbrauch")
                } footer: {
                    Text("Gelernt aus deinen Fahrten mit Live-Daten. Ab \(Int(ConsumptionLearner.minKm)) km je Bereich rechnet die Ladeplanung damit statt mit dem Durchschnittswert (\(String(format: "%.1f", locale: .current, vehicle.consumption)) kWh/100 km).")
                }
                .listRowBackground(Theme.panel)
            }

            if let token = store.token {
                Section {
                    copyRow(String(localized: "Server-Adresse"), VehicleStore.telemetryURL, id: "vehicle-url")
                    copyRow(String(localized: "Geräte-ID"), token, id: "vehicle-token")
                } header: {
                    Text("Im Add-on eintragen")
                } footer: {
                    Text("Home Assistant → Add-ons → „MG to ABRP Bridge“ → Konfiguration: „meeterz_url“ und „meeterz_device_id“ einfügen und das Add-on neu starten. Beim Fahren kommt etwa alle 30 Sekunden ein neuer Wert, geparkt seltener.")
                }
                .listRowBackground(Theme.panel)
                Section {
                    Button("Neue Geräte-ID erzeugen") { Task { busy = true; await store.connect(); busy = false } }
                    Button("Live-Daten trennen", role: .destructive) { confirmDisconnect = true }
                } footer: {
                    Text("Eine neue Geräte-ID macht die alte ungültig.")
                }
                .listRowBackground(Theme.panel)
            } else {
                Section {
                    Button {
                        Task { busy = true; await store.connect(); busy = false }
                    } label: {
                        if busy { ProgressView() } else { Text("Live-Daten verbinden") }
                    }
                    .accessibilityIdentifier("vehicle-connect")
                } footer: {
                    Text("Meeterz übernimmt Akkustand, Reichweite und Ladezustand live aus deinem Auto – über das Home-Assistant-Add-on „MG to ABRP Bridge“ (iSMART). Damit entfällt die Akku-Eingabe in CarPlay, und die Ladeplanung rechnet mit echten Werten.")
                }
                .listRowBackground(Theme.panel)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ink)
        .navigationTitle("Live-Daten")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.refresh() }
        .refreshable { await store.refresh() }
        .confirmationDialog("Live-Daten trennen?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Trennen", role: .destructive) { Task { await store.disconnect() } }
        } message: {
            Text("Die Geräte-ID wird ungültig, gespeicherte Werte werden gelöscht.")
        }
    }

    private func copyRow(_ title: String, _ value: String, id: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            app.show(String(localized: "\(title) kopiert"), isError: false)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).foregroundStyle(Theme.text)
                    Spacer()
                    Image(systemName: "doc.on.doc").foregroundStyle(Theme.accent)
                }
                Text(value).font(.footnote.monospaced()).foregroundStyle(Theme.muted).lineLimit(2).textSelection(.enabled)
            }
        }
        .accessibilityIdentifier(id)
    }

    static func relative(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = .current
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }
}
