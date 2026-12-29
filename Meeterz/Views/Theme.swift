import SwiftUI
import UIKit

/// Meeterz-Look nach dem Logo: ruhige Flächen mit leichtem Petrol-Stich, Mint als einziger Akzent, Bernstein für
/// „unterwegs/da“, runde Schrift (dunkel bzw. hell). Die Farbe gehört der Karte, den Routen und den Freunden.
/// Alle Farben passen sich dem Erscheinungsbild an (Einstellung „Darstellung“: System, Hell, Dunkel).
enum Theme {
    enum UI {
        // Neutrale Rampe mit leichtem Petrol-Stich (das kräftige Petrol bleibt Logo und CarPlay vorbehalten)
        static let ink = dynamic(dark: 0x111719, light: 0xF3F5F5)
        static let panel = dynamic(dark: 0x182022, light: 0xFFFFFF)
        static let panelRaised = dynamic(dark: 0x1F282A, light: 0xE9EEEE)
        static let stroke = dynamic(dark: 0x283234, light: 0xDCE2E2)
        static let text = dynamic(dark: 0xECF1F1, light: 0x121A1C)
        static let muted = dynamic(dark: 0x8D9A9C, light: 0x5A6769)
        /// Hell: dunkleres Türkis, damit Text und Symbole auf Weiß lesbar bleiben
        static let accent = dynamic(dark: 0x6FF3DA, light: 0x0B7F70)
        static let danger = dynamic(dark: 0xFF5A5F, light: 0xD92D35)
        /// Bernstein: „ist unterwegs“ / „ist da“ – bewusst nicht Mint, damit es sich vom Akzent abhebt
        static let go = dynamic(dark: 0xFFC857, light: 0xA86B00)
    }

    static let ink = Color(uiColor: UI.ink)
    static let panel = Color(uiColor: UI.panel)
    static let panelRaised = Color(uiColor: UI.panelRaised)
    static let stroke = Color(uiColor: UI.stroke)
    static let text = Color(uiColor: UI.text)
    static let muted = Color(uiColor: UI.muted)
    static let accent = Color(uiColor: UI.accent)
    static let danger = Color(uiColor: UI.danger)
    /// „ist unterwegs“ / „ist da“ in Bernstein (bewusst nicht Mint wie der Akzent)
    static let go = Color(uiColor: UI.go)

    /// Feste Markenfarben für Karte und CarPlay (dort gibt es kein App-Erscheinungsbild)
    static let mintUI = UIColor(hex: 0x6FF3DA)
    static let petrolUI = UIColor(hex: 0x062A32)

    static func dynamic(dark: UInt32, light: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor { $0.userInterfaceStyle == .light ? UIColor(hex: light, alpha: alpha) : UIColor(hex: dark, alpha: alpha) }
    }

    // Schrift: vier Stufen, alle wachsen mit der Textgröße des iPhones mit (vorher 14 feste Größen, 02.12.)
    // Display 22 · Titel 17 · Text 15/17 (.subheadline/.body) · Klein 13 (.footnote); nur Quellenangaben kleiner
    static let display = Font.system(.title2, design: .rounded, weight: .semibold)
    static let title = Font.system(.headline, design: .rounded, weight: .semibold)
    /// Beschriftung auf Knöpfen und Auswahlen
    static let label = Font.system(.subheadline, design: .rounded, weight: .semibold)
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// Darstellung der App auf dem iPhone (CarPlay hat sein eigenes Erscheinungsbild)
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: String(localized: "Wie System")
        case .light: String(localized: "Hell")
        case .dark: String(localized: "Dunkel")
        }
    }
    var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    static let key = "app.appearance"
    /// Standard bleibt der bisherige dunkle Look
    @MainActor static var current: AppAppearance {
        get { UserDefaults.standard.string(forKey: key).flatMap(AppAppearance.init(rawValue:)) ?? .dark }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key); apply() }
    }

    /// Setzt das Erscheinungsbild für alle iPhone-Fenster – auch für die UIKit-Navigation von Mapbox
    @MainActor static func apply() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = current.style }
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

extension FriendPalette {
    static func color(for id: UUID) -> Color { Color(uiColor: uiColor(for: id)) }
    static func routeColor(for id: UUID) -> Color { Color(uiColor: routeUIColor(for: id)) }
}

// MARK: Bausteine

/// Profilbild des Nutzers (`userId`), sonst Initialen auf Farbe
struct Avatar: View {
    @Environment(AppModel.self) private var app
    let initials: String
    let color: Color
    var size: CGFloat = 40
    var faded = false
    var userId: UUID?

    var body: some View {
        Group {
            if let userId, let photo = app.avatars.image(for: userId) {
                Image(uiImage: photo)
                    .resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .opacity(faded ? 0.5 : 1)
            } else {
                Text(initials)
                    .font(.system(size: size * 0.36, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.ink)
                    .frame(width: size, height: size)
                    .background(Circle().fill(color.opacity(faded ? 0.5 : 1)))
            }
        }
        .overlay(Circle().stroke(Theme.ink, lineWidth: 3))
        .accessibilityHidden(true)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, design: .rounded, weight: .semibold))
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Capsule().fill(Theme.accent.opacity(configuration.isPressed ? 0.8 : 1)))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.label)
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Capsule().stroke(Theme.stroke, lineWidth: 1).background(Capsule().fill(configuration.isPressed ? Theme.panelRaised : .clear)))
    }
}

extension View {
    /// Schwebt über der Karte: deckende Fläche und weicher, petrolgetönter Schatten statt 1-px-Kontur – die verschwand
    /// auf dem Luftbild (02.12.). Ein Stil für Suche, Knöpfe, Pille und Karten unten.
    func floating<S: Shape>(_ shape: S) -> some View {
        background(shape.fill(Theme.panel))
            .compositingGroup()
            .shadow(color: Color(uiColor: Theme.petrolUI).opacity(0.45), radius: 10, y: 3)
    }
}

struct CircleIconButton: View {
    let systemName: String
    /// Für VoiceOver – übersetzt (Schlüssel im String-Katalog)
    let label: LocalizedStringKey
    var tint: Color = Theme.text
    var badge = false
    /// Bernsteinfarbener Punkt: z. B. ein Freund ist gerade per Navigation unterwegs
    var activeDot = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 48, height: 48)
                .floating(Circle())
                .overlay(alignment: badge ? .bottomTrailing : .topTrailing) {
                    if activeDot {
                        Circle().fill(Theme.go).frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Theme.panel, lineWidth: 2))
                            .offset(x: -6, y: badge ? -6 : 6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(Theme.danger).frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Theme.panel, lineWidth: 2))
                            .offset(x: -6, y: 6)
                    }
                }
        }
        .accessibilityLabel(Text(label))
        .accessibilityValue(activeDot ? String(localized: "Ein Freund ist unterwegs") : "")
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .floating(RoundedRectangle(cornerRadius: 20))
    }
}

enum Format {
    static func minutes(seconds: TimeInterval) -> String {
        let m = max(1, Int((seconds / 60).rounded()))
        return m < 60 ? String(localized: "\(m) Min") : String(localized: "\(m / 60) Std \(m % 60) Min")
    }

    static func age(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return String(localized: "live") }
        if seconds < 3600 { return String(localized: "vor \(Int(seconds / 60)) Min.") }
        return String(localized: "vor \(Int(seconds / 3600)) Std.")
    }
}

/// Leerer Zustand: Symbol, kurze Erklärung und (optional) der passende nächste Schritt
struct EmptyStateView<Action: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 64, height: 64)
                .background(Circle().fill(Theme.panelRaised))
            Text(title).font(Theme.title).foregroundStyle(Theme.text)
            Text(message).font(.footnote).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            action().padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

extension EmptyStateView where Action == EmptyView {
    init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey) {
        self.init(symbol: symbol, title: title, message: message) { EmptyView() }
    }
}

/// Einladung zu Meeterz mit dem eigenen Benutzernamen (zum Teilen per Nachricht)
enum InviteText {
    @MainActor static var current: String {
        let handle = AppModel.shared.profile?.handle ?? ""
        // Link statt Benutzername: Antippen → laden → anmelden → die Anfrage kommt von selbst (Invite, 29.12.)
        return String(localized: "Lass uns bei Meeterz sehen, wo wir gerade sind:") + " " + Invite.link(handle).absoluteString
    }
}
