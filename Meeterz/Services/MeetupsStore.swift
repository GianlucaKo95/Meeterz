import Foundation
import CoreLocation
import Observation
import Supabase

/// Treffpunkt-Erkennung und Treffen-Vorschläge.
@MainActor @Observable
final class MeetupsStore {
    /// Automatisch erkannte Gelegenheiten (Routen kreuzen sich zeitlich)
    private(set) var candidates: [MeetupCandidate] = []
    /// Offene und angenommene Vorschläge
    private(set) var meetups: [Meetup] = []
    /// Vom Nutzer weggeklickte Gelegenheiten (pro Freund, bis sich die Situation ändert)
    private var dismissed: [UUID: Date] = [:]
    @ObservationIgnored private var wasFetched = false

    var incomingPending: [Meetup] { meetups.filter { $0.incoming && $0.isPending } }
    var outgoingPending: [Meetup] { meetups.filter { !$0.incoming && $0.isPending } }
    var accepted: [Meetup] { meetups.filter(\.isAccepted) }
    /// Gruppen-Treffen: weitere Teilnehmer, die zugesagt haben (je Treffen-ID, ohne mich und ohne otherId)
    private(set) var groupPartners: [UUID: [UUID]] = [:]

    /// Alle, die ich bei diesem Treffen treffe (direkt plus weitere Zusagen der Gruppe)
    func partners(of meetup: Meetup) -> [UUID] { [meetup.otherId] + (groupPartners[meetup.id] ?? []) }

    /// Trifft mich dieser Freund bei diesem angenommenen Treffen? (direkt oder als Mitglied derselben Gruppe)
    func isPartner(_ friendId: UUID, in meetup: Meetup) -> Bool {
        meetup.otherId == friendId || groupPartners[meetup.id]?.contains(friendId) == true
    }

    /// Gelegenheiten ohne offenen Vorschlag und nicht weggeklickt
    var visibleCandidates: [MeetupCandidate] {
        candidates.filter { c in
            !meetups.contains { $0.otherId == c.friendId }
                && (dismissed[c.friendId].map { Date().timeIntervalSince($0) > 30 * 60 } ?? true)
        }
    }

    private var client: SupabaseClient { Backend.client }
    @ObservationIgnored private var feed: RealtimeFeed?

    // MARK: Live-Updates für Vorschläge

    func startListening(userId: UUID) async {
        guard feed == nil else { return }
        let feed = RealtimeFeed(topic: "meetups-\(userId.uuidString.lowercased())", table: "meetups") { [weak self] in
            await self?.refreshMeetups()
        }
        self.feed = feed
        await feed.start()
    }

    func stopListening() async {
        await feed?.stop()
        feed = nil
        candidates = []
        meetups = []
    }

    // MARK: Laden

    /// `candidates`: mögliche Treffpunkte nur suchen, wenn jemand hinschaut (Karte, CarPlay)
    func refresh(candidates search: Bool = true) async {
        await refreshMeetups()
        guard search else { return }
        do {
            candidates = try await client.rpc("find_meetups").execute().value
        } catch {
            // ohne Netz bleibt der letzte Stand
        }
    }

    private func refreshMeetups() async {
        if let rows: [Meetup] = try? await client.rpc("my_meetups").execute().value {
            // 4. Freund nimmt meinen Vorschlag an → sein Schnipsel abspielen
            let wasPending = Set(meetups.filter { !$0.incoming && $0.isPending }.map(\.id))
            let hadBefore = !meetups.isEmpty || wasFetched
            wasFetched = true
            if hadBefore {
                // Je Treffen nur einmal, auch über Neustarts (09.12.)
                var done = Set(UserDefaults.standard.stringArray(forKey: "sound.acceptedMeetups") ?? [])
                for m in rows where !m.incoming && m.isAccepted && wasPending.contains(m.id) && !done.contains(m.id.uuidString) {
                    done.insert(m.id.uuidString)
                    UserDefaults.standard.set(Array(done.suffix(100)), forKey: "sound.acceptedMeetups")
                    if let f = AppModel.shared.friend(m.otherId) {
                        CarPlayController.shared.friendNotice(.accepted, friend: f)
                        Task { await AppModel.shared.sounds.trigger(.accepted, friend: f, key: m.id.uuidString) }
                    }
                }
            }
            let changed = meetups != rows
            meetups = rows
            await refreshGroupPartners()
            if changed { WidgetSnapshotWriter.shared.update(force: true) }
            Task { await DepartureReminder.shared.refresh() }
        }
    }

    func dismiss(_ candidate: MeetupCandidate) {
        dismissed[candidate.friendId] = Date()
    }

    // MARK: Aktionen

    func propose(to friendId: UUID, place: Place, at meetAt: Date? = nil, silent: Bool = false) async -> Bool {
        // meet_at nur mitschicken, wenn gesetzt (synthetisiertes Encodable lässt nil weg)
        struct Params: Encodable { let to_user_id: UUID; let place_name: String; let lat: Double; let lng: Double; let meet_at: Date? }
        do {
            let id: UUID = try await client.rpc("propose_meetup", params: Params(
                to_user_id: friendId, place_name: place.name,
                lat: place.coordinate.latitude, lng: place.coordinate.longitude, meet_at: meetAt
            )).execute().value
            AppModel.shared.push.notify(.meetupProposed, to: friendId, meetupId: id)
            await refreshMeetups()
            return true
        } catch {
            if !silent { AppModel.shared.show(String(localized: "Vorschlag konnte nicht gesendet werden.")) }
            return false
        }
    }

    /// Gruppen-Treffen: ein Ort, Einladung an mehrere Freunde (jeder antwortet für sich)
    func proposeGroup(to friendIds: [UUID], place: Place) async -> Bool {
        struct Params: Encodable { let friend_ids: [UUID]; let place_name: String; let lat: Double; let lng: Double }
        do {
            let _: UUID = try await client.rpc("propose_group_meetup", params: Params(
                friend_ids: friendIds, place_name: place.name,
                lat: place.coordinate.latitude, lng: place.coordinate.longitude
            )).execute().value
            await refreshMeetups()
            for id in friendIds {
                let meetupId = meetups.first { !$0.incoming && $0.otherId == id && $0.isPending }?.id
                AppModel.shared.push.notify(.meetupProposed, to: id, meetupId: meetupId)
            }
            return true
        } catch {
            AppModel.shared.show(String(localized: "Gruppen-Treffen konnte nicht gesendet werden."))
            return false
        }
    }

    struct GroupMember: Decodable, Identifiable {
        let userId: UUID
        let displayName: String
        let status: String
        let organizer: Bool
        var id: UUID { userId }
        enum CodingKeys: String, CodingKey {
            case userId = "user_id", displayName = "display_name", status, organizer
        }
    }

    private func refreshGroupPartners() async {
        let me = AppModel.shared.profile?.id
        var result: [UUID: [UUID]] = [:]
        var byGroup: [UUID: [GroupMember]] = [:]
        for m in accepted {
            guard let gid = m.groupId else { continue }
            if byGroup[gid] == nil { byGroup[gid] = await groupMembers(gid) }
            result[m.id] = byGroup[gid]!.filter { $0.status == "accepted" && $0.userId != me && $0.userId != m.otherId }.map(\.userId)
        }
        groupPartners = result
    }

    func groupMembers(_ groupId: UUID) async -> [GroupMember] {
        (try? await client.rpc("group_members", params: ["gid": groupId]).execute().value) ?? []
    }

    func respond(_ meetup: Meetup, accept: Bool) async {
        struct Params: Encodable { let meetup_id: UUID; let accept: Bool }
        do {
            try await client.rpc("respond_meetup", params: Params(meetup_id: meetup.id, accept: accept)).execute()
            // Nur beim ersten Entscheiden benachrichtigen (doppeltes Tippen / iPhone und CarPlay → sonst zweiter Push)
            if meetup.isPending, meetups.first(where: { $0.id == meetup.id })?.isPending ?? true {
                AppModel.shared.push.notify(accept ? .meetupAccepted : .meetupDeclined, to: meetup.otherId, meetupId: meetup.id)
            }
            await refreshMeetups()
        } catch {
            AppModel.shared.show(String(localized: "Antwort konnte nicht gesendet werden."))
        }
    }

    /// Treffen, für die ich meine Ankunft schon gemeldet habe
    @ObservationIgnored private var arrivedSent: Set<UUID> = []

    /// Am Treffpunkt angekommen (< 100 m): beim Server melden. Sind alle mit Zusage da, löst der Server das
    /// Treffen auf und es verschwindet aus der App (10.11.).
    func checkArrival(at location: CLLocation) async {
        for m in accepted where !arrivedSent.contains(m.id)
            && location.coordinate.distance(to: m.coordinate) < 100 {
            arrivedSent.insert(m.id)
            let done: Bool = (try? await client.rpc("arrive_at_meetup", params: ["p_meetup": m.id]).execute().value) ?? false
            Diag.log("Am Treffpunkt \(m.placeName) angekommen\(done ? " – alle da, Treffen aufgelöst" : "")")
            if done { await refreshMeetups() }
        }
    }

    func cancel(_ meetup: Meetup) async {
        _ = try? await client.rpc("cancel_meetup", params: ["meetup_id": meetup.id]).execute()
        await refreshMeetups()
    }
}
