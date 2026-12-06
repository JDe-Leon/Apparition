import SwiftUI

#if !os(tvOS)
/// Tools > Copy App Data: one installed app's data to another, with no computer.
struct DataCopyView: View {
    let copy: DataCopyModel
    @State private var from: String?
    @State private var to: String?
    @State private var gameData = true
    @State private var gameSave = true
    @State private var modSettings = true
    @State private var loading = false
    @State private var error: String?
    @State private var confirming = false

    private var gamePair: Bool { DataCopyModel.isGamePair(from: from, to: to) }

    private var parts: DataCopyModel.Parts {
        guard gamePair else { return .all }
        var parts: DataCopyModel.Parts = []
        if gameData { parts.insert(.gameData) }
        if gameSave { parts.insert(.gameSave) }
        if modSettings { parts.insert(.modSettings) }
        return parts
    }

    private var ready: Bool {
        guard let from, let to else { return false }
        return from != to && !parts.isEmpty && !copy.running
    }

    var body: some View {
        Form {
            Section {
                if loading { ProgressView("Listing installed apps…") }
                if let error { Note(text: error, kind: .error) }
                picker("From", selection: $from)
                picker("To", selection: $to)
            } footer: {
                Text("Both apps must be installed and signed by a sideloader. The app you copy from isn't changed.")
            }
            .disabled(copy.running)
            if gamePair {
                Section {
                    Toggle("Game Data", isOn: $gameData)
                    Toggle("Game Save", isOn: $gameSave)
                    Toggle("Mod Settings", isOn: $modSettings)
                } header: {
                    Text("What to Copy")
                } footer: {
                    Text("Game Data is the downloaded assets, about 24 GB. Game Save is what the game remembers on this \(ThisDevice.noun), such as options and the last chapter chosen; leave it off to start that fresh. Progress is kept on the server. Mod settings already changed in the new app are kept.")
                }
                .disabled(copy.running)
            }
            if copy.running {
                progress
            } else {
                Section {
                    if let result = copy.result { note(result) }
                    Button("Copy Data…", systemImage: "doc.on.doc") { confirming = true }
                        .disabled(!ready)
                }
            }
        }
        .navigationTitle("Copy App Data")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                .disabled(loading || copy.running)
        }
        .task {
            // Listed again each time: the new app may have been installed since.
            if !copy.running { await refresh() }
        }
        .confirmationDialog("Copy this data?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Close Both Apps and Copy") {
                guard let from, let to else { return }
                copy.start(from: from, to: to, parts: parts)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files with the same names in \(name(to)) are replaced. Don't open either app until the copy is done.")
        }
    }

    private var progress: some View {
        Section {
            if copy.stopping {
                ProgressView("Stopping…")
            } else if copy.reconnecting {
                ProgressView("Connection lost, trying again…")
            } else if let progress = copy.progress, progress.copying, progress.reading {
                ProgressView("Copying, and finding the rest…")
                LabeledContent("Copied", value: "\(size(progress.bytes)), \(progress.files.formatted()) files")
                LabeledContent("Found So Far", value: "\(size(progress.bytesTotal)), \(progress.filesTotal.formatted()) files")
                if progress.keptFiles > 0 {
                    LabeledContent("Already There", value: progress.keptFiles.formatted())
                }
            } else if let progress = copy.progress, progress.copying {
                ProgressView(value: min(max(progress.fraction, 0), 1)) {
                    Text("\(Int(progress.fraction * 100))%").monospacedDigit()
                }
                LabeledContent("Data", value: "\(size(progress.bytes)) of \(size(progress.bytesTotal))")
                LabeledContent("Files", value: "\(progress.files.formatted()) of \(progress.filesTotal.formatted())")
                if progress.keptFiles > 0 {
                    LabeledContent("Already There", value: progress.keptFiles.formatted())
                }
                LabeledContent("Time Left", value: timeLeft)
            } else {
                ProgressView("Checking that everything fits…")
                if let progress = copy.progress {
                    LabeledContent("Found", value: (progress.filesTotal + progress.keptFiles).formatted())
                }
            }
            Button("Stop", systemImage: "stop.fill", role: .destructive) { copy.stop() }
                .disabled(copy.stopping)
        } header: {
            Text("Copying")
        } footer: {
            Text("Keep Apparition open and LocalDevVPN connected. The screen stays on until the copy is done. If it's interrupted, starting it again carries on where it stopped.")
        }
        .monospacedDigit()
    }

    private var timeLeft: String {
        guard let seconds = copy.secondsLeft else { return "Working it out…" }
        if seconds < 60 { return "Less than a minute" }
        return "About \(Int((seconds / 60).rounded(.up))) min"
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func name(_ id: String?) -> String { copy.apps.first { $0.bundleId == id }?.name ?? "the new app" }

    private func picker(_ title: String, selection: Binding<String?>) -> some View {
        Picker(title, selection: selection) {
            Text("Choose…").tag(String?.none)
            ForEach(copy.apps) { app in
                // Two copies of one app can share a name; the bundle ID tells them apart.
                Text(copy.apps.filter { $0.name == app.name }.count > 1 ? "\(app.name) (\(app.bundleId))" : app.name)
                    .tag(String?.some(app.bundleId))
            }
        }
    }

    @ViewBuilder
    private func note(_ result: DataCopyModel.Result) -> some View {
        switch result {
        case .done(let text): Note(text: text, kind: .success)
        case .incomplete(let text): Note(text: text, kind: .warning)
        case .failed(let text): Note(text: text, kind: .error)
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        let probe = copy.probe
        let outcome = await probe.listApps(host: probe.defaultTunnelHost, port: probe.defaultTunnelPort)
        error = outcome == "ok" ? nil : DeviceToolsModel.message(outcome)
        let ids = Set(copy.apps.map(\.bundleId))
        if let chosen = from, !ids.contains(chosen) { from = nil }
        if let chosen = to, !ids.contains(chosen) { to = nil }
        // The game's two copies are what this is for: chosen already when both are there.
        let suggested = copy.suggested
        if from == nil, to == nil, suggested.from != nil, suggested.to != nil {
            from = suggested.from
            to = suggested.to
        }
    }
}
#endif
