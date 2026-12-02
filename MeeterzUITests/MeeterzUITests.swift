import XCTest

/// Durchlauf für die CI: neues Testkonto registrieren, Onboarding, Karte, Suche, Freunde/Einstellungen,
/// Konto wieder löschen – mit Screenshots (SHOT_DIR). Die Zugangsdaten werden pro Lauf zufällig erzeugt.
class MeeterzTestBase: XCTestCase {
    var app: XCUIApplication!
    var counter = 0
    var shotPrefix: String { "ui" }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-ui.reset"] + Self.german

        // Systemdialoge (Ortung, Mitteilungen) werden gezielt über dismissSystemDialogs() weggetippt
        app.launch()
    }

    /// Die Tests suchen Knöpfe über ihre deutschen Texte – die App läuft im Test daher immer auf Deutsch,
    /// egal welche Sprache der Simulator hat.
    static let german = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]

    // MARK: Hilfen

    func shot(_ name: String) {
        counter += 1
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SHOT_DIR"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = String(format: "%@/%@-%02d-%@.png", dir, shotPrefix, counter, name)
            try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Wartet auf ein Element; fehlt es, gibt es einen Screenshot und der Test bricht ab.
    @discardableResult
    func need(_ element: XCUIElement, _ name: String, timeout: TimeInterval = 20) -> XCUIElement {
        if !element.waitForExistence(timeout: timeout) {
            // Ein spät auftauchender Systemdialog („Passwort sichern?“) kann das Element verdecken
            dismissSystemDialogs()
            if element.waitForExistence(timeout: 5) { return element }
            shot("FEHLT-\(name)")
            XCTFail("Element nicht gefunden: \(name)")
        }
        return element
    }

    /// iOS blendet nach der Registrierung "Passwort sichern?" ein – wegtippen.
    func dismissSystemDialogs() {
        let spring = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // Reihenfolge wichtig: Standort-Dialog („Allow While Using App“) vor „Don’t Allow“
        for label in ["Allow While Using App", "Beim Verwenden der App erlauben", "Allow Once", "Not Now", "Nicht jetzt", "Allow", "Keep Only While Using", "Nur beim Verwenden beibehalten", "Don’t Allow"] {
            let b = spring.buttons[label]
            if b.exists { b.tap(); pause(1) }
            let a = app.buttons[label]
            if a.exists { a.tap(); pause(1) }
        }
    }

    func type(_ text: String, into field: XCUIElement) {
        dismissSystemDialogs()
        // Fokus abwarten und bei Bedarf erneut tippen (Übergänge/Tastatur sind in CI träge)
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for attempt in 0..<5 {
            dismissSystemDialogs()
            _ = field.waitForExistence(timeout: 10)
            if attempt % 2 == 0 { field.tap() }
            else { field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            let exp = XCTNSPredicateExpectation(predicate: focused, object: field)
            if XCTWaiter().wait(for: [exp], timeout: 4) == .completed { break }
        }
        if !focused.evaluate(with: field) {
            shot("kein-fokus")
        }
        field.typeText(text)
        // Prüfen, ob der Text wirklich im Feld steht (Systemdialoge können Eingaben verschlucken)
        for _ in 0..<(field.elementType == .secureTextField ? 0 : 2) {
            let current = (field.value as? String) ?? ""
            if current == text || field.value as? String == nil { break }
            pause(1)
            dismissSystemDialogs()
            field.tap()
            if !current.isEmpty && current != field.placeholderValue {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            field.typeText(text)
        }
    }

    /// Wartet auf ein Element und tippt dabei zwischendurch Systemdialoge weg (kommen oft verspätet).
    @discardableResult
    func needPolling(_ element: XCUIElement, _ name: String, timeout: TimeInterval = 75) -> XCUIElement {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if element.exists { return element }
            dismissSystemDialogs()
            _ = element.waitForExistence(timeout: 4)
        }
        return need(element, name, timeout: 1)
    }

    /// Fenster am Griff oben nach unten ziehen – das Wischen über die Titelleiste traf mit den neuen Knöpfen oben
    /// rechts nicht mehr zuverlässig (02.12.)
    func closeSheet() {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.075))
        from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
    }

    /// Ein Tipp auf die Karte blendet die Bedienelemente aus – vor Bedienung sicherstellen, dass sie da sind.
    /// Tippt auf eine freie Stelle der Karte (links, mittig) – nicht in die Mitte, wo Standort, Freunde und Orte liegen.
    func tapMap() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
    }

    func showChrome() {
        for _ in 0..<3 {
            let search = app.buttons["Ziel suchen"]
            if search.exists && search.isHittable { return }
            tapMap()
            pause(1)
        }
    }

    func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}

final class MeeterzUITests: MeeterzTestBase {
    // MARK: Ablauf

    func testGesamtablauf() throws {
        // Prüft Registrierung und „Konto löschen“ – immer dieselbe Adresse, Reste eines abgebrochenen Laufs vorher weg
        let env = ProcessInfo.processInfo.environment
        if let base = env["SB_URL"], let key = env["SB_KEY"], !base.isEmpty, !key.isEmpty {
            MeeterzTwoAccountTests.Remote.removeIfExists("ui", base: base, key: key)
        }
        let suffix = "fix"
        let email = MeeterzTwoAccountTests.Remote.email("ui")
        let password = MeeterzTwoAccountTests.Remote.testPassword
        let handle = "ci_\(suffix)"

        // 1. Login-Bildschirm
        need(app.buttons["Registrieren"], "login")
        shot("login")

        // 2. Registrieren
        type(email, into: need(app.textFields["E-Mail"], "email-feld"))
        type(password, into: need(app.secureTextFields["Passwort (mind. 6 Zeichen)"], "passwort-feld"))
        shot("login-ausgefuellt")
        app.buttons["Registrieren"].tap()

        // 3. Onboarding
        let nameField = need(app.textFields["z. B. Luca"], "onboarding-name", timeout: 30)
        type("CI Test", into: nameField)
        nameField.typeText("\n")        // Tastatur schließen, damit der nächste Fokus sauber wechselt
        pause(2)
        type(handle, into: need(app.textFields["@benutzername"], "onboarding-handle"))
        shot("onboarding")
        app.buttons["Los geht's"].tap()

        // 4. Karte
        need(app.buttons["Ziel suchen"], "karte", timeout: 40)
        tapMap()                        // löst ggf. Systemdialoge aus
        showChrome()
        pause(8)
        dismissSystemDialogs()
        pause(4)                       // Karte und Kacheln laden
        shot("karte")
        // Kartenansicht (Stil und 3D) steckt in einem Menü
        need(app.buttons["Kartenansicht"], "kartenansicht").tap()
        let toClassic = app.buttons["Klassische Karte"]
        if toClassic.waitForExistence(timeout: 3) {
            toClassic.tap()
            pause(5)
            shot("karte-klassisch")
        }
        app.buttons["Kartenansicht"].tap()
        let to2D = app.buttons["2D"]
        if to2D.waitForExistence(timeout: 3) {
            to2D.tap()
            pause(4)
            shot("karte-2d")
        }

        // 5. Zielsuche
        app.buttons["Ziel suchen"].tap()

        // Startseite wie Apple Karten: zuerst die Vorschläge und Kacheln, ohne Tastatur
        pause(2)
        shot("suche-start")
        // Orte: Kachel „Zuhause · Festlegen“, danach zeigt sie die Entfernung
        let setHome = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Zuhause' AND label CONTAINS 'Festlegen'")).firstMatch
        need(setHome, "zuhause-festlegen").tap()
        type("Düsseldorf Hauptbahnhof", into: need(app.textFields.firstMatch, "suchfeld-zuhause"))
        let homeResult = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Hauptbahnhof'")).firstMatch
        need(homeResult, "zuhause-ergebnis", timeout: 30).tap()
        let homeRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Zuhause' AND NOT label CONTAINS 'Festlegen'")).firstMatch
        need(homeRow, "zuhause-gespeichert")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Arbeit' AND label CONTAINS 'Festlegen'")).firstMatch.exists, "Arbeit noch leer")
        shot("favoriten")

        let searchField = need(app.textFields["Adresse oder Ort"], "suchfeld")
        type("Düsseldorf Hauptbahnhof", into: searchField)
        pause(6)
        shot("suche")
        app.swipeDown(velocity: .fast)

        // 6. Freunde und Einstellungen
        showChrome()
        need(app.buttons["Profil"], "profil-knopf").tap()   // öffnet direkt das Profil (24.11.)
        need(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH 'Hallo'")).firstMatch, "freunde-ansicht")
        shot("freunde-oben")

        let photoMenu = app.buttons["Foto hinzufügen"]
        if photoMenu.exists {
            photoMenu.tap()
            pause(1)
            shot("profilbild-menue")
            // Menü bzw. Fotoauswahl schließen (die Auswahl öffnet im Simulator direkt)
            pause(6)
            shot("profilbild-auswahl")
            var closed = false
            for label in ["Cancel", "Abbrechen", "Close", "Schließen"] {
                let b = app.buttons[label]
                if b.exists { b.tap(); closed = true; break }
            }
            if !closed { app.coordinate(withNormalizedOffset: CGVector(dx: 0.094, dy: 0.125)).tap() }
            pause(2)
        }

        // Einstellungen hinter dem Zahnrad
        need(app.buttons["Einstellungen"], "zahnrad").tap()
        need(app.navigationBars["Einstellungen"], "einstellungen-ansicht")
        shot("einstellungen-oben")
        let list = app.tables.firstMatch.exists ? app.tables.firstMatch : app.collectionViews.firstMatch
        list.swipeUp()
        shot("einstellungen-mitte")
        list.swipeUp()
        shot("einstellungen-unten")

        // Sprachansagen sind eine eigene Unterseite unter „App“.
        // Erst diese öffnen, dann die Auswahl der Navigationsstimme.
        for _ in 0..<4 where !app.buttons["Sprachansagen"].exists { list.swipeUp() }
        need(app.buttons["Sprachansagen"], "sprachansagen-einstellungen").tap()
        need(app.navigationBars["Sprachansagen"], "sprachansagen-ansicht")
        need(app.buttons["Navigationsstimme"], "stimme-zeile").tap()
        need(app.navigationBars["Navigationsstimme"], "stimme-ansicht")
        need(app.staticTexts["Automatisch"], "stimme-automatisch")
        shot("navigationsstimme")
        // Zurück: jeden zweiten Lauf blieb der Tipp wirkungslos (Seite schob noch ein) – gezielt den Zurück-Knopf,
        // erst wenn er antippbar ist, und einmal nachfassen
        let bar = app.navigationBars["Navigationsstimme"]
        let back = bar.buttons["Sprachansagen"].exists ? bar.buttons["Sprachansagen"] : bar.buttons.element(boundBy: 0)
        for _ in 0..<2 where !app.navigationBars["Sprachansagen"].exists {
            _ = back.waitForExistence(timeout: 3)
            if back.isHittable { back.tap() }
            _ = app.navigationBars["Sprachansagen"].waitForExistence(timeout: 4)
        }
        need(app.navigationBars["Sprachansagen"], "zurueck-sprachansagen")
        app.navigationBars["Sprachansagen"].buttons.firstMatch.tap()
        need(app.navigationBars["Einstellungen"], "zurueck-einstellungen")
        pause(1)

        // 7. Konto löschen (räumt das Testkonto auf)
        let deleteButton = need(app.buttons["Konto löschen"], "konto-loeschen")
        deleteButton.tap()
        shot("loeschen-dialog")
        need(app.buttons["Konto und alle Daten löschen"], "loeschen-bestaetigen").tap()

        // 8. Zurück beim Login
        need(app.buttons["Anmelden"], "login-nach-loeschen", timeout: 30)
        shot("nach-loeschen")
    }
}
