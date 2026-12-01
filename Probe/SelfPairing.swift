import DebugTrace
import Foundation
import Observation
import UserNotifications

#if os(iOS)

private let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "Apparition", category: "SelfPairing")

/// Pairing this iPhone or iPad with Apparition from its own Settings, with no computer (iOS 27
/// and later): the core runs a pairable host (core/src/selfpair.rs), this advertises it over
/// Bonjour, and the person taps "Pair with Apparition" under Settings > Privacy & Security >
/// Developer Mode and types the code shown here. Settings is in front meanwhile, so Apparition
/// keeps running in the background (as for JIT) and posts the code as a notification too.
@MainActor @Observable
final class SelfPairing: NSObject {
    /// Only iOS 27 and later offer "Pair with …" in Settings.
    nonisolated static var isAvailable: Bool {
        #if os(iOS)
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        #else
        false
        #endif
    }

    static let shared = SelfPairing()

    enum State: Equatable {
        case idle
        /// Listening and advertised; waiting for Settings.
        case waiting
        /// The device connected: Settings asks for this code.
        case code(String)
        case paired(String)
        case failed(String)
    }

    private(set) var state: State = .idle
    var running: Bool {
        switch state {
        case .waiting, .code: true
        default: false
        }
    }

    @ObservationIgnored private var service: NetService?
    @ObservationIgnored private let keepAlive = JITKeepAlive()
    @ObservationIgnored private static let codeNotification = "self-pairing-code"

    /// The core's callbacks arrive on its thread; this carries them to the main actor.
    private final class Callbacks {
        let ready: @Sendable (UInt16, String, [String: String]) -> Void
        let code: @Sendable (String) -> Void
        init(ready: @escaping @Sendable (UInt16, String, [String: String]) -> Void, code: @escaping @Sendable (String) -> Void) {
            self.ready = ready
            self.code = code
        }
    }

    /// Runs one pairing. When it succeeds the record is imported, as a pairing file would be,
    /// and `paired` is called with the device's UDID and name.
    func start(paired: @escaping @MainActor (_ udid: String, _ name: String) -> Void) async {
        guard !running else { return }
        state = .waiting
        // Both prompts have to be answered while Apparition is in front, before Settings is.
        await keepAlive.prepare()
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        keepAlive.update(active: true)
        defer {
            keepAlive.update(active: false)
            stopAdvertising()
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.codeNotification])
        }

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("self-pairing.plist")
        try? FileManager.default.removeItem(at: out)
        let callbacks = Callbacks(
            ready: { port, identifier, txt in
                Task { @MainActor in SelfPairing.shared.advertise(port: port, identifier: identifier, txt: txt) }
            },
            code: { code in
                Task { @MainActor in SelfPairing.shared.show(code: code) }
            })
        let box = Unmanaged.passRetained(callbacks)
        defer { box.release() }
        let context = box.toOpaque()
        let name = ProbeModel.hostname
        let reply = await Task.detached {
            AccountModel.call(apparition_self_pair_run(name, name, out.path, { context, port, identifier, txt in
                guard let context, let identifier, let txt else { return }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
                let record = (try? JSONSerialization.jsonObject(with: Data(String(cString: txt).utf8))) as? [String: String] ?? [:]
                callbacks.ready(port, String(cString: identifier), record)
            }, { context, code in
                guard let context, let code else { return }
                Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue().code(String(cString: code))
            }, context))
        }.value

        guard reply["ok"] as? Bool == true else {
            let error = reply["error"] as? String ?? "pairing failed"
            log.error("self-pairing failed: \(LogScrub.text(error), privacy: .public)")
            state = .failed(error)
            return
        }
        do {
            try PairingRecord.importFile(Data(contentsOf: out))
            try? FileManager.default.removeItem(at: out)
        } catch {
            state = .failed("Paired, but the pairing couldn't be saved: \(error)")
            return
        }
        let deviceName = reply["name"] as? String ?? "this device"
        log.info("self-paired")
        state = .paired(deviceName)
        paired(reply["udid"] as? String ?? "", deviceName)
    }

    func cancel() {
        guard running else { return }
        apparition_self_pair_cancel()
    }

    // MARK: Bonjour and the code

    /// Publishes the pairable host where Settings looks for it. NetService, not the core's own
    /// mDNS: an app needs Apple's multicast entitlement to send mDNS itself.
    private func advertise(port: UInt16, identifier: String, txt: [String: String]) {
        stopAdvertising()
        let service = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.", name: identifier, port: Int32(port))
        service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
        service.publish()
        self.service = service
        log.info("advertising the pairable host on port \(port, privacy: .public)")
    }

    private func stopAdvertising() {
        service?.stop()
        service = nil
    }

    private func show(code: String) {
        state = .code(code)
        // Settings is in front when the code is asked for: a notification shows it there.
        let content = UNMutableNotificationContent()
        content.title = "Apparition pairing code: \(code)"
        content.body = "Type it in Settings to pair this \(ThisDevice.noun) with Apparition."
        content.sound = .default
        let request = UNNotificationRequest(identifier: Self.codeNotification, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { log.error("can't show the pairing code notification: \(error.localizedDescription, privacy: .public)") }
        }
    }
}
#endif
