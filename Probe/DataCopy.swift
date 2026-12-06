import DebugTrace
import Foundation
import Observation
import UIKit

private let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "Apparition", category: "DataCopy")

extension IDevice {
    /// Opens a tunnel and copies the data of the installed app `from` to the installed app `to`
    /// until done or apparition_tool_stop(`key`) (apparition_copy_app_data). `onProgress` gets each
    /// report's JSON on a background thread. Blocks for the whole copy, with the tunnel open.
    static func copyAppData(target: Target, hostname: String, file: PairingFile,
                            pin: PinCallback?, context: UnsafeMutableRawPointer, key: String,
                            from: String, to: String, parts: UInt32, freeBytes: UInt64,
                            onProgress: @escaping @Sendable (Data) -> Void) throws -> [String: Any] {
        try withTunnel(target, hostname: hostname, file: file, pin: pin, context: context) { adapter, handshake in
            let box = Unmanaged.passRetained(JSONEventBox(onProgress))
            defer { box.release() }
            return AccountModel.call(apparition_copy_app_data(adapter, handshake, key, from, to, parts, freeBytes, { raw, json in
                guard let raw, let json else { return }
                // Copied out at once: the text is only valid during the call.
                let data = Data(bytes: json, count: strlen(json))
                Unmanaged<JSONEventBox>.fromOpaque(raw).takeUnretainedValue().receive(data)
            }, box.toOpaque()))
        }
    }
}

/// Copying one installed app's data to another, on the device (core/src/datacopy.rs). The copy
/// can take half an hour, so it lives here and not in its screen.
@MainActor @Observable
final class DataCopyModel {
    /// What FF7EC Reunion gets from the old FF7EC; other apps are copied whole.
    struct Parts: OptionSet, Hashable, Sendable {
        let rawValue: UInt32
        static let gameData = Parts(rawValue: 1)
        static let gameSave = Parts(rawValue: 2)
        static let modSettings = Parts(rawValue: 4)
        static let all: Parts = [.gameData, .gameSave, .modSettings]
    }

    struct Progress: Decodable, Sendable {
        let phase: String
        /// Folders are still being read: the totals grow, and there's no fraction yet.
        let reading: Bool
        let files: Int
        let filesTotal: Int
        let bytes: Int64
        let bytesTotal: Int64
        let keptFiles: Int
        let fraction: Double
        let seconds: Double

        var copying: Bool { phase == "copying" }
    }

    enum Result: Equatable {
        case done(String)
        /// Some files didn't arrive, or the copy ended early.
        case incomplete(String)
        case failed(String)
    }

    private final class ReplyBox: @unchecked Sendable {
        var ended: String?
        var failed: [String] = []
    }

    private nonisolated static let key = "data-copy"
    /// A dropped connection is tried again this many times; what arrived isn't copied again.
    private static let attempts = 4

    let probe: ProbeModel
    private(set) var running = false
    private(set) var stopping = false
    private(set) var reconnecting = false
    private(set) var progress: Progress?
    private(set) var result: Result?
    /// When the totals were known and copying went on: the time left is measured from here.
    private var copyingSince: (seconds: Double, fraction: Double)?

    init(probe: ProbeModel) { self.probe = probe }

    // MARK: The apps

    private static func isApp(_ id: String, _ base: String) -> Bool { id == base || id.hasPrefix(base + ".") }

    /// The old FF7EC to FF7EC Reunion: the copy whose parts can be chosen.
    static func isGamePair(from: String?, to: String?) -> Bool {
        guard let from, let to else { return false }
        return isApp(from, "com.square-enix.ff7ecww") && isApp(to, "com.ff7ec.reunion")
    }

    /// The apps whose data can be read and written: development-signed, and not Apparition.
    var apps: [ProbeModel.DeviceApp] {
        probe.deviceApps
            .filter { $0.debuggable && $0.bundleId != Bundle.main.bundleIdentifier }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var suggested: (from: String?, to: String?) {
        (apps.first { Self.isApp($0.bundleId, "com.square-enix.ff7ecww") }?.bundleId,
         apps.first { Self.isApp($0.bundleId, "com.ff7ec.reunion") }?.bundleId)
    }

    // MARK: The copy

    /// Seconds left, once enough was copied to tell.
    var secondsLeft: Double? {
        guard let progress, progress.copying, !progress.reading, let start = copyingSince else { return nil }
        let (done, took) = (progress.fraction - start.fraction, progress.seconds - start.seconds)
        guard took > 10, done > 0.002 else { return nil }
        return (1 - progress.fraction) * took / done
    }

    func start(from: String, to: String, parts: Parts) {
        guard !running else { return }
        running = true
        stopping = false
        result = nil
        Task {
            // A locked device can suspend Apparition's connection; the screen stays on meanwhile.
            UIApplication.shared.isIdleTimerDisabled = true
            result = await copy(from: from, to: to, parts: parts)
            UIApplication.shared.isIdleTimerDisabled = false
            running = false
            stopping = false
            reconnecting = false
        }
    }

    func stop() {
        guard running else { return }
        stopping = true
        probe.stopToolSession(Self.key)
    }

    private func copy(from: String, to: String, parts: Parts) async -> Result {
        for attempt in 1... {
            progress = nil
            copyingSince = nil
            let reply = ReplyBox()
            let free = Self.freeBytes
            let outcome = await probe.runToolSession(Self.key, action: "data-copy", host: probe.defaultTunnelHost, port: probe.defaultTunnelPort) { target, file, context in
                let answer = try IDevice.copyAppData(target: target, hostname: ProbeModel.hostname, file: file, pin: nil, context: context,
                                                     key: Self.key, from: from, to: to, parts: parts.rawValue, freeBytes: free) { data in
                    guard let progress = try? JSONDecoder().decode(Progress.self, from: data) else { return }
                    Task { @MainActor in self.received(progress) }
                }
                guard answer["ok"] as? Bool == true else {
                    throw IDevice.ProbeError(answer["error"] as? String ?? "the copy failed")
                }
                reply.ended = answer["ended"] as? String
                reply.failed = answer["failed"] as? [String] ?? []
                let detail = "\(reply.ended ?? "ended"): \(answer["files"] ?? 0) files, \(answer["bytes"] ?? 0) bytes, \(reply.failed.count) failed"
                return { attempt in attempt.detail = detail }
            }
            if outcome == "ok" {
                if reply.ended == "stopped" {
                    return .incomplete("Stopped. Nothing in the old app was changed. Start the copy again to carry on where it stopped; until it finishes, don't open the new app.")
                }
                guard let first = reply.failed.first else { return .done(summary) }
                log.error("data copy: \(reply.failed.count, privacy: .public) files failed")
                return .incomplete("\(reply.failed.count) files didn't copy. Start the copy again to retry them. The first: \(first)")
            }
            if stopping { return .incomplete("Stopped. Start the copy again to carry on where it stopped.") }
            guard outcome.contains("connection to the device was lost"), attempt < Self.attempts else {
                return .failed(DeviceToolsModel.message(outcome))
            }
            log.notice("data copy: connection lost, trying again")
            reconnecting = true
            try? await Task.sleep(for: .seconds(3))
            if stopping { return .incomplete("Stopped. Start the copy again to carry on where it stopped.") }
        }
        return .failed("the copy failed")
    }

    private func received(_ new: Progress) {
        guard running else { return }
        reconnecting = false
        if new.copying, !new.reading, copyingSince == nil { copyingSince = (new.seconds, new.fraction) }
        // Reports hop to the main actor one by one and could arrive out of order.
        if let old = progress, old.seconds > new.seconds { return }
        progress = new
    }

    private var summary: String {
        guard let progress else { return "Done." }
        let size = ByteCountFormatter.string(fromByteCount: progress.bytes, countStyle: .file)
        var text = progress.files == 0 ? "Done. Nothing more needed copying" : "Done. Copied \(progress.files.formatted()) files, \(size)"
        if progress.keptFiles > 0 { text += "; \(progress.keptFiles.formatted()) were already there" }
        return text + "."
    }

    /// Free storage, counting what the system would clear to make room. 0 when unknown.
    private static var freeBytes: UInt64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        #if os(tvOS)
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return UInt64(max(0, values?.volumeAvailableCapacity ?? 0))
        #else
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return UInt64(max(0, values?.volumeAvailableCapacityForImportantUsage ?? 0))
        #endif
    }
}
