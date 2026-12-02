import DebugTrace
import Foundation

/// Each JIT session's log, as a file in Documents/JIT Logs (On My iPhone > Apparition in the
/// Files app). The core appends every event as it happens, then a last "end:" line with the
/// totals, so a hung session's log can be shared before the app is closed, and a finished one
/// after Apparition is closed.
enum JITLog {
    /// How many logs are kept; older ones are removed when a session starts.
    static let kept = 20

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JIT Logs", isDirectory: true)
    }

    /// Creates a new log for a session serving `bundleId` and returns its path, nil when it
    /// can't be written (the session then runs without one).
    static func start(bundleId: String, name: String, how: String) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            prune()
            let now = Date()
            let stamp = DateFormatter()
            stamp.locale = Locale(identifier: "en_US_POSIX")
            stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let safeName = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
            let file = directory.appendingPathComponent("\(stamp.string(from: now)) \(safeName).log")
            let info = Bundle.main.infoDictionary
            let header = [
                "JIT session: \(how) \(bundleId) (\(name))",
                "started \(DebugTime.iso(now))",
                "Apparition \(SelfUpdate.displayVersion), build \(info?["CFBundleVersion"] as? String ?? "?")",
                "",
            ].joined(separator: "\n") + "\n"
            try Data(header.utf8).write(to: file)
            return file.path
        } catch {
            return nil
        }
    }

    private static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        // Names start with the date, so name order is age order.
        let logs = files.filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in logs.dropLast(kept - 1) {
            try? fm.removeItem(at: old)
        }
    }
}
