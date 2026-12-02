import SwiftUI
import CoreLocation

/// Erscheint beim Tippen auf einen Freund auf der Karte: Profil, auf der Karte zeigen, hin navigieren.
struct FriendActionSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let friendId: UUID
    @State private var showProfile = false

    private var item: AppModel.FriendOnMap? { app.friendsOnMap.first { $0.friend.friendId == friendId } }

    /// Höhe des Fensters nach Inhalt (vorher fest 460/520 pt – bei großer Schrift abgeschnitten, 02.12.)
    @State private var contentHeight: CGFloat = 360

    var body: some View {
        NavigationStack {
            if let item {
                let route = app.routes.friendRoutes[friendId]
                VStack(alignment: .leading, spacing: 16) {
                    header(item, route: route)
                    if let route {
                        // Wohin und wann – wie die Statuszeile einer Ortskarte
                        HStack(spacing: 8) {
                            Image(systemName: "flag.checkered").foregroundStyle(FriendPalette.routeColor(for: friendId))
                            Text(route.destinationName.map { String(localized: "Nach \($0)") } ?? String(localized: "Unterwegs"))
                                .foregroundStyle(Theme.muted).lineLimit(1)
                            Spacer(minLength: 8)
                            Text("an \(ActivityFormat.time(route.eta))").font(.subheadline.weight(.semibold)).monospacedDigit()
                        }
                        .font(.subheadline)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
                    }
                    actions(item, route: route)
                    if let last = lastMessage {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "bubble.left.fill").font(.footnote).foregroundStyle(Theme.accent)
                            Text(last.incoming ? last.body : "Du: \(last.body)").font(.subheadline).foregroundStyle(Theme.text)
                            Spacer(minLength: 4)
                            Text(ActivityFormat.time(last.createdAt)).font(.footnote).foregroundStyle(Theme.muted)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
                    }
                    if let route {
                        Button {
                            go(Place(id: "dest-\(friendId)", name: route.destinationName ?? String(localized: "Ziel von \(item.friend.displayName)"),
                                     address: nil, coordinate: route.destination))
                        } label: {
                            Label("Zum Ziel von \(item.friend.displayName) navigieren", systemImage: "flag.checkered")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }
                }
                .padding(20)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Theme.ink.ignoresSafeArea())
                .navigationDestination(isPresented: $showProfile) { profile(item, route: route) }
            } else {
                ProgressView().onAppear { dismiss() }
            }
        }
        .presentationDetents([.height(contentHeight + 24), .large])
        .presentationDragIndicator(.visible)
    }

    /// Vier Aktionen nebeneinander wie bei Apple Karten – nur „Hinfahren“ ist hervorgehoben (vorher sieben Knöpfe untereinander)
    private func actions(_ item: AppModel.FriendOnMap, route: FriendRoute?) -> some View {
        HStack(spacing: 8) {
            ActionTile(title: "Hinfahren", systemImage: "arrow.triangle.turn.up.right.diamond.fill", primary: true) {
                go(Place(id: "friend-\(friendId)", name: item.friend.displayName, address: nil, coordinate: item.position.coordinate))
            }
            .accessibilityLabel("Zu \(item.friend.displayName) navigieren")
            Menu {
                ForEach(MessagesStore.quickReplies(eta: myEta), id: \.self) { text in
                    Button(text) { send(text) }
                }
            } label: {
                ActionTileLabel(title: "Bescheid", systemImage: "bubble.left.and.text.bubble.right.fill", primary: false)
            }
            .accessibilityLabel("Kurz Bescheid geben")
            .accessibilityIdentifier("friend-quick-reply")
            ActionTile(title: route == nil ? "Karte" : "Route",
                       systemImage: route == nil ? "mappin.and.ellipse" : "point.topleft.down.to.point.bottomright.curvepath", primary: false) {
                app.mapFocus = .init(friendId: friendId, showRoute: route != nil)
                dismiss()
            }
            .accessibilityLabel(route == nil ? String(localized: "Auf Karte anzeigen") : String(localized: "Route anzeigen"))
            ActionTile(title: "Profil", systemImage: "person.crop.circle.fill", primary: false) { showProfile = true }
                .accessibilityLabel("Profil anzeigen")
        }
    }

    private func header(_ item: AppModel.FriendOnMap, route: FriendRoute?) -> some View {
        let story = app.stories.hasStories(friendId)
        return HStack(spacing: 12) {
            // Story: Ring ums Foto, Antippen spielt sie ab (wie auf der Karte) – kein eigener Hauptknopf mehr
            Button { if story { app.stories.open(friendId) } } label: {
                Avatar(initials: item.friend.initials, color: FriendPalette.color(for: friendId), size: 56, userId: friendId)
                    .overlay {
                        if story { Circle().stroke(Theme.accent, lineWidth: 3).padding(-5) }
                    }
                    .padding(5)
            }
            .buttonStyle(.plain)
            .allowsHitTesting(story)
            .accessibilityLabel(story ? String(localized: "Story ansehen") : "")
            VStack(alignment: .leading, spacing: 4) {
                Text(item.friend.displayName).font(Theme.display)
                Text(status(item)).font(.subheadline).foregroundStyle(Theme.muted)
            }
        }
    }

    /// „live · 12 km“
    private func status(_ item: AppModel.FriendOnMap) -> String {
        let distance = app.location.lastLocation.map { ActivityFormat.distance(item.position.coordinate.distance(to: $0.coordinate)) }
        return ([Format.age(item.position.age)] + [distance].compactMap { $0 }).joined(separator: " · ")
    }

    private func profile(_ item: AppModel.FriendOnMap, route: FriendRoute?) -> some View {
        let distance = app.location.lastLocation.map { item.position.coordinate.distance(to: $0.coordinate) }
        return ScrollView {
            VStack(spacing: 16) {
                Avatar(initials: item.friend.initials, color: FriendPalette.color(for: friendId), size: 110, userId: friendId)
                Text(item.friend.displayName).font(Theme.display)
                Text("@\(item.friend.handle)").foregroundStyle(Theme.muted)

                VStack(spacing: 0) {
                    row(String(localized: "Standort"), Format.age(item.position.age))
                    if let distance { row(String(localized: "Entfernung"), ActivityFormat.distance(distance)) }
                    if item.position.speed.map({ $0 > 1 }) == true, let speed = item.position.speed {
                        row(String(localized: "Tempo"), String(localized: "\(Int((speed * 3.6).rounded())) km/h"))
                    }
                    if let route {
                        row(String(localized: "Ziel"), route.destinationName ?? String(localized: "Unterwegs"))
                        row(String(localized: "Ankunft"), ActivityFormat.time(route.eta))
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
            }
            .padding(20)
        }
        .background(Theme.ink.ignoresSafeArea())
        .navigationTitle("Profil")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.muted)
            Spacer()
            Text(value).font(.body.weight(.semibold))
        }
        .padding(16)
    }

    private var lastMessage: MessagesStore.Message? {
        app.messages.messages.first { $0.otherId == friendId }
    }

    /// Eigene Ankunftszeit, falls gerade navigiert wird
    private var myEta: Date? { app.navigation.isNavigating ? app.navigation.eta : nil }

    private func send(_ text: String) {
        Task {
            let n = await app.messages.send(text, to: [friendId])
            app.show(n > 0 ? String(localized: "Gesendet") : String(localized: "Nachricht nicht gesendet"), isError: n == 0)
        }
    }

    /// Fenster schließen, dann Route planen – die Vorschau kann erst nach dem Schließen erscheinen.
    private func go(_ place: Place) {
        dismiss()
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            await app.navigation.planRoute(to: place)
        }
    }
}

/// Kachel mit Symbol und kurzer Beschriftung (Aktionsreihe im Freund-Fenster)
struct ActionTile: View {
    let title: LocalizedStringKey
    let systemImage: String
    let primary: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { ActionTileLabel(title: title, systemImage: systemImage, primary: primary) }
            .buttonStyle(.plain)
    }
}

struct ActionTileLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let primary: Bool

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage).font(.title3.weight(.semibold))
            Text(title).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(primary ? Theme.ink : Theme.text)
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(RoundedRectangle(cornerRadius: 12).fill(primary ? Theme.accent : Theme.panel))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}
