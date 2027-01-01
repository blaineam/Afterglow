// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// One recording as the list shows it.
public struct RecordingSummary: Equatable, Sendable, Identifiable {
    public var id: String
    public var bytes: Int64
    public var durationSeconds: Double
    public var imagesIncluded: Bool
    public var createdAt: Double
    public var sentAt: Double?
    /// The recording is being written right now: it cannot be sent or deleted until it ends.
    public var isRecording = false
    /// The app ended before the recording was closed (killed, crashed): the numbers were counted
    /// from what reached the disk.
    public var incomplete = false

    public init(id: String, bytes: Int64, durationSeconds: Double, imagesIncluded: Bool, createdAt: Double, sentAt: Double? = nil,
                isRecording: Bool = false, incomplete: Bool = false) {
        self.id = id
        self.bytes = bytes
        self.durationSeconds = durationSeconds
        self.imagesIncluded = imagesIncluded
        self.createdAt = createdAt
        self.sentAt = sentAt
        self.isRecording = isRecording
        self.incomplete = incomplete
    }
}

/// The folder of tracker recordings on the phone (the app gives it Application Support, so it is
/// not in Files, and marks it excluded from backups): listing, deleting, expiry, the folder cap,
/// and building the one archive a person shares. Foundation only, with the clock passed in, so it
/// runs on the host. No networking exists here or anywhere near it.
public final class TrackerRecordingStore: @unchecked Sendable {
    public let root: URL
    private let fm: FileManager
    private let availableBytes: (@Sendable () -> Int64?)?
    private let lock = NSLock()
    private var active: String?
    private var recovered: [String: (traceBytes: Int64, meta: RecordingMeta)] = [:]

    public enum StoreError: Error, Equatable, LocalizedError {
        case notEnoughSpace
        public var errorDescription: String? { "not enough free space for a recording" }
    }

    /// The recording being written, if any. It is hidden from deleting and trimming, and listed
    /// as `isRecording`.
    public var activeID: String? { lock.lock(); defer { lock.unlock() }; return active }
    public func setActive(_ id: String?) { lock.lock(); active = id; lock.unlock() }

    /// Free bytes on the volume that holds `url` for what the app itself wants to store, nil if unknown.
    public static func systemAvailableBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// `availableBytes` says how much room the phone has (tests give their own; the app asks the system).
    public init(root: URL, fileManager: FileManager = .default, availableBytes: (@Sendable () -> Int64?)? = nil) {
        self.root = root
        fm = fileManager
        self.availableBytes = availableBytes
    }

    /// Ids are folder names and nothing else: no path can be smuggled in through one.
    public static func isValid(id: String) -> Bool {
        id.range(of: #"^rec-[0-9]{8}-[0-9]{6}(-[0-9]{1,3})?$"#, options: .regularExpression) != nil
    }

    public func folder(for id: String) -> URL? {
        Self.isValid(id: id) ? root.appendingPathComponent(id, isDirectory: true) : nil
    }

    // MARK: Starting one

    /// Makes room (deleting expired recordings, then the oldest until the folder with one more
    /// recording stays under the cap) and creates the new recording's folder. Returns its id.
    public func create(now: Date, imagesIncluded: Bool, deviceModel: String, osVersion: String, appVersion: String, camera: String? = nil) throws -> (meta: RecordingMeta, folder: URL) {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        Self.excludeFromBackup(root)
        Self.protect(root)
        _ = purgeExpired(now: now)
        _ = trim(keepUnder: TrackerRecordingRules.maxFolderBytes - TrackerRecordingRules.maxSessionBytes)
        // Never start without room for a whole recording and a margin: it must not fill the phone.
        guard TrackerRecordingRules.hasRoom(availableBytes: (availableBytes ?? { Self.systemAvailableBytes(at: self.root) })()) else {
            throw StoreError.notEnoughSpace
        }
        let stamp = Self.stamp(now)
        var id = TrackerRecordingRules.folderPrefix + stamp
        var n = 1
        while fm.fileExists(atPath: root.appendingPathComponent(id).path) { id = "\(TrackerRecordingRules.folderPrefix)\(stamp)-\(n)"; n += 1 }
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let meta = RecordingMeta(id: id, createdAt: now.timeIntervalSince1970, imagesIncluded: imagesIncluded,
                                 deviceModel: deviceModel, osVersion: osVersion, appVersion: appVersion, camera: camera)
        Self.protect(folder)
        try write(meta)
        setActive(id)
        return (meta, folder)
    }

    /// UTC, so the id does not depend on the phone's time zone.
    static func stamp(_ date: Date) -> String {
        let s = Int(date.timeIntervalSince1970.rounded(.down))
        let days = s >= 0 ? s / 86_400 : (s - 86_399) / 86_400
        let secs = s - days * 86_400
        let day = RecordingManifest.day(Double(days) * 86_400).replacingOccurrences(of: "-", with: "")
        return String(format: "%@-%02d%02d%02d", day, secs / 3600, secs / 60 % 60, secs % 60)
    }

    // MARK: Meta

    public func write(_ meta: RecordingMeta) throws {
        guard let f = folder(for: meta.id) else { return }
        try JSONEncoder().encode(meta).write(to: f.appendingPathComponent(TrackerRecordingWriter.metaName))
    }

    public func meta(for id: String) -> RecordingMeta? {
        guard let f = folder(for: id), let data = try? Data(contentsOf: f.appendingPathComponent(TrackerRecordingWriter.metaName)) else { return nil }
        return try? JSONDecoder().decode(RecordingMeta.self, from: data)
    }

    // MARK: Listing and deleting

    /// Newest first. A folder with no readable meta (the app was killed at the wrong moment) is
    /// listed from its name and size, so it can still be deleted and still expires.
    public func list() -> [RecordingSummary] {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        let running = activeID
        return names.filter(Self.isValid(id:)).sorted(by: >).map { id in
            let raw = meta(for: id)
            let isRunning = id == running
            let m = raw.map { isRunning ? $0 : completed($0) }
            return RecordingSummary(id: id, bytes: size(of: root.appendingPathComponent(id)), durationSeconds: m?.durationSeconds ?? 0,
                                    imagesIncluded: m?.imagesIncluded ?? fm.fileExists(atPath: root.appendingPathComponent(id).appendingPathComponent(TrackerRecordingWriter.imagesName).path),
                                    createdAt: m?.createdAt ?? Self.created(fromId: id), sentAt: m?.sentAt, isRecording: isRunning,
                                    incomplete: !isRunning && (m == nil || m?.stoppedBecause == TrackerRecordingRules.StopReason.interrupted.rawValue))
        }
    }

    static func created(fromId id: String) -> Double {
        // rec-yyyyMMdd-HHmmss[-n], UTC.
        let parts = id.split(separator: "-")
        guard parts.count >= 3, parts[1].count == 8, parts[2].count == 6, let ymd = Int(parts[1]), let hms = Int(parts[2]) else { return 0 }
        let y = ymd / 10_000, m = ymd / 100 % 100, d = ymd % 100
        // Days from civil (Hinnant).
        let yy = m <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Double(days * 86_400 + hms / 10_000 * 3600 + hms / 100 % 100 * 60 + hms % 100)
    }

    /// A recording the app never closed (its meta still says "interrupted"): the counts the
    /// writer would have saved, taken from the files that did reach the disk. Cached by the size of
    /// the trace so the list does not re-read it every time.
    func completed(_ meta: RecordingMeta) -> RecordingMeta {
        guard meta.stoppedBecause == TrackerRecordingRules.StopReason.interrupted.rawValue, meta.id != activeID,
              let f = folder(for: meta.id) else { return meta }
        let trace = f.appendingPathComponent(TrackerRecordingWriter.traceName)
        let traceBytes = Int64(fileSize(trace))
        lock.lock()
        if let hit = recovered[meta.id], hit.traceBytes == traceBytes { lock.unlock(); return hit.meta }
        lock.unlock()
        var m = meta
        var firstT: Int64?, lastT: Int64 = 0
        if let data = try? Data(contentsOf: trace, options: .mappedIfSafe) {
            for line in data.split(separator: 0x0A) {
                let text = String(decoding: line.prefix(40), as: UTF8.self)
                if text.hasPrefix("{\"type\":\"imu\"") { m.imuSamples += 1 }
                else if text.hasPrefix("{\"type\":\"frame\""), let t = Self.stamp(in: text) {
                    m.frames += 1
                    if firstT == nil { firstT = t }
                    lastT = t
                }
            }
        }
        m.durationSeconds = firstT.map { Double(lastT - $0) * 1e-9 } ?? 0
        m.imageCount = m.imagesIncluded ? imageFiles(in: f).count : 0
        lock.lock(); recovered[meta.id] = (traceBytes, m); lock.unlock()
        return m
    }

    /// The number after `"t":` in a trace line's first characters.
    private static func stamp(in text: String) -> Int64? {
        guard let r = text.range(of: "\"t\":") else { return nil }
        return Int64(text[r.upperBound...].prefix { $0.isNumber || $0 == "-" })
    }

    @discardableResult
    public func delete(id: String) -> Bool {
        guard id != activeID, let f = folder(for: id), fm.fileExists(atPath: f.path) else { return false }
        return (try? fm.removeItem(at: f)) != nil
    }

    /// Deletes every recording. Returns how many went.
    @discardableResult
    public func deleteAll() -> Int { list().filter { !$0.isRecording && delete(id: $0.id) }.count }

    /// Deletes what has expired (see `TrackerRecordingRules.expiry`). Returns the ids.
    @discardableResult
    public func purgeExpired(now: Date) -> [String] {
        list().filter { TrackerRecordingRules.isExpired(createdAt: $0.createdAt, sentAt: $0.sentAt, now: now.timeIntervalSince1970) && delete(id: $0.id) }.map(\.id)
    }

    /// Deletes the oldest recordings until the folder holds at most `limit` bytes.
    @discardableResult
    public func trim(keepUnder limit: Int64) -> [String] {
        let oldestFirst = list().reversed().filter { !$0.isRecording }.map { (id: $0.id, bytes: $0.bytes) }
        return TrackerRecordingRules.planTrim(entries: oldestFirst, keepUnder: limit).filter { delete(id: $0) }
    }

    /// Records that the person shared it (the share sheet reported completion).
    public func markShared(id: String, now: Date) {
        guard var m = meta(for: id) else { return }
        m.sentAt = now.timeIntervalSince1970
        try? write(m)
    }

    // MARK: Archive

    /// The manifest for a recording, with its real file list and sizes.
    public func manifest(for id: String, note: String?) throws -> RecordingManifest {
        guard id != activeID else { throw StoredZip.Failure(message: "the recording is still running") }
        guard let f = folder(for: id), let raw = meta(for: id) else { throw StoredZip.Failure(message: "no such recording") }
        let m = completed(raw)
        var files: [RecordingManifest.File] = []
        func add(_ name: String, _ what: String) {
            if let n = (try? fm.attributesOfItem(atPath: f.appendingPathComponent(name).path)[.size] as? NSNumber)?.intValue {
                files.append(.init(name: name, bytes: n, what: what))
            }
        }
        add(TrackerRecordingWriter.traceName, "Motion sensor samples and frame times (afterglow-trace/1).")
        add(TrackerRecordingWriter.healthName, "The tracker's health and feature-track counts per frame.")
        var size: (width: Int, height: Int)?
        if m.imagesIncluded, let first = imageFiles(in: f).first {
            files.append(.init(name: "\(TrackerRecordingWriter.imagesName)/ (\(imageFiles(in: f).count) files)", bytes: imageFiles(in: f).reduce(0) { $0 + fileSize($1) },
                               what: "Grayscale camera images, one PGM per frame."))
            if let d = try? Data(contentsOf: first), let pgm = LumaExport.readPGM(d) { size = (pgm.width, pgm.height) }
        }
        return RecordingManifest(meta: m, files: files, imageSize: size, note: note)
    }

    /// Builds the zip a person shares into `directory` (a fresh temporary folder the app owns) and
    /// returns its URL. The name ends in a mark made from the recording's own data, so sending one recording again gives the
    /// same name (the person who gets it sees that it is the same one) and it carries nothing personal.
    public func buildArchive(id: String, note: String?, into directory: URL) throws -> URL {
        guard let f = folder(for: id) else { throw StoredZip.Failure(message: "no such recording") }
        let manifest = try manifest(for: id, note: note)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let day = manifest.recordedOn.replacingOccurrences(of: "-", with: "")
        let mark = try Self.contentMark(of: [f.appendingPathComponent(TrackerRecordingWriter.traceName)])
        let url = directory.appendingPathComponent("afterglow-recording-\(day)-\(mark).zip")
        try? fm.removeItem(at: url)
        let top = "afterglow-recording"
        let zip = try StoredZip.Writer(url: url)
        try zip.add(name: "\(top)/manifest.json", data: try manifest.encoded())
        for name in [TrackerRecordingWriter.traceName, TrackerRecordingWriter.healthName] where fm.fileExists(atPath: f.appendingPathComponent(name).path) {
            try zip.add(name: "\(top)/\(name)", file: f.appendingPathComponent(name))
        }
        if manifest.imagesIncluded {
            for image in imageFiles(in: f) { try zip.add(name: "\(top)/\(TrackerRecordingWriter.imagesName)/\(image.lastPathComponent)", file: image) }
        }
        try zip.finish()
        return url
    }

    /// Eight hex digits from the files' bytes: the same recording always has the same ones. Not made from the recording's id,
    /// which holds the time of day and could be guessed back from them.
    static func contentMark(of files: [URL]) throws -> String {
        var crc: UInt32 = 0
        for file in files { crc = StoredZip.crc32(try Data(contentsOf: file, options: .mappedIfSafe), from: crc) }
        return String(format: "%08x", crc)
    }

    /// One grayscale picture from the middle of the recording, for the person to look at before
    /// sending; nil when the recording has no images.
    public func thumbnail(id: String) -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let f = folder(for: id) else { return nil }
        let files = imageFiles(in: f)
        guard !files.isEmpty, let data = try? Data(contentsOf: files[files.count / 2]) else { return nil }
        return LumaExport.readPGM(data)
    }

    // MARK: Helpers

    private func imageFiles(in folder: URL) -> [URL] {
        let dir = folder.appendingPathComponent(TrackerRecordingWriter.imagesName, isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasSuffix(".pgm") }.sorted { (Int64($0.dropLast(4)) ?? 0) < (Int64($1.dropLast(4)) ?? 0) }.map { dir.appendingPathComponent($0) }
    }

    private func fileSize(_ url: URL) -> Int { (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0 }

    private func size(of url: URL) -> Int64 {
        guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in walk { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    /// File protection for what the store writes: readable only while the phone is unlocked, except
    /// that a file already open (the recording being written) keeps working after it locks. New
    /// files inherit the folder's class. Platforms without the attribute ignore it.
    static func protect(_ url: URL) {
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
    }

    public static func excludeFromBackup(_ folder: URL) {
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
