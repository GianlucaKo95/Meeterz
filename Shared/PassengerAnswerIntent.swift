import AppIntents

/// Antwort auf „Fährt X mit?“ direkt aus der Live-Aktivität (CarPlay-Dashboard rechts, Sperrbildschirm). Während der
/// Navigation zeigt CarPlay dort statt der Schnellwahl-Knöpfe die Abbiegung – die Frage hatte dann keine Knöpfe (25.12.).
/// Als LiveActivityIntent läuft `perform` im App-Prozess; die App setzt dafür `PassengerAnswerHandler.handle`.
struct PassengerAnswerIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Mitfahrer beantworten"
    static var isDiscoverable = false

    @Parameter(title: "Freund") var friendId: String
    @Parameter(title: "Fährt mit") var riding: Bool

    init() {}
    init(friendId: String, riding: Bool) {
        self.friendId = friendId
        self.riding = riding
    }

    func perform() async throws -> some IntentResult {
        let id = friendId, riding = riding
        await MainActor.run { PassengerAnswerHandler.handle?(id, riding) }
        return .result()
    }
}

/// Von der App gesetzt (die Erweiterung kennt Passengers/CarPlay nicht)
enum PassengerAnswerHandler {
    @MainActor static var handle: (@MainActor (String, Bool) -> Void)?
}
