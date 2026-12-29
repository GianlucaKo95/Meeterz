import SwiftUI
import AuthenticationServices
import CryptoKit

struct RootView: View {
    @Environment(AuthStore.self) private var auth
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.ink.ignoresSafeArea()
            switch auth.state {
            case .loading:
                ProgressView().tint(Theme.accent)
            case .signedOut:
                SignInView()
            case .needsProfile(let userId):
                OnboardingView(userId: userId)
            case .ready(let profile):
                MainView()
                    .id(profile.id)
            }
        }
        .foregroundStyle(Theme.text)
        // Widget „Nächstes Ziel“: meeterz://route?lat=…&lng=…&name=… – Route berechnen und zeigen
        .onOpenURL { url in
            // Einladung, App schon installiert: meeterz://invite?von=…
            if let handle = Invite.handle(in: url) {
                Task { @MainActor in await Invite.accept(handle) }
                return
            }
            guard url.host == "route",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let lat = items.first(where: { $0.name == "lat" })?.value.flatMap(Double.init),
                  let lng = items.first(where: { $0.name == "lng" })?.value.flatMap(Double.init) else { return }
            let name = items.first(where: { $0.name == "name" })?.value ?? String(localized: "Ziel")
            Diag.log("Widget: Route nach \(name)")
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(800))   // Hauptansicht erst aufbauen lassen
                await AppModel.shared.navigation.planRoute(to: Place(id: "widget-\(lat),\(lng)", name: name, address: nil,
                                                                    coordinate: .init(latitude: lat, longitude: lng)))
            }
        }
        // Standortdienst sparsam: volles GPS nur bei sichtbarer App (siehe LocationService)
        .onChange(of: scenePhase, initial: true) { _, phase in
            AppModel.shared.location.setForeground(phase != .background)
            // Nach einer beendeten Route lief Mapbox im Vordergrund weiter (freie Fahrt) – im Hintergrund wieder anhalten
            if phase == .background { AppModel.shared.navigation.idleIfUnused() }
            if phase == .active {
                Task { await AppModel.shared.refreshSocial() }   // im Hintergrund nur alle 5 Min. abgeglichen
                AppModel.shared.parking.reloadIfMissing()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))   // Hauptansicht erst aufbauen lassen
                    AppModel.shared.navigation.showCarPlayDriveOnPhoneIfNeeded()
                    NavigationLiveActivityController.shared.ensureRunning()
                }
            }
        }
    }
}

struct SignInView: View {
    @Environment(AuthStore.self) private var auth
    @Environment(\.colorScheme) private var colorScheme
    /// Roh-Nonce geht an Supabase, der SHA-256-Hash an Apple – so ist das Token an diesen Login gebunden
    @State private var nonce = ""
    @State private var showEmailLogin = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            // Echtes Logo statt Systemsymbol, darunter drei kurze Nutzenzeilen (02.12.)
            VStack(spacing: 16) {
                Image("LogoMark")
                    .resizable().scaledToFit()
                    .frame(width: 132)
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text("Meeterz")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
            }
            VStack(alignment: .leading, spacing: 16) {
                benefit("person.2.fill", "Freunde live auf der Karte sehen")
                benefit("figure.2", "Unterwegs treffen – Meeterz findet den Punkt")
                benefit("car.2.fill", "Im Konvoi fahren, auch mit CarPlay")
            }
            .padding(.top, 8)
            Spacer()

            #if DEV_LOGIN
            EmailLoginForm(allowRegister: true)
            #else
            SignInWithAppleButton(.signIn) { request in
                nonce = Self.randomNonce()
                request.requestedScopes = [.fullName, .email]
                request.nonce = Self.sha256(nonce)
            } onCompletion: { result in
                switch result {
                case .success(let authorization):
                    guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                          let tokenData = credential.identityToken,
                          let idToken = String(data: tokenData, encoding: .utf8)
                    else {
                        auth.report(String(localized: "Apple hat kein gültiges Token geliefert."))
                        return
                    }
                    Task {
                        await auth.signInWithApple(idToken: idToken, rawNonce: nonce, fullName: credential.fullName)
                    }
                case .failure(let error):
                    // Abbrechen durch den Nutzer ist kein Fehler
                    if (error as? ASAuthorizationError)?.code != .canceled {
                        auth.report(error.localizedDescription)
                    }
                }
            }
            .signInWithAppleButtonStyle(colorScheme == .light ? .black : .white)
            .frame(height: 54)
            .clipShape(Capsule())

            // Für das Prüf-Konto (App Review) und bestehende E-Mail-Konten; neue Konten nur über Apple
            Button("Mit E-Mail anmelden") { showEmailLogin = true }
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .sheet(isPresented: $showEmailLogin) {
                    EmailLoginForm(allowRegister: false)
                        .padding(24)
                        .presentationDetents([.height(320)])
                }
            #endif

            if let msg = auth.errorMessage {
                Text(msg).foregroundStyle(Theme.danger).font(.footnote)
            }

            Link("Datenschutz", destination: Legal.privacyURL)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
        }
        .padding(24)
    }

    private func benefit(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
                .frame(width: 40, height: 40).background(Circle().fill(Theme.panelRaised))
            Text(text).font(.body).foregroundStyle(Theme.text)
        }
    }

    private static func randomNonce(length: Int = 32) -> String {
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in charset.randomElement(using: &generator)! })
    }

    private static func sha256(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum Legal {
    static let privacyURL = URL(string: "https://gianlucako95.github.io/Meeterz/datenschutz")!
    /// Webseite der App (bis zum App-Store-Eintrag der Link für Einladungen)
    static let appStoreURL = URL(string: "https://gianlucako95.github.io/Meeterz/")!
}

#if DEV_LOGIN && !DEBUG
#error("DEV_LOGIN darf nicht in Release-Builds landen – MEETERZ_FLAGS in Config.xcconfig leeren.")
#endif

/// E-Mail-Login: im Test-Build (kostenlose Apple-ID) mit Registrieren, im Release nur Anmelden – für das
/// Prüf-Konto, das in Supabase angelegt wird (App Review verlangt Zugangsdaten). Supabase: Email-Provider an.
private struct EmailLoginForm: View {
    @Environment(AuthStore.self) private var auth
    let allowRegister: Bool
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 12) {
            if allowRegister {
                Text("TEST-LOGIN").font(.footnote.weight(.semibold)).foregroundStyle(.orange)
            }
            TextField("E-Mail", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
            Group {
                if allowRegister { SecureField("Passwort (mind. 6 Zeichen)", text: $password) }
                else { SecureField("Passwort", text: $password) }
            }
                .textContentType(.password)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
            HStack(spacing: 12) {
                if allowRegister {
                    Button("Registrieren") { submit(register: true) }
                        .buttonStyle(SecondaryButtonStyle())
                }
                Button("Anmelden") { submit(register: false) }
                    .buttonStyle(PrimaryButtonStyle())
            }
            .disabled(busy || email.isEmpty || password.count < 6)
            if let msg = auth.errorMessage, !allowRegister {
                Text(msg).foregroundStyle(Theme.danger).font(.footnote)
            }
        }
    }

    private func submit(register: Bool) {
        Task {
            busy = true
            await auth.emailSignIn(email: email, password: password, register: register)
            busy = false
        }
    }
}

struct OnboardingView: View {
    @Environment(AuthStore.self) private var auth
    let userId: UUID
    @State private var handle = ""
    @State private var displayName = ""

    private var handleValid: Bool {
        handle.lowercased().range(of: "^[a-z0-9_]{3,20}$", options: .regularExpression) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Wie sollen dich\ndeine Freunde sehen?")
                .font(Theme.display)
                .padding(.top, 40)

            VStack(alignment: .leading, spacing: 8) {
                Text("Anzeigename").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                TextField("z. B. Luca", text: $displayName)
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Benutzername").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                TextField("@benutzername", text: $handle)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
                Text("Darüber finden dich Freunde. 3–20 Zeichen: a–z, 0–9, _")
                    .font(.footnote).foregroundStyle(Theme.muted)
            }

            if let msg = auth.errorMessage {
                Text(msg.contains("duplicate") ? String(localized: "Dieser Benutzername ist schon vergeben.") : msg)
                    .foregroundStyle(Theme.danger).font(.footnote)
            }

            Spacer()
            Button("Los geht's") {
                Task { await auth.createProfile(userId: userId, handle: handle, displayName: displayName) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!handleValid || displayName.isEmpty)
            .opacity(!handleValid || displayName.isEmpty ? 0.5 : 1)
        }
        .padding(24)
        .onAppear {
            if displayName.isEmpty, let name = auth.suggestedDisplayName { displayName = name }
        }
    }
}
