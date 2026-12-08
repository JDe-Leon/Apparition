import DebugTrace
import RAVEUI
import SwiftUI
import UniformTypeIdentifiers

private let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "Apparition", category: "Setup")

/// Which of the four setup steps are done, read from the models (and the paired device saved
/// in UserDefaults by ProbeModel).
struct SetupStatus {
    let companion: Bool
    let paired: Bool
    let anisette: Bool
    let account: Bool

    @MainActor
    init(model: ProbeModel, account: AccountModel, pairedUDID: String?) {
        companion = model.routeChosen
        paired = model.hasPairingFile && pairedUDID != nil && model.pairingProblem == nil
        anisette = account.hasAnisette
        // Signed in now, or able to sign in unattended with the remembered password (not while
        // that waits for the person, after a 2FA code went unentered).
        // Signing in needs an anisette server, whose field is in this step, so a remembered password
        // alone isn't done (an imported certificate signs without an Apple ID, so it needs none).
        let signIn = account.team != nil || (account.rememberPassword && Keychain.hasPassword && !account.autoSignInPaused)
        self.account = signIn && (anisette || SigningStore.signsWithOwnCertificate)
    }

    /// The Connection step: how to reach the device. The anisette server belongs to the Apple ID step.
    var connection: Bool { companion }

    static let stepCount = 3
    var doneCount: Int { [connection, paired, account].filter { $0 }.count }
    var complete: Bool { doneCount == Self.stepCount }

    /// Whether the window opens on the Library rather than Setup. At launch nobody is signed in
    /// yet (the session lives in memory), so an Apple ID signed in with before counts as done:
    /// the next install or refresh signs in again, or asks.
    @MainActor
    static func opensOnLibrary(model: ProbeModel, account: AccountModel) -> Bool {
        let status = SetupStatus(model: model, account: account,
                                 pairedUDID: UserDefaults.standard.string(forKey: "pairedUDID"))
        // An imported certificate signs without an Apple ID, so anisette and sign-in can wait.
        let signer = SigningStore.signsWithOwnCertificate || (status.anisette && (status.account || account.lastAppleID != nil))
        return status.companion && status.paired && signer
    }
}

/// First-run setup, also reachable later from its tab: companion, pairing, anisette, Apple ID.
struct SetupView: View {
    let model: ProbeModel
    let account: AccountModel
    let companions: CompanionFinder
    let onFinish: () -> Void

    @AppStorage("pairedUDID") private var pairedUDID: String?

    var body: some View {
        let status = SetupStatus(model: model, account: account, pairedUDID: pairedUDID)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    RAVEScreenHeading("Setup")
                    intro(status)
                    StepPanel(number: 1, title: "Connection", systemImage: "macbook.and.visionpro", done: status.connection) {
                        ConnectionView(model: model, account: account, companions: companions)
                    }
                    StepPanel(number: 2, title: "Pair This \(ThisDevice.title)", systemImage: "link", done: status.paired,
                              blocked: status.companion ? nil : "Choose how Apparition connects first: pairing goes through it.") {
                        PairStep(model: model)
                    }
                    StepPanel(number: 3, title: "Apple ID", systemImage: "person.crop.circle", done: status.account) {
                        AppleIDStep(account: account)
                    }
                    finish(status)
                }
                .pagePadding()
                .frame(maxWidth: 960)
                .frame(maxWidth: .infinity)
            }
            .raveScreenTitle("Setup")
        }
    }

    private func intro(_ status: SetupStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Apparition installs apps on this \(ThisDevice.noun), signed with your own Apple ID, and keeps them refreshed. Three things make that work.")
                .font(.title3)
                .foregroundStyle(.secondary)
            ProgressView(value: Double(status.doneCount), total: Double(SetupStatus.stepCount)) {
                Text("\(status.doneCount) of \(SetupStatus.stepCount) done").font(.callout.weight(.medium))
            }
            .frame(maxWidth: 360)
        }
    }

    private func finish(_ status: SetupStatus) -> some View {
        HStack {
            if status.complete {
                Note(text: "All set. Apps you install are signed for this \(ThisDevice.noun) and can be refreshed from the Library.", kind: .success)
            } else {
                Note(text: "You can come back to Setup at any time.")
            }
            Spacer()
            if status.complete {
                Button("Go to Library", action: onFinish)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            } else {
                Button("Finish Later", action: onFinish)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .focusRow()
    }
}

/// A step's title with its icon, or the title alone where there's no room for the icon.
private struct PanelTitleStyle: LabelStyle {
    let iconless: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconless {
            configuration.title
        } else {
            Label(configuration)
        }
    }
}

/// One numbered step: a header with its status, then its content.
private struct StepPanel<Content: View>: View {
    let number: Int
    let title: String
    let systemImage: String
    let done: Bool
    var blocked: String? = nil
    @ViewBuilder let content: Content
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        Card(padding: 28) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(done ? Color.green.opacity(0.25) : Color.white.opacity(0.1))
                        if done {
                            Image(systemName: "checkmark").font(.headline).foregroundStyle(.green)
                        } else {
                            Text("\(number)").font(.headline)
                        }
                    }
                    .frame(width: 40, height: 40)
                    Label(title, systemImage: systemImage)
                        .font(.title2.weight(.semibold))
                        // On a phone the icon leaves the title a few letters a line.
                        .labelStyle(PanelTitleStyle(iconless: sizeClass == .compact))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if done {
                        StatusPill(text: "Done", systemImage: "checkmark.circle.fill", tint: .green)
                    } else if blocked != nil {
                        StatusPill(text: "Waiting", systemImage: "hourglass", tint: .secondary)
                    } else {
                        StatusPill(text: "To do", systemImage: "circle.dashed", tint: .orange)
                    }
                }
                if let blocked, !done {
                    Note(text: blocked, kind: .info)
                }
                content
            }
        }
    }
}

// MARK: - 2. Pairing

struct PairStep: View {
    let model: ProbeModel

    @AppStorage("pairedUDID") private var pairedUDID: String?
    @AppStorage("pairedName") private var pairedName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.pairingProblem == .rejected {
                Note(text: "This \(ThisDevice.noun) no longer trusts Apparition's pairing, so installs, refreshes and JIT fail until you pair again.", kind: .warning)
            } else if model.hasPairingFile, pairedUDID != nil {
                Note(text: "Paired with \(pairedName ?? "this \(ThisDevice.noun)").", kind: .success)
            }
            #if os(visionOS)
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Open Settings > General > Remote Devices in a window beside this one, and leave it open.")
                Text("2. Start pairing here. Settings shows a 6-digit code; type it below.")
                Text("3. Apparition then reads this \(ThisDevice.noun)'s identity through the tunnel to confirm.")
            }
            .foregroundStyle(.secondary)

            serviceStatus
            #elseif os(tvOS)
            // Settings' pairing screen closes when Apparition comes back to the front, so a
            // computer pairs instead and hands Apparition its own record when it installs it.
            VStack(alignment: .leading, spacing: 8) {
                Text("1. Open Settings > Remotes and Devices > Remote App and Devices on this Apple TV.")
                Text("2. On a computer on the same network, open the Apparition desktop app (or run apparition pair, then apparition install). The Apple TV shows a code twice: once for the computer, once for Apparition.")
                Text("3. Come back here and confirm the identity.")
            }
            .foregroundStyle(.secondary)
            if !model.hasPairingFile {
                Note(text: "Not paired yet. Installing Apparition from a computer pairs it; for the copy already here, run apparition pair, then apparition pairing hand-off.", kind: .info)
            }
            #else
            // iOS 27 lets a device pair with an app on itself, from Settings > Developer Mode
            // (SelfPairing). Below that it can't, so the pairing comes as a file: from another
            // tool on the device (SideInstaller, StikDebug), another iPhone (SideInstaller's Side
            // by Side) or a computer.
            if SelfPairing.isAvailable {
                SelfPairingPanel(model: model)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(SelfPairing.isAvailable ? "Or import a pairing file:" : "Import a pairing file:")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("One from SideInstaller (Pairing > Export), StikDebug, iLoader or idevice_pair works, or the one the Apparition desktop app makes. Pick it here, share it to Apparition, or put it in Files > Apparition.")
                Text("Apparition keeps a copy of the pairing in this \(ThisDevice.noun)'s Keychain, so reinstalling Apparition doesn't lose it.")
                    .font(.callout)
            }
            .foregroundStyle(.secondary)
            if !model.hasPairingFile {
                Note(text: "Not paired yet: installs, refreshes and JIT need a pairing.", kind: .info)
            }
            if let importNote {
                Note(text: importNote.text, kind: importNote.failed ? .error : .success)
            }
            #endif

            HStack(spacing: 12) {
                #if os(visionOS)
                Button {
                    guard let port = model.selfManualPairingPort else { return }
                    log.info("pairing through the \(model.connectionMode?.rawValue ?? "default", privacy: .public) connection, port \(port, privacy: .public)")
                    Task {
                        await model.pair(host: model.defaultTunnelHost, port: port)
                        if model.latestAttempt("pair")?.outcome == "ok" {
                            await model.identify(host: model.defaultTunnelHost, port: model.defaultTunnelPort)
                        }
                    }
                } label: {
                    Label(model.hasPairingFile ? "Pair Again" : "Start Pairing", systemImage: "link.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy || !model.routeChosen || model.selfManualPairingPort == nil)
                #endif

                #if os(iOS)
                Button {
                    importing = true
                } label: {
                    Label("Import Pairing File…", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.bordered)
                .disabled(model.busy)
                #endif

                Button("Confirm Identity") {
                    Task { await model.identify(host: model.defaultTunnelHost, port: model.defaultTunnelPort) }
                }
                .buttonStyle(.bordered)
                .disabled(model.busy || !model.routeChosen || !model.hasPairingFile)
                .help("Open a tunnel and read this \(ThisDevice.noun)'s name and UDID, which signing needs")

                if model.busy { ProgressView() }
            }
            .focusRow()

            attemptNote("pair", label: "Pairing")
            attemptNote("identify", label: "Identity check")
        }
        .onAppear {
            if model.advertised.isEmpty { model.startBrowsing() }
        }
        #if os(iOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): importPairing(from: url)
            case .failure(let error): importNote = (error.localizedDescription, true)
            }
        }
        #endif
    }

    #if os(iOS)
    @State private var importing = false
    @State private var importNote: (text: String, failed: Bool)?

    private func importPairing(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let found = try PairingRecord.importFile(Data(contentsOf: url))
            importNote = ("Imported \(found.description). Checking it with this \(ThisDevice.noun)…", false)
            model.refreshPairing()
            Task { await model.identify(host: model.defaultTunnelHost, port: model.defaultTunnelPort) }
        } catch {
            importNote = ("\(error)", true)
        }
    }
    #endif

    @ViewBuilder
    private var serviceStatus: some View {
        if let port = model.selfManualPairingPort {
            Note(text: "Found this \(ThisDevice.noun)'s pairing service (port \(port)).", kind: .success)
        } else {
            HStack(spacing: 12) {
                Note(text: "Looking for the pairing service. It appears while Remote Devices is open in Settings.", kind: .info)
                Button("Look Again") { model.startBrowsing() }
                    .buttonStyle(.borderless)
            }
            .focusRow()
        }
    }

    @ViewBuilder
    private func attemptNote(_ action: String, label: String) -> some View {
        if let attempt = model.latestAttempt(action) {
            switch attempt.outcome {
            case nil: Note(text: "\(label) in progress…")
            case "ok": Note(text: "\(label) succeeded\(attempt.peer.map { ": \($0.name)" } ?? "").", kind: .success)
            case let outcome?: Note(text: "\(label) failed: \(outcome)", kind: .error)
            }
        }
    }
}

// MARK: - 4. Apple ID

struct AppleIDStep: View {
    let account: AccountModel

    @State private var email = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !account.hasAnisette {
                Note(text: "No anisette server is set, and Apple's sign-in needs one. Tap Default under Anisette server below, or pair with your computer in the Connection step.", kind: .warning)
            }
            if let team = account.team {
                Note(text: "Signed in\(account.email.map { " as \($0)" } ?? ""), team \(team.name ?? team.id).", kind: .success)
            } else {
                if account.rememberPassword && Keychain.hasPassword {
                    if account.autoSignInPaused {
                        Note(text: "Refreshes are waiting for you: Apple asked for a two-factor code when Apparition last signed in on its own. Sign in with the remembered password to enter one.", kind: .warning)
                        Button("Sign In with Remembered Password") {
                            Task { await account.signInWithRememberedPassword(byPerson: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(account.busy || !account.hasAnisette)
                    } else {
                        Note(text: "Your password is remembered on this \(ThisDevice.noun), so refreshes sign in on their own. Sign in now to check it.", kind: .success)
                    }
                }
                form
            }
            if let request = account.twoFactor {
                TwoFactorPrompt(account: account, request: request)
            }
            if account.busy && account.twoFactor == nil {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(account.downloadProgress ?? "Signing in…").foregroundStyle(.secondary)
                }
            }
            if let error = account.lastError {
                Note(text: error, kind: .error)
            }
            if account.developerSessionPending {
                Button("Retry Developer Sign-In") { Task { await account.retryDeveloperSession() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(account.busy)
                Text("Your Apple ID is verified. Developer access can be retried for 15 minutes without entering your password or another code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            AnisetteServerField(account: account)
            #if os(iOS)
            AdoptCertificateSection(account: account)
            #endif
            Note(text: "Apple IDs protected with security keys can't sign in here: Apple then asks for the key, which Apparition can't answer on the \(ThisDevice.noun). Use an Apple ID without security keys (a free one works).")
        }
        .onAppear { if email.isEmpty { email = account.lastAppleID ?? "" } }
        .hostsTwoFactorPrompt(account)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Apps are signed with your own Apple ID, as Xcode would. Your password goes straight to Apple. A free Apple ID works; its apps need refreshing every 7 days.")
                .foregroundStyle(.secondary)
            TextField("Apple ID (email)", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .roundedFieldStyle()
                .frame(maxWidth: 420)
            SecureField("Password", text: $password)
                .textContentType(.password)
                .roundedFieldStyle()
                .frame(maxWidth: 420)
                .onSubmit(signIn)
            Toggle(isOn: Binding(get: { account.rememberPassword }, set: { account.rememberPassword = $0 })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remember password")
                    Text("Kept only in this \(ThisDevice.noun)'s Keychain (never synced), so refreshes can sign in with nobody present. Turning this off deletes it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 620)
            Button("Sign In", action: signIn)
                .buttonStyle(.borderedProminent)
                .disabled(account.busy || email.isEmpty || password.isEmpty || !account.hasAnisette)
        }
    }

    /// The password goes from the field into AccountModel.signIn and nowhere else.
    private func signIn() {
        guard !account.busy, !email.isEmpty, !password.isEmpty else { return }
        let (address, secret) = (email.trimmingCharacters(in: .whitespaces), password)
        password = ""
        Task { await account.signIn(email: address, password: secret) }
    }
}

/// Where sign-in gets its anisette data: the default server, another anisette v3 server's
/// address, or a paired computer (Connection). Kept editable in case a server goes away.
struct AnisetteServerField: View {
    let account: AccountModel

    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Anisette server").font(.headline)
            if account.hasSecureCompanion {
                Text("Signing in through your paired computer. Enter a server's address to use it instead.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Apple's sign-in needs anisette data. Apparition gets it from this server; your Apple ID and password never go to it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            TextField(AccountModel.defaultAnisetteURL, text: $draft)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .roundedFieldStyle()
                .frame(maxWidth: 420)
                .onSubmit(save)
            HStack(spacing: 12) {
                Button("Use This Server", action: save)
                    .buttonStyle(.bordered)
                    .disabled(account.busy || !AccountModel.isAnisetteServer(draft) || draft.trimmingCharacters(in: .whitespaces) == account.anisetteURL)
                Button("Default") {
                    draft = AccountModel.defaultAnisetteURL
                    save()
                }
                .buttonStyle(.borderless)
                .disabled(account.busy || account.anisetteURL == AccountModel.defaultAnisetteURL)
            }
            .focusRow()
            if !draft.isEmpty, !AccountModel.isAnisetteServer(draft) {
                Note(text: "Enter the server's full address, starting with https://.", kind: .warning)
            }
        }
        .onAppear { draft = account.usesAnisetteServer ? account.anisetteURL : "" }
    }

    private func save() {
        let address = draft.trimmingCharacters(in: .whitespaces)
        guard AccountModel.isAnisetteServer(address) else { return }
        account.anisetteURL = address
    }
}

#if os(iOS)
/// Pairing this iPhone or iPad with Apparition from its own Settings (iOS 27 and later).
struct SelfPairingPanel: View {
    let model: ProbeModel
    @State private var pairing = SelfPairing.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pair this \(ThisDevice.noun), no computer needed:").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Tap Start Pairing, and allow Local Network, notifications and location if asked (location only keeps Apparition running while you're in Settings; it's never read).")
                Text("2. Open Settings > Privacy & Security > Developer Mode, scroll to the bottom and tap Pair with Apparition.")
                Text("3. Enter this \(ThisDevice.noun)'s passcode, then the 6-digit code Apparition shows (it also arrives as a notification).")
                Text("4. Come back here. Connect LocalDevVPN so Apparition can confirm the pairing.")
            }
            .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if pairing.running {
                    Button("Stop Pairing", role: .destructive) { pairing.cancel() }
                        .buttonStyle(.bordered)
                    ProgressView()
                } else {
                    Button {
                        Task {
                            await pairing.start { _, _ in
                                model.refreshPairing()
                                Task { _ = await model.identify(host: model.defaultTunnelHost, port: model.defaultTunnelPort) }
                            }
                        }
                    } label: {
                        Label(model.hasPairingFile ? "Pair Again" : "Start Pairing", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
                }
            }
            switch pairing.state {
            case .idle: EmptyView()
            case .waiting:
                Note(text: "Waiting for Settings: tap Pair with Apparition under Privacy & Security > Developer Mode.", kind: .info)
            case .code(let code):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Code for Settings").font(.callout).foregroundStyle(.secondary)
                    Text(code).font(.system(size: 40, weight: .bold, design: .monospaced))
                }
            case .paired(let name):
                Note(text: "Paired with \(name).", kind: .success)
            case .failed(let error):
                Note(text: error, kind: .error)
            }
        }
    }
}
#endif

#if os(iOS)
/// Signing with the certificate of the tool that installed Apparition (SideInstaller, SideStore,
/// AltStore). A free Apple ID holds two certificates; that tool has used one, and often something
/// else the other, so Apparition asking for its own fails with error 7460, and revoking theirs would
/// stop the apps they signed, Apparition included. Their exported .p12 lets Apparition sign with
/// the same certificate instead.
struct AdoptCertificateSection: View {
    let account: AccountModel

    @State private var picking = false
    private var adoption: CertificateAdoption { .shared }

    var body: some View {
        @Bindable var adoption = self.adoption
        VStack(alignment: .leading, spacing: 8) {
            Text("Certificate").font(.headline)
            Text("Installed Apparition with SideStore or SideInstaller? Sign with that app's certificate, so Apparition doesn't need one of your Apple ID's two (error 7460). SideStore can hand it over: tap Get SideStore's Certificate and allow it there. Otherwise export it (SideInstaller: Certificates > Export, no password needed) and choose the file.")
                .font(.callout)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
            if adoption.needsPassword {
                SecureField("The .p12's password", text: $adoption.password)
                    .roundedFieldStyle()
                    .frame(maxWidth: 420)
                    .onSubmit { adoption.adopt(account: account) }
                Button("Use It") { adoption.adopt(account: account) }
                    .buttonStyle(.borderedProminent)
                    .disabled(adoption.password.isEmpty)
            }
            if let note = adoption.note {
                Note(text: note.text, kind: note.failed ? .error : .success)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                // Copied out while access lasts; the password may be asked for after.
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try adoption.receive(Data(contentsOf: url), password: "", account: account)
                } catch {
                    adoption.note = ("Couldn't read that file: \(error.localizedDescription)", true)
                }
            case .failure(let error):
                adoption.note = (error.localizedDescription, true)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button {
            CertificateAdoption.shared.askSideStore()
        } label: {
            Label("Get SideStore's Certificate", systemImage: "arrow.down.app")
        }
        .buttonStyle(.borderedProminent)
        .disabled(account.busy)
        Button {
            picking = true
        } label: {
            Label("Choose a .p12…", systemImage: "person.badge.key")
        }
        .buttonStyle(.bordered)
        .disabled(account.busy)
    }
}

/// Adopting another app's certificate: from a picked .p12, or from SideStore, which hands its
/// certificate back through `apparition://certificate?data=<base64 .p12>&password=…` after the
/// person allows it there. Shared, as the reply arrives through the app's URL handler.
@MainActor @Observable
final class CertificateAdoption {
    static let shared = CertificateAdoption()

    var password = ""
    var needsPassword = false
    var note: (text: String, failed: Bool)?
    @ObservationIgnored private var file: URL?

    /// Opens SideStore, asking for its certificate.
    func askSideStore() {
        let callback = "apparition://certificate?data=$(BASE64_CERT)&password=$(PASSWORD)"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = callback.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "sidestore://certificate?callback_template=\(encoded)") else { return }
        note = nil
        UIApplication.shared.open(url) { opened in
            if !opened {
                Task { @MainActor in
                    CertificateAdoption.shared.note = ("SideStore isn't installed (or didn't answer). Export the certificate from the app that installed Apparition and choose the file instead.", true)
                }
            }
        }
    }

    func receive(reply url: URL, account: AccountModel) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name.lowercased() == name }?.value }
        // Base64 or base64url; a "+" may have become a space on the way.
        var base64 = (value("data") ?? "").replacingOccurrences(of: " ", with: "+")
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard !base64.isEmpty, let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            note = ("SideStore didn't send a certificate. Make sure you're signed in there, then try again.", true)
            return
        }
        do {
            try receive(data, password: value("password") ?? "", account: account)
        } catch {
            note = ("Couldn't keep SideStore's certificate: \(error.localizedDescription)", true)
        }
    }

    func receive(_ data: Data, password: String, account: AccountModel) throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("adopt.p12")
        try? FileManager.default.removeItem(at: copy)
        try data.write(to: copy)
        file = copy
        self.password = password
        needsPassword = false
        adopt(account: account)
    }

    func adopt(account: AccountModel) {
        guard let file else { return }
        guard let email = account.email ?? account.lastAppleID, !email.isEmpty else {
            note = ("Sign in with your Apple ID first, then get the certificate again.", true)
            return
        }
        let reply = AccountModel.call(apparition_adopt_certificate_p12(AccountModel.dataDir.path, email, file.path, password))
        if reply["ok"] as? Bool == true {
            try? FileManager.default.removeItem(at: file)
            self.file = nil
            needsPassword = false
            password = ""
            let name = reply["name"] as? String ?? "that certificate"
            note = ("Apparition now signs with \(name). Install or refresh again.", false)
        } else {
            let error = reply["error"] as? String ?? "That certificate couldn't be used."
            // A .p12 exported with a password asks for it.
            if error.contains("password"), !needsPassword {
                needsPassword = true
                password = ""
                note = nil
            } else {
                note = (error, true)
            }
        }
    }
}
#endif
