import CryptoKit
import DebugTrace
import Foundation
import Security

private let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "Apparition", category: "Pairing")

/// Apparition's RemotePairing record with the device it runs on
/// (Documents/apparition_rp_pairing.plist), and a copy of it in the Keychain.
///
/// On iPhone and iPad the record comes from Setup's own pairing (iOS 27 and later, from
/// Settings > Developer Mode), a pairing file imported from another tool, or a computer:
/// `apparition pair --usb` makes it and installing Apparition (or `apparition pairing
/// hand-off`) puts it in Documents. Below iOS 27 a device can't pair with itself, so a lockdown
/// pair record (iLoader, StikDebug, SideInstaller) is taken too, in its own file
/// (Documents/apparition_lockdown_pairing.plist): through LocalDevVPN it works up to iOS 26.3,
/// and a RemotePairing record is preferred whenever there is one. Deleting
/// Apparition, or reinstalling it some other way, empties Documents and nothing brings it back.
/// The Keychain keeps an app's items across that (for a copy signed by the same team), so a
/// copy there restores the file at launch. The copy is this-device-only and never syncs to
/// iCloud. tvOS has StateVault, which already keeps the record in the Keychain with the rest.
///
/// The record holds the private key the device trusts: it is never logged, nor is anything
/// read from it.
enum PairingRecord {
    /// What stops Apparition reaching its device.
    enum Problem: String, Codable, Sendable {
        /// No record: never paired, or the file went with a reinstall.
        case missing
        /// The device turned the record down at pair-verify: it no longer trusts it.
        case rejected
    }

    static var url: URL { AppFolders.documents.appendingPathComponent("apparition_rp_pairing.plist") }

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A lockdown pair record, used when there's no RemotePairing record.
    static var lockdownURL: URL { AppFolders.documents.appendingPathComponent("apparition_lockdown_pairing.plist") }

    static var lockdownExists: Bool { FileManager.default.fileExists(atPath: lockdownURL.path) }

    /// Whether there's a record of either kind to reach the device with.
    static var usable: Bool { exists || lockdownExists }

    /// The lockdown record, when it's the one to use: there's no RemotePairing record.
    static func lockdownRecordInUse() -> Data? {
        guard !exists else { return nil }
        return try? Data(contentsOf: lockdownURL)
    }

    private static let service = "com.illixion.apparition.pairing"
    private static let account = "apparition_rp_pairing.plist"
    private static let lockdownAccount = "apparition_lockdown_pairing.plist"
    /// The fingerprint of the record the device last turned down.
    private static let rejectedKey = "rejectedPairing"

    /// Whether the Keychain copy is kept here (StateVault does it on tvOS).
    private static var keepsCopy: Bool { !StateVault.isActive }

    /// Brings the file back from the Keychain when it's missing, or puts the file's current
    /// contents in the Keychain. Run at launch and whenever the app comes to the front (a
    /// computer may have handed a new record over meanwhile). Returns the problem, if any.
    @discardableResult
    static func sync() -> Problem? {
        pickUpDropped()
        // An existing file that can't be read (data protection, while locked) isn't missing:
        // it's left alone.
        if keepsCopy {
            keepCopy(of: lockdownURL, account: lockdownAccount)
            if exists {
                if let data = try? Data(contentsOf: url), storedCopy(account: account) != data {
                    let status = store(data, account: account)
                    if status == errSecSuccess {
                        log.info("pairing copied to the keychain")
                    } else {
                        log.error("pairing keychain copy failed: \(status, privacy: .public)")
                    }
                }
            } else if let data = storedCopy(account: account) {
                do {
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    log.info("pairing restored from the keychain")
                } catch {
                    log.error("pairing restore failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                }
            }
        }
        return problem()
    }

    /// What's wrong with the pairing on disk now, or nil when there's a record the device
    /// hasn't turned down.
    static func problem() -> Problem? {
        guard exists else { return lockdownExists ? nil : .missing }
        guard let rejected = UserDefaults.standard.string(forKey: rejectedKey),
              let data = try? Data(contentsOf: url) else { return nil }
        return fingerprint(data) == rejected ? .rejected : nil
    }

    /// Remembers that the device turned down the record on disk now. A different record (a new
    /// hand-over, pairing again) clears it, as does any connection that gets through.
    static func markRejected() {
        guard let data = try? Data(contentsOf: url) else { return }
        UserDefaults.standard.set(fingerprint(data), forKey: rejectedKey)
    }

    static func clearRejected() {
        UserDefaults.standard.removeObject(forKey: rejectedKey)
    }

    /// Deletes the file and the Keychain copy.
    static func delete() {
        try? FileManager.default.removeItem(at: url)
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
        clearRejected()
        // tvOS: drop the vault's copy now rather than when the app next leaves the front.
        StateVault.sync()
    }

    /// A short digest that tells records apart without keeping anything of their keys.
    private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The lockdown record's Keychain copy, kept and restored as the RemotePairing one is.
    private static func keepCopy(of file: URL, account: String) {
        if let data = try? Data(contentsOf: file) {
            if storedCopy(account: account) != data { _ = store(data, account: account) }
        } else if !FileManager.default.fileExists(atPath: file.path), let data = storedCopy(account: account) {
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func storedCopy(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status != errSecSuccess && status != errSecItemNotFound {
            log.error("pairing keychain read failed: \(status, privacy: .public)")
        }
        return result as? Data
    }

    private static func store(_ data: Data, account: String) -> OSStatus {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        var item = match
        // Readable after the first unlock since boot, so a background refresh can restore it;
        // never leaves this device (no iCloud Keychain, not in backups to another device).
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        item[kSecValueData as String] = data
        return SecItemAdd(item as CFDictionary, nil)
    }

    // MARK: What to tell people

    /// How to get a pairing on this platform, as a sentence or two.
    static var howToPair: String {
        #if os(visionOS)
        "Pair in Setup > Pair This Headset, with Settings > General > Remote Devices open beside Apparition."
        #elseif os(tvOS)
        "Open Settings > Remotes and Devices > Remote App and Devices on this Apple TV, run apparition pair on a computer on the same network (the Apple TV shows a code twice), then apparition pairing hand-off."
        #else
        "On iOS 27 or later, pair in Setup > Pairing with Settings > Privacy & Security > Developer Mode. Otherwise import a pairing file in Setup > Pairing: one from SideInstaller, StikDebug, iLoader or idevice_pair works, or the one the Apparition desktop app makes."
        #endif
    }

    static func message(_ problem: Problem) -> String {
        switch problem {
        case .missing:
            "Apparition isn't paired with this \(ThisDevice.noun), so it can't reach it to install apps or enable JIT. \(howToPair)"
        case .rejected:
            "This \(ThisDevice.noun) no longer trusts Apparition's pairing, so Apparition can't reach it. Pair again: \(howToPair)"
        }
    }

    /// The problem an action's outcome ("error: …") reports, if it was one of these.
    static func problem(in outcome: String) -> Problem? {
        [Problem.missing, .rejected].first { outcome == "error: \(message($0))" }
    }
}

// MARK: Importing

extension PairingRecord {
    /// What an imported file held.
    struct Imported: OptionSet, Sendable {
        let rawValue: Int
        static let remotePairing = Imported(rawValue: 1)
        static let lockdown = Imported(rawValue: 2)

        var description: String {
            switch self {
            case [.remotePairing, .lockdown]: "a RemotePairing record and a lockdown pair record"
            case .remotePairing: "a RemotePairing record"
            default: "a lockdown pair record"
            }
        }
    }

    struct NotAPairingFile: Error, CustomStringConvertible {
        var description: String { "That file isn't a pairing file Apparition can use: neither a RemotePairing record nor a lockdown pair record." }
    }

    /// Takes a pairing file from another tool. SideInstaller's merged file holds both kinds, so
    /// each is tried on its own. A new record replaces the old one of its kind, and clears a
    /// refusal remembered for the old one.
    @discardableResult
    static func importFile(_ data: Data) throws -> Imported {
        var found: Imported = []
        if (try? IDevice.PairingFile.load(data)) != nil {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            found.insert(.remotePairing)
        }
        let checked = data.withUnsafeBytes { bytes in
            AccountModel.call(apparition_lockdown_record_check(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
        if checked["ok"] as? Bool == true {
            try data.write(to: lockdownURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            found.insert(.lockdown)
        }
        guard !found.isEmpty else { throw NotAPairingFile() }
        clearRejected()
        log.info("pairing imported: \(found.description, privacy: .public)")
        // No sync() here: it calls pickUpDropped, which imports through this.
        return found
    }

    /// Where other tools put a pairing file in an app's container (SideInstaller and iLoader
    /// write the StikDebug and SideStore names; siboot writes Application Support), or where a
    /// person drops one in Files > Apparition.
    private static var dropped: [URL] {
        let documents = AppFolders.documents
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let named = ["pairingFile.plist", "rp_pairing_file.plist", "combined_pairing_file.plist",
                     "ALTPairingFile.mobiledevicepairing"].map { documents.appendingPathComponent($0) }
        let anyPairing = ((try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "mobiledevicepairing" }
        return named + anyPairing + [support.appendingPathComponent("rp_pairing_file.plist")]
    }

    /// Imports a pairing file another tool left in the container, then removes it, so it's taken
    /// once and the copy in Documents doesn't linger.
    static func pickUpDropped() {
        for file in dropped where FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file) else { continue }
            do {
                try importFile(data)
                try? FileManager.default.removeItem(at: file)
            } catch {
                log.error("a dropped file isn't a pairing file: \(file.lastPathComponent, privacy: .public)")
            }
        }
    }

    /// Whether a file opened in or shared to Apparition is probably a pairing file, by its name.
    static func looksLikePairingFile(_ url: URL) -> Bool {
        ["plist", "mobiledevicepairing"].contains(url.pathExtension.lowercased())
    }
}

/// The device turned down Apparition's pairing at pair-verify (apparition_tunnel_create's
/// "pairingRejected").
struct PairingRejected: Error, CustomStringConvertible {
    var description: String { PairingRecord.message(.rejected) }
}

/// An action that needs the pairing ran without one.
struct PairingMissing: Error, CustomStringConvertible {
    var description: String { PairingRecord.message(.missing) }
}
