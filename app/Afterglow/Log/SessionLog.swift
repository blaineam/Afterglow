import Foundation
import os

/// The app's tagged log lines ([Stereo], [Pose], [Frames], [Thermal] and so on) written to
/// Documents/session.log, replaced at each launch with the previous one kept as
/// session-previous.log, so `Tools/native_build_and_run.sh` can copy it back as the Unity app's
/// scripts do. Lines carry the same shape as Unity's player log on the phone:
/// `HH:mm:ss.fff Log [Tag] message`, so the two logs can be read by the same tools.
final class SessionLog: Sendable {
    static let shared = SessionLog()

    private let handle: FileHandle?
    private let previous: URL
    private let lock = NSLock()
    private let formatter: DateFormatter
    private let console = Logger(subsystem: "com.wemiller.afterglow.native", category: "session")

    private init() {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let path = documents.appendingPathComponent("session.log")
        previous = documents.appendingPathComponent("session-previous.log")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: path, to: previous)
        // Earlier versions wrote a private tab's address down; those lines go as the file is kept.
        if let text = try? String(contentsOf: previous, encoding: .utf8), let clean = PageLogText.withoutPrivatePages(text) {
            try? clean.write(to: previous, atomically: true, encoding: .utf8)
        }
        FileManager.default.createFile(atPath: path.path, contents: nil)
        handle = try? FileHandle(forWritingTo: path)
        log("[Stereo] Session log: \(path.path)")
    }

    func log(_ message: String, level: String = "Log") {
        let line = "\(formatter.string(from: Date())) \(level) \(message)\n"
        console.log("\(message, privacy: .private)")
        lock.lock()
        defer { lock.unlock() }
        if let data = line.data(using: .utf8) {
            try? handle?.write(contentsOf: data)
        }
    }

    /// Empties this launch's log and deletes the one before: Clear history reaches what was written about pages too.
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.truncate(atOffset: 0)
        try? handle?.seek(toOffset: 0)
        try? FileManager.default.removeItem(at: previous)
    }

    func warning(_ message: String) { log(message, level: "Warning") }
    func error(_ message: String) { log(message, level: "Error") }
}

/// What the log may say about a page. The file can be read in the Files app and is in device backups, so a
/// private tab leaves no address, title or error text in it, and a normal tab leaves only the site's name.
enum PageLogText {
    static func site(_ host: String?, isPrivate: Bool) -> String {
        isPrivate ? "a private tab" : host.flatMap { $0.isEmpty ? nil : $0 } ?? "a page with no site"
    }

    /// An error's own words can name the address, so a private tab gets its number only.
    static func failure(_ error: Error, isPrivate: Bool) -> String {
        guard isPrivate else { return error.localizedDescription }
        let error = error as NSError
        return "a private tab, \(error.domain) \(error.code)"
    }

    /// `text` without the lines earlier versions wrote about private tabs, or nil when it has none.
    static func withoutPrivatePages(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        let kept = lines.filter { !($0.contains("[WebXR] Loaded ") && $0.hasSuffix("(private)")) }
        return kept.count == lines.count ? nil : kept.joined(separator: "\n")
    }
}

/// Shorthand used throughout the app.
func log(_ message: String) { SessionLog.shared.log(message) }
