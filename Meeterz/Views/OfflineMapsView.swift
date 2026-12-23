import SwiftUI

/// Einstellungen → Offline-Karten: geladene Bereiche mit Größe, Umgebung laden, löschen
struct OfflineMapsView: View {
    @State private var maps = OfflineMaps.shared

    var body: some View {
        List {
            Section {
                ForEach(maps.regions) { region in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OfflineMaps.title(region.id))
                            Text(ByteCountFormatter.string(fromByteCount: Int64(region.bytes), countStyle: .file)
                                 + (region.complete ? "" : " · " + String(localized: "unvollständig")))
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        if let p = maps.loading[region.id] { ProgressView(value: p).frame(width: 60) }
                    }
                    .swipeActions { Button("Löschen", role: .destructive) { maps.remove(region.id) } }
                }
                ForEach(maps.loading.keys.filter { id in !maps.regions.contains { $0.id == id } }.sorted(), id: \.self) { id in
                    HStack { Text(OfflineMaps.title(id)); Spacer(); ProgressView(value: maps.loading[id] ?? 0).frame(width: 60) }
                }
                if maps.regions.isEmpty && maps.loading.isEmpty {
                    Text("Noch nichts geladen").foregroundStyle(Theme.muted)
                }
            } footer: {
                Text("Die Umgebung von Zuhause und Arbeit lädt Meeterz automatisch über WLAN, die Route beim Losfahren. Ohne Netz laufen Karte, Führung und Neuberechnung dann weiter.")
            }
            .listRowBackground(Theme.panel)
            Section {
                Button("Umgebung laden (50 km)") {
                    if let c = AppModel.shared.location.lastLocation?.coordinate { maps.loadAround(c) }
                }
                .disabled(AppModel.shared.location.lastLocation == nil)
            }
            .listRowBackground(Theme.panel)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ink)
        .navigationTitle("Offline-Karten")
        .onAppear { maps.refresh() }
    }
}
