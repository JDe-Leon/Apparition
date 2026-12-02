import Foundation

/// Official releases of Apparition, from apparition.illixion.com. The core fetches and checks
/// them (core/src/release.rs): only a release whose SHA256SUMS is signed by a pinned release
/// key, and an IPA matching it, ever comes back. The app is then re-signed like a refresh.
enum SelfUpdate {
    struct Latest: Codable, Sendable, Equatable {
        let version: String
        let build: Int?
        let date: String?
        let notes: String?
        let signer: String
        /// Size in bytes of this platform's app, nil when the release has none for it.
        let appSize: Int?
    }

    struct Downloaded: Sendable {
        let version: String
        let appURL: URL
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    #if os(visionOS)
    static let platform = "visionos"
    #elseif os(tvOS)
    static let platform = "tvos"
    #else
    static let platform = "ios"
    #endif

    /// The version this copy says it is.
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// The version for the card: with the group build's commit, which tells group builds apart.
    static var displayVersion: String {
        groupCommit.map { "\(currentVersion) (group \($0))" } ?? currentVersion
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        candidate.compare(current, options: .numeric) == .orderedDescending
    }

    // MARK: Test overrides

    /// A development build can be pointed at another site, with other keys, to try an update
    /// without signing one with the release keys. An official build (APPARITION_RELEASE, set by
    /// scripts/package-release.sh) always uses the official site and keys.
    static let siteKey = "releaseSiteOverride"
    static let signersKey = "releaseSignersOverride"
    #if !APPARITION_RELEASE
    static var site: String? { UserDefaults.standard.string(forKey: siteKey) }
    static var signers: String? { UserDefaults.standard.string(forKey: signersKey) }
    #else
    static var site: String? { nil }
    static var signers: String? { nil }
    #endif

    // MARK: Calls

    /// Where the group's builds are published. This copy never updates from the official release
    /// site: its update would replace the group's changes (built-in anisette server, pairing on
    /// the device, the disk image mounted without asking) with upstream Apparition.
    static let groupReleases = "https://github.com/JDe-Leon/Apparition/releases/tag/group-latest"

    static var groupBuildNote: String {
        "This is the group's build of Apparition, so it updates from \(groupReleases), not apparition.illixion.com: use Check for Update on Apparition's card."
    }

    /// The group build this copy is: the commit CI stamps into Info.plist, nil for a build made
    /// some other way (which then takes any group build as an update).
    static var groupCommit: String? {
        Bundle.main.infoDictionary?["ApparitionGroupCommit"] as? String
    }

    /// The group release's API record and its IPA's download link.
    static let groupReleaseAPI = URL(string: "https://api.github.com/repos/JDe-Leon/Apparition/releases/tags/group-latest")!
    static let groupIPA = URL(string: "https://github.com/JDe-Leon/Apparition/releases/download/group-latest/Apparition-Group.ipa")!

    /// Whether `latest` is something to install over this copy. A group build's version is its
    /// commit, so any other commit counts: the release only ever moves forward.
    static func isUpdate(_ latest: String) -> Bool {
        if latest.hasPrefix(groupVersionPrefix) { return latest != groupVersion(groupCommit) }
        return isNewer(latest, than: currentVersion)
    }

    static let groupVersionPrefix = "group build "
    static func groupVersion(_ commit: String?) -> String { groupVersionPrefix + (commit ?? "?") }

    /// group-latest on GitHub: its commit, from the release's "Built from <commit> on <date>".
    static func latest() async throws -> Latest {
        var request = URLRequest(url: groupReleaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "GitHub didn't return the group release (\((response as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        let body = release["body"] as? String ?? ""
        let words = body.split(separator: " ")
        guard let at = words.firstIndex(of: "from"), at + 1 < words.count else {
            throw Failure(description: "the group release doesn't say which commit it was built from")
        }
        let commit = String(words[at + 1])
        let assets = release["assets"] as? [[String: Any]] ?? []
        let size = assets.first { $0["name"] as? String == "Apparition-Group.ipa" }?["size"] as? Int
        return Latest(version: groupVersion(commit), build: nil, date: release["published_at"] as? String,
                      notes: nil, signer: "github.com/JDe-Leon/Apparition", appSize: size)
    }

    static func officialLatest() async throws -> Latest {
        let (site, signers) = (Self.site, Self.signers)
        let reply = await Task.detached {
            AccountModel.call(apparition_release_latest(site, signers, platform))
        }.value
        guard reply["ok"] as? Bool == true, let version = reply["version"] as? String,
              let signer = reply["signer"] as? String
        else { throw Failure(description: reply["error"] as? String ?? "no reply") }
        return Latest(version: version, build: reply["build"] as? Int, date: reply["date"] as? String,
                      notes: reply["notes"] as? String, signer: signer,
                      appSize: (reply["asset"] as? [String: Any])?["size"] as? Int)
    }

    /// Downloads, verifies and unpacks the latest release's app, then checks that the bundle
    /// is the release it claims to be.
    static func download() async throws -> Downloaded {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("self-update")
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (file, response) = try await URLSession.shared.download(from: groupIPA)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(description: "the group IPA didn't download (\((response as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        let ipa = dir.appendingPathComponent("Apparition-Group.ipa")
        try FileManager.default.moveItem(at: file, to: ipa)
        return try unpack(ipa, into: dir.appendingPathComponent("unpacked"))
    }

    /// Unpacks a group IPA and checks it's Apparition: its version is the commit stamped in it.
    static func unpack(_ ipa: URL, into dir: URL) throws -> Downloaded {
        let reply = AccountModel.call(apparition_unpack_app(ipa.path, dir.path))
        guard reply["ok"] as? Bool == true, let appPath = reply["appPath"] as? String else {
            throw Failure(description: reply["error"] as? String ?? "couldn't unpack the IPA")
        }
        let app = URL(fileURLWithPath: appPath)
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")) as? [String: Any]
        let id = info?["CFBundleIdentifier"] as? String
        guard id == originalBundleId else {
            throw Failure(description: "that IPA is \(id ?? "?"), not Apparition (\(originalBundleId))")
        }
        return Downloaded(version: groupVersion(info?["ApparitionGroupCommit"] as? String), appURL: app)
    }

    /// The bundle ID Apparition is built with, before a signer appends a team ID.
    static let originalBundleId = "com.illixion.apparition"

    static func officialDownload() async throws -> Downloaded {
        let (site, signers) = (Self.site, Self.signers)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("self-update")
        let reply = await Task.detached {
            AccountModel.call(apparition_release_download_app(site, signers, platform, dir.path))
        }.value
        guard reply["ok"] as? Bool == true, let version = reply["version"] as? String,
              let appPath = reply["appPath"] as? String
        else { throw Failure(description: reply["error"] as? String ?? "no reply") }
        let app = URL(fileURLWithPath: appPath)
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")) as? [String: Any]
        guard info?["CFBundleShortVersionString"] as? String == version else {
            throw Failure(description: "the downloaded app says it's version \(info?["CFBundleShortVersionString"] as? String ?? "?"), not \(version)")
        }
        return Downloaded(version: version, appURL: app)
    }

    static func cleanUp() {
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("self-update"))
    }
}
