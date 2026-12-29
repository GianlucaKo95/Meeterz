import Foundation
import Supabase
import UIKit

/// Einladen per Link (29.12.): Link schicken → Freund tippt → App laden → anmelden → die Anfrage geht von selbst an
/// den Einladenden. Die Einladungsseite (docs/einladung.html) meldet den Klick; nach dem Anlegen des Kontos löst
/// `claimAfterSignUp` ihn ein (gleiche IP, Supabase claim_invite). Sonst den Link aus der Zwischenablage, den die
/// Seite dort ablegt. Ist die App schon da, öffnet der Link sie direkt (meeterz://invite?von=…). Android gleich.
@MainActor
enum Invite {
    static func link(_ handle: String) -> URL {
        URL(string: "https://gianlucako95.github.io/Meeterz/einladung.html?von=\(handle)")!
    }

    /// Benutzername aus meeterz://invite?von=… oder dem Link der Einladungsseite
    static func handle(in url: URL) -> String? {
        guard url.host == "invite" || url.path.hasSuffix("einladung.html") else { return nil }
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "von" }?.value
        let handle = (raw ?? "").lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return handle.count >= 3 ? handle : nil
    }

    /// Anfrage an den Einladenden (er bekommt sie per Push)
    static func accept(_ handle: String) async {
        guard handle != AppModel.shared.profile?.handle else { return }
        let ok = await AppModel.shared.friends.sendRequest(handle: handle)
        Diag.log("Einladung von @\(handle): Anfrage \(ok ? "gesendet" : "fehlgeschlagen")")
    }

    /// Direkt nach dem Anlegen des Kontos
    static func claimAfterSignUp() async {
        struct Claimed: Decodable { let inviter: UUID; let handle: String }
        if let rows: [Claimed] = try? await Backend.client.rpc("claim_invite").execute().value, let row = rows.first {
            Diag.log("Einladung von @\(row.handle) erkannt (gleiches Netz) – Anfrage gesendet")
            await AppModel.shared.friends.refresh()
            AppModel.shared.push.notify(.friendRequest, to: row.inviter)
            return
        }
        // Ersatz: Link aus der Zwischenablage – nur lesen (iOS fragt dann um Erlaubnis), wenn dort wirklich ein Link liegt
        guard let found = try? await UIPasteboard.general.detectedPatterns(for: [\.probableWebURL]),
              found.contains(\UIPasteboard.DetectedValues.probableWebURL),
              let text = UIPasteboard.general.string, let url = URL(string: text), let handle = handle(in: url) else {
            Diag.log("Keine Einladung gefunden")
            return
        }
        await accept(handle)
    }
}
