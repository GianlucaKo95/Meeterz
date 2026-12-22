import Foundation
import UIKit
import UserNotifications
import Supabase

/// Push-Registrierung und Benachrichtigung anderer Nutzer über die Edge Function `notify`.
/// Ohne bezahlten Developer Account schlägt die Registrierung still fehl – die App funktioniert trotzdem.
@MainActor
final class PushService {
    enum Kind: String, Encodable {
        case friendRequest = "friend_request"
        case friendAccepted = "friend_accepted"
        case meetupProposed = "meetup_proposed"
        case meetupAccepted = "meetup_accepted"
        case meetupDeclined = "meetup_declined"
        case meetupDeparted = "meetup_departed"
        case message
    }

    private var client: SupabaseClient { Backend.client }

    func store(token: String) async {
        UserDefaults.standard.set(token, forKey: "push.token")
        struct Params: Encodable { let device_token: String; let env: String }
        _ = try? await client.rpc("register_device",
                                  params: Params(device_token: token, env: AppConfig.pushEnvironment)).execute()
    }

    /// Im Auto: Nachrichten, „losgefahren“, Einladungen und Zusagen zeigt CarPlay selbst – der Server schickt sie dann
    /// nicht zusätzlich aufs Handy (22.12.). Gilt 15 Min. und wird alle 10 Min. erneuert, solange CarPlay verbunden ist;
    /// meldet die App das Trennen nicht mehr, läuft es von selbst ab.
    private var inCarRefresh: Task<Void, Never>?
    func setInCar(_ inCar: Bool) {
        inCarRefresh?.cancel()
        guard let token = UserDefaults.standard.string(forKey: "push.token") else { return }
        struct Params: Encodable { let device_token: String; let in_car: Bool }
        let client = client
        inCarRefresh = Task {
            repeat {
                _ = try? await client.rpc("set_in_car", params: Params(device_token: token, in_car: inCar)).execute()
                guard inCar else { return }
                try? await Task.sleep(for: .seconds(600))
            } while !Task.isCancelled
        }
    }

    /// Bittet Freunde, kurz ihren Standort zu senden (stiller Push). Fehler sind egal – es klappt beim nächsten Mal.
    func requestLocations(of users: [UUID]) {
        struct Body: Encodable { let targets: [UUID] }
        Task {
            try? await client.functions.invoke("request_location", options: FunctionInvokeOptions(body: Body(targets: users)))
        }
    }

    /// Feuert und vergisst – eine fehlende Push-Konfiguration darf nie den eigentlichen Vorgang stören.
    func notify(_ kind: Kind, to user: UUID, meetupId: UUID? = nil, messageId: UUID? = nil) {
        struct Body: Encodable { let kind: Kind; let target: UUID; let meetup_id: UUID?; let message_id: UUID? }
        let body = Body(kind: kind, target: user, meetup_id: meetupId, message_id: messageId)
        Task {
            try? await client.functions.invoke("notify", options: FunctionInvokeOptions(body: body))
        }
    }
}
