import StoreKit

/// Woher die App kommt: Im App Store fehlt „Für Entwickler“ (Protokoll), in TestFlight und Xcode bleibt es (10.12.)
@MainActor enum Distribution {
    /// true erst, wenn StoreKit bestätigt, dass es die App-Store-Version ist – im Zweifel bleibt der Punkt sichtbar
    private(set) static var isAppStore = false

    static func check() async {
        #if !DEBUG
        if case .verified(let transaction)? = try? await AppTransaction.shared {
            isAppStore = transaction.environment == .production
        }
        #endif
    }
}
