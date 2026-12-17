import Contacts
import CoreLocation

/// Kontakte als Ziel: „Mama“ eintippen → „Mama (Privat)“ mit ihrer Adresse (17.12.). Gelesen werden nur Name und
/// Adressen; nichts verlässt das Gerät. Nach dem Zugriff gefragt wird nur in der Suche am iPhone, nie in CarPlay.
enum ContactPlaces {
    private static var geocoded: [String: CLLocationCoordinate2D] = [:]

    /// Einmalig fragen (nur iPhone-Suche)
    static func requestAccessIfNeeded() async {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        _ = try? await CNContactStore().requestAccess(for: .contacts)
    }

    /// Kontakte, deren Name passt, je Adresse ein Treffer (höchstens 5 Kontakte)
    static func search(_ query: String) async -> [Place] {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .limited else { return [] }
        let found: [(id: String, name: String, label: String?, address: CNPostalAddress)] = await Task.detached {
            let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                           CNContactNicknameKey as CNKeyDescriptor,
                                           CNContactOrganizationNameKey as CNKeyDescriptor,
                                           CNContactPostalAddressesKey as CNKeyDescriptor]
            let contacts = (try? CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query),
                                                                   keysToFetch: keys)) ?? []
            return contacts.filter { !$0.postalAddresses.isEmpty }.prefix(5).flatMap { contact in
                let name = CNContactFormatter.string(from: contact, style: .fullName)
                    ?? (contact.nickname.isEmpty ? contact.organizationName : contact.nickname)
                return contact.postalAddresses.map { entry in
                    (contact.identifier + "|" + entry.identifier, name,
                     entry.label.map { CNLabeledValue<CNPostalAddress>.localizedString(forLabel: $0) }, entry.value)
                }
            }
        }.value
        var places: [Place] = []
        for entry in found.prefix(8) {
            let line = CNPostalAddressFormatter.string(from: entry.address, style: .mailingAddress)
                .replacingOccurrences(of: "\n", with: ", ")
            guard !line.isEmpty, let coordinate = await coordinate(for: entry.address, key: line) else { continue }
            let name = entry.label.map { "\(entry.name) (\($0))" } ?? entry.name
            places.append(Place(id: "contact:" + entry.id, name: name, address: line, coordinate: coordinate,
                                symbol: "person.crop.circle.fill"))
        }
        return places
    }

    private static func coordinate(for address: CNPostalAddress, key: String) async -> CLLocationCoordinate2D? {
        if let hit = geocoded[key] { return hit }
        guard let location = try? await CLGeocoder().geocodePostalAddress(address).first?.location else { return nil }
        geocoded[key] = location.coordinate
        return location.coordinate
    }
}
