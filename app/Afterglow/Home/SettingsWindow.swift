import AfterglowPlus
import AfterglowPoseSeam
import Metal
import QuartzCore
import SwiftUI

/// The settings as a window of rows: each a name, a value and − and +, plus toggles. Display,
/// tracking (including the own tracker's switch, experimental), hands, browser text, the lock. The toolbar keeps the quick toggles.
/// While the own tracker is on, one more row opens its page: the health pill's switch and the opt-in
/// tracker recording (what it captures, the recordings list with Send and Delete). Pages share the one panel.
@MainActor
final class SettingsWindow {
    let panel: ScenePanel
    let settings: Settings
    var onSetPasscode: (() -> Void)?
    var onRemovePasscode: (() -> Void)?
    var hasPasscode: () -> Bool = { false }
    /// A row that needs Plus was pressed without it.
    var onLocked: ((PlusFeature) -> Void)?
    /// Whether the wearer has a feature; tests answer for themselves.
    var allows: (PlusFeature) -> Bool = { Plus.shared.allows($0) }
    /// Hand-trace recording: its numbers for the rows, and the share sheet.
    var recording: HandRecording?
    /// Shares the traces and says what happened (the share sheet shows on the phone's screen, not in the viewer).
    var onShareTraces: (() -> TraceShareOutcome)?
    /// Sends the newest finished trace to the developer (review sheet, then a mail the person sends) and says what happened.
    var onSendTrace: (() -> TraceShareOutcome)?
    /// Seconds, for the arming timeout and the note; tests give their own.
    var now: () -> Double = { CACurrentMediaTime() }
    /// Delete takes two presses within `confirmWindow`: the first asks, the next does it; any other press, or the time running out, cancels.
    private var confirmingDelete = false
    private var armedAt = 0.0
    static let confirmWindow = 3.0
    /// What the Share row says for a moment after it was pressed (the sheet is on the phone's screen, which the viewer hides).
    private var shareNote: String?
    private var shareNoteAt = 0.0
    /// The same for the row that sends the newest trace.
    private var sendNote: String?
    private var sendNoteAt = 0.0
    static let noteSeconds = 3.0

    /// The panel's size in pixels: the rows below are laid out in these units (they were fractions of 1100 before the recording rows).
    static let pixelWidth: CGFloat = 1400
    static let pixelHeight: CGFloat = 1800
    /// The window's shape, for the renderer to open it with.
    static let aspect = Float(pixelWidth / pixelHeight)

    enum Page { case main, tracker, details, recordings }
    private(set) var page = Page.main
    /// The tracker recordings on the phone, newest first (refreshed off the main thread: sizes
    /// need a walk of the folders).
    var store: TrackerRecordingStore = .app
    private(set) var recordings: [RecordingSummary] = []
    private var recordingsAt = -100.0
    /// Sends a recording (review sheet, then the share sheet) and says whether the sheet is up.
    var onSendRecording: ((String, Bool) -> RecordingSendOutcome)?
    private var confirmingRecording: String?
    private var confirmingAll = false
    private var confirmingImages = false
    private var detailPage = 0
    private var recordingNote: String?
    private var recordingNoteAt = 0.0
    static let visibleRecordings = 4

    init(device: MTLDevice, settings: Settings) {
        self.settings = settings
        panel = ScenePanel(device: device, pixelWidth: Int(Self.pixelWidth), pixelHeight: Int(Self.pixelHeight))
        layout()
    }

    func layout() {
        if page != .main, !settings.ownTracker { page = .main }
        switch page {
        case .main: layoutMain()
        case .tracker: layoutTracker()
        case .details: layoutDetails()
        case .recordings: layoutRecordings()
        }
    }

    private static func y(_ px: CGFloat) -> CGFloat { px / pixelHeight }

    /// Reloads the recordings list (a folder walk: done off the main thread unless `now`).
    /// The archive could not be built: say so on the Send row for a moment.
    func sendFailed() {
        recordingNote = String(localized: "Could not prepare the archive")
        recordingNoteAt = now()
        sendNote = recordingNote
        sendNoteAt = recordingNoteAt
        layout()
    }

    func refreshRecordings(synchronously: Bool = false) {
        recordingsAt = now()
        let store = store
        if synchronously { recordings = store.list(); return }
        Task.detached(priority: .utility) {
            let list = store.list()
            await MainActor.run { [weak self] in
                guard let self, self.recordings != list else { return }
                self.recordings = list
                self.layout()
            }
        }
    }

    private func layoutMain() {
        // Time out a delete that was asked for and not confirmed, and the share note (this runs every frame while the window is open;
        // a window closed meanwhile is covered by the time check in `press`).
        if confirmingDelete, now() - armedAt > Self.confirmWindow { confirmingDelete = false }
        if shareNote != nil, now() - shareNoteAt > Self.noteSeconds { shareNote = nil }
        if sendNote != nil, now() - sendNoteAt > Self.noteSeconds { sendNote = nil }
        var m: [ScenePanel.Button] = []
        let rows: [(String, String, String, String)] = [
            ("renderScale", String(localized: "Render scale"), "\(settings.renderScalePercent)%", "sparkles.tv"),
            ("fps", String(localized: "Frame rate"), String(localized: "\(settings.targetFrameRate) fps"), "speedometer"),
            ("textScale", String(localized: "Browser text"), "\(settings.textScaleLive)%", "textformat.size"),
            ("handHz", String(localized: "Hand images a second"), "\(settings.handHzLive)", "hand.raised"),
            ("prediction", String(localized: "Head prediction"), String(localized: "+\(settings.extraPredictionMs) ms"), "clock"),
            ("smoothing", String(localized: "Head smoothing"), Self.smoothingName(settings.headSmoothing), "water.waves"),
        ]
        // Pixels, as fractions of the panel's height.
        func y(_ px: CGFloat) -> CGFloat { px / Self.pixelHeight }
        var ry: CGFloat = y(44)
        let rowHeight = y(90.2)
        for (id, name, value, icon) in rows {
            m.append(.init(id: "label:\(id)", rect: CGRect(x: 0.03, y: ry, width: 0.6, height: rowHeight), label: name, wide: true, icon: icon, style: .row, value: value, accent: true))
            m.append(.init(id: "minus:\(id)", rect: CGRect(x: 0.66, y: ry, width: 0.14, height: rowHeight), label: "−", icon: "minus", style: .round))
            m.append(.init(id: "plus:\(id)", rect: CGRect(x: 0.83, y: ry, width: 0.14, height: rowHeight), label: "+", icon: "plus", style: .round))
            ry += y(101.2)
        }
        let toggles: [(String, String, Bool)] = [
            ("passthrough", String(localized: "Passthrough"), settings.passthrough),
            ("hands", String(localized: "Show hands"), settings.showHandsLive),
            ("dof", String(localized: "3DoF ultra-wide"), settings.degreesOfFreedom == 3),
            ("surfaces", String(localized: "Surfaces"), settings.surfaces),
            ("occlusion", String(localized: "Occlusion"), settings.occlusion),
            ("depth", String(localized: "3D passthrough"), settings.depthPassthrough),
            ("phone", String(localized: "Phone view"), settings.phoneView),
            ("passcode", String(localized: "Passcode"), hasPasscode()),
            ("trackrec", String(localized: "Record hand traces"), settings.trackRecording),
            // The own visual-inertial tracker instead of ARKit (off by default; experimental).
            ("tracker", String(localized: "Own tracker"), settings.ownTracker),
        ]
        for (i, (id, label, on)) in toggles.enumerated() {
            // While the own tracker is on it is the pose source whatever the DoF setting says: the
            // DoF row says so and does nothing (no accent), rather than look like it works.
            let overridden = id == "dof" && settings.ownTracker
            // A row that is part of Plus says so until the wearer has it (one that is on stays as it is).
            let locked = !on && (id == "tracker" && !allows(.ultraWideTracking) || id == "passcode" && !allows(.passcodeLock))
            let value = overridden ? String(localized: "Own tracker") : on ? String(localized: "On") : locked ? "Plus" : String(localized: "Off")
            m.append(.init(id: "toggle:\(id)", rect: CGRect(x: 0.03 + CGFloat(i % 2) * 0.485, y: y(660 + CGFloat(i / 2) * 104.5), width: 0.465, height: y(96.8)),
                           label: label, wide: true, icon: locked ? "lock.fill" : nil, style: .row, value: value, accent: on && !overridden))
        }
        // What the own tracker's switch means, under it: a line that only shows.
        m.append(.init(id: "caption:tracker", rect: CGRect(x: 0.05, y: y(660 + 5 * 104.5), width: 0.92, height: y(96.8)),
                       label: String(localized: "Own tracker is experimental. Off uses the usual tracking."), style: .label))
        // The recording's files: how many and how big (a row that only shows), then share and delete (Documents/HandTraces, also in Files).
        let saved = recording?.summary ?? "-"
        m.append(.init(id: "traces:info", rect: CGRect(x: 0.03, y: y(660 + 6 * 104.5), width: 0.95, height: y(96.8)),
                       label: String(localized: "Saved traces"), wide: true, style: .row, value: saved))
        m.append(.init(id: "traces:share", rect: CGRect(x: 0.03, y: y(660 + 7 * 104.5), width: 0.465, height: y(96.8)),
                       label: shareNote ?? String(localized: "Share traces"), wide: true, icon: "square.and.arrow.up", style: .row, accent: shareNote != nil))
        m.append(.init(id: "traces:delete", rect: CGRect(x: 0.03 + 0.485, y: y(660 + 7 * 104.5), width: 0.465, height: y(96.8)),
                       label: confirmingDelete ? String(localized: "Tap again to delete") : String(localized: "Delete traces"), wide: true, icon: "trash",
                       style: .row, accent: confirmingDelete))
        if DeveloperContact.resolved() != nil {
            m.append(.init(id: "traces:dev", rect: CGRect(x: 0.03, y: y(660 + 8 * 104.5), width: 0.95, height: y(96.8)),
                           label: sendNote ?? String(localized: "Send hand trace to developer"), wide: true, icon: "envelope", style: .row, accent: sendNote != nil))
        }
        // The own tracker's page (its status pill and the opt-in recording), only while it is on.
        if settings.ownTracker {
            m.append(.init(id: "nav:tracker", rect: CGRect(x: 0.03, y: y(660 + 9 * 104.5), width: 0.95, height: y(96.8)),
                           label: String(localized: "Own tracker options"), wide: true, icon: "scope", style: .row, value: "›"))
        }
        panel.set(buttons: m, version: "settings|\(rows.map { $0.2 }.joined())|\(toggles.map { "\($0.2)" }.joined())|\(settings.ownTracker)|\(allows(.ultraWideTracking))\(allows(.passcodeLock))|\(saved)|\(confirmingDelete)|\(shareNote ?? "")|\(sendNote ?? "")")
    }

    // MARK: Own tracker page

    private func backRow(to title: String, id: String) -> ScenePanel.Button {
        .init(id: id, rect: CGRect(x: 0.03, y: Self.y(44), width: 0.95, height: Self.y(96.8)), label: title, wide: true, icon: "chevron.left", style: .row)
    }

    /// Notes are set at 60 panel pixels and never shrink: each gets the lines its text needs in this
    /// language (PanelTextFit), and the page flows down by that much. Tools/check_settings_text_fit.py
    /// runs the same arithmetic over every language of the catalog.
    static let noteFontPixels = 60.0
    static let noteWidthPixels = 1240.0

    /// A note placed at `top`; returns it and the pixels it took (with a gap below).
    private func note(_ id: String, _ text: String, y top: CGFloat, accent: Bool = false) -> (button: ScenePanel.Button, height: CGFloat) {
        let lines = PanelTextFit.lines(for: text, fontPixels: Self.noteFontPixels, widthPixels: Self.noteWidthPixels)
        let height = CGFloat(PanelTextFit.height(lines: lines, fontPixels: Self.noteFontPixels))
        let button = ScenePanel.Button(id: id, rect: CGRect(x: 0.05, y: Self.y(top), width: 0.9, height: Self.y(height)), label: text, style: .label, accent: accent,
                                       lines: lines, fontPoints: CGFloat(Self.noteFontPixels))
        return (button, height + 10)
    }

    private func layoutTracker() {
        var m: [ScenePanel.Button] = [backRow(to: String(localized: "Settings"), id: "nav:main")]
        func row(_ id: String, _ label: String, _ value: String, top: CGFloat, icon: String? = nil, accent: Bool = false) -> ScenePanel.Button {
            .init(id: id, rect: CGRect(x: 0.03, y: Self.y(top), width: 0.95, height: Self.y(96.8)), label: label, wide: true, icon: icon, style: .row, value: value, accent: accent)
        }
        func onOff(_ on: Bool) -> String { on ? String(localized: "On") : String(localized: "Off") }
        if confirmingImages, now() - armedAt > Self.confirmWindow { confirmingImages = false }
        let recording = settings.recordTrackerSession
        var top: CGFloat = 156
        func addNote(_ id: String, _ text: String, accent: Bool = false) {
            let n = note(id, text, y: top, accent: accent)
            m.append(n.button)
            top += n.height
        }
        // 1. The status pill (a debugging aid, hidden unless this is on).
        m.append(row("toggle:status", String(localized: "Show tracker status"), onOff(settings.showTrackerStatus), top: top, accent: settings.showTrackerStatus))
        top += 104
        addNote("note:status", String(localized: "A debug aid: a light and a word for the tracker's health."))
        top += 12
        // 2. The recording (on starts one, off stops it; never saved, off at every launch). What it
        // does is said directly above the switch, so it is read before the first recording.
        addNote("note:record", String(localized: "Saves motion data, tracker health and phone model, on this phone only. Nothing is sent unless you send it."))
        m.append(row("toggle:record", String(localized: "Record head tracking"), onOff(recording), top: top, icon: "record.circle", accent: recording))
        top += 104
        if !recording, let reason = settings.recordingStopReason.flatMap(TrackerRecordingRules.StopReason.init(rawValue:)) {
            addNote("note:stopped", Self.stopNote(reason))
        }
        top += 12
        // 3. The separate, second opt-in: images (asks twice, every time).
        let imagesAsk = confirmingImages && !recording
        m.append(row("toggle:images", imagesAsk ? String(localized: "Tap again to confirm") : String(localized: "Include camera images"), onOff(settings.recordTrackerImages),
                     top: top, icon: "camera", accent: settings.recordTrackerImages || imagesAsk))
        top += 104
        addNote("note:images", recording ? String(localized: "Images can only be changed before a recording starts.")
                                          : String(localized: "Grayscale and small, but they can show your room and people. Off by default."))
        top += 12
        m.append(row("nav:details", String(localized: "What is recorded"), "›", top: top, icon: "info.circle"))
        top += 108
        let count = recordings.count
        m.append(row("nav:recordings", String(localized: "Recordings"), count == 0 ? "-" : "\(count) · \(Self.megabytes(recordings.reduce(0) { $0 + $1.bytes }))", top: top, icon: "tray.full"))
        if now() - recordingsAt > 5 { refreshRecordings() }
        panel.set(buttons: m, version: "tracker|\(settings.showTrackerStatus)|\(recording)|\(settings.recordTrackerImages)|\(imagesAsk)|\(settings.recordingStopReason ?? "")|\(recordings.map { "\($0.id)\($0.bytes)" }.joined())")
    }

    static func stopNote(_ reason: TrackerRecordingRules.StopReason) -> String {
        switch reason {
        case .sizeCap: return String(localized: "The recording reached its size limit and stopped.")
        case .timeCap: return String(localized: "The recording reached its time limit and stopped.")
        case .appStopped, .interrupted, .user: return String(localized: "The recording stopped because the camera stopped.")
        case .failed: return String(localized: "The recording stopped: not enough free space, or a write failed.")
        }
    }

    /// The "What is recorded" text, in the order it is read.
    static func detailTexts() -> [String] {
        let minutes = Int(TrackerRecordingRules.maxSecondsWithoutImages / 60), imageMinutes = Int(TrackerRecordingRules.maxSecondsWithImages / 60)
        return [
            RecordingReviewController.headOnly,
            String(localized: "Records: motion sensor data, when each camera frame arrived, the tracker's health and how many features it followed, your phone model, iOS and app version."),
            String(localized: "Optional and separate: small grayscale camera images. They can show your room and people."),
            String(localized: "Never recorded: your name, accounts, serial numbers, location, Wi-Fi or network details, audio or colour."),
            String(localized: "Stored only in this app and left out of backups. The app never uploads anything."),
            String(localized: "Stops after \(minutes) minutes (\(imageMinutes) with images) or \(TrackerRecordingRules.maxSessionBytes >> 20) MB. Deleted after \(TrackerRecordingRules.expiryDays) days, or when you delete it."),
            String(localized: "Send shows you what is inside, then the share sheet. You choose where it goes."),
        ]
    }

    /// Splits the details into pages so each page's notes fit the panel (a Next row moves on).
    static func detailPages(_ texts: [String]) -> [[String]] {
        let budget = Double(pixelHeight) - 156 - 150
        var pages: [[String]] = [[]]
        var used = 0.0
        for text in texts {
            let lines = PanelTextFit.lines(for: text, fontPixels: noteFontPixels, widthPixels: noteWidthPixels)
            let h = PanelTextFit.height(lines: lines, fontPixels: noteFontPixels) + 22
            if used + h > budget, !(pages.last ?? []).isEmpty { pages.append([]); used = 0 }
            pages[pages.count - 1].append(text)
            used += h
        }
        return pages
    }

    private func layoutDetails() {
        var m: [ScenePanel.Button] = [backRow(to: String(localized: "Own tracker options"), id: "nav:tracker")]
        let pages = Self.detailPages(Self.detailTexts())
        detailPage = min(detailPage, pages.count - 1)
        var top: CGFloat = 156
        for (i, text) in pages[detailPage].enumerated() {
            let n = note("detail:\(i)", text, y: top)
            m.append(n.button)
            top += n.height + 12
        }
        if pages.count > 1 {
            m.append(.init(id: "detail:next", rect: CGRect(x: 0.03, y: Self.y(top + 6), width: 0.95, height: Self.y(96.8)), label: String(localized: "Next"), wide: true,
                           icon: "chevron.right", style: .row, value: "\(detailPage + 1)/\(pages.count)"))
        }
        panel.set(buttons: m, version: "details|\(settings.ownTracker)|\(detailPage)")
    }

    // MARK: Recordings page

    static func megabytes(_ bytes: Int64) -> String {
        bytes >= 1 << 20 ? String(localized: "\(Int((Double(bytes) / 1_048_576).rounded())) MB") : String(localized: "\(max(1, Int((Double(bytes) / 1024).rounded()))) KB")
    }

    private func layoutRecordings() {
        if confirmingRecording != nil || confirmingAll, now() - armedAt > Self.confirmWindow { confirmingRecording = nil; confirmingAll = false }
        if recordingNote != nil, now() - recordingNoteAt > Self.noteSeconds { recordingNote = nil }
        var m: [ScenePanel.Button] = [backRow(to: String(localized: "Own tracker options"), id: "nav:tracker")]
        let developer = DeveloperContact.resolved() != nil
        let shown = Array(recordings.prefix(developer ? 3 : Self.visibleRecordings))
        var top: CGFloat = 156
        if recordings.isEmpty {
            let n = note("note:none", String(localized: "No recordings. Switch on Record head tracking to make one."), y: top)
            m.append(n.button)
            top += n.height
        }
        for r in shown {
            let when = Date(timeIntervalSince1970: r.createdAt).formatted(date: .abbreviated, time: .shortened)
            let seconds = Int(r.durationSeconds)
            m.append(.init(id: "rec:info:\(r.id)", rect: CGRect(x: 0.03, y: Self.y(top), width: 0.95, height: Self.y(96.8)), label: when, wide: true,
                           icon: r.imagesIncluded ? "camera.fill" : "waveform.path", style: .row, value: "\(seconds / 60):\(seconds % 60 < 10 ? "0" : "")\(seconds % 60) · \(Self.megabytes(r.bytes))"))
            let what = r.isRecording ? String(localized: "Recording now. It can be sent when it ends.")
                : r.incomplete ? String(localized: "Ended early. What was saved can still be sent.")
                : r.imagesIncluded ? String(localized: "Includes camera images")
                : TrackerRecordingRules.isShort(seconds: r.durationSeconds) ? String(localized: "Very short. 10 seconds or more helps most.")
                : String(localized: "No camera images")
            // A recording that was sent says so on the row that sends it: one reached the developer three times.
            let sent = r.sentAt == nil ? "" : String(localized: "Sent")
            let n = note("rec:what:\(r.id)", what, y: top + 100, accent: r.imagesIncluded || r.isRecording)
            m.append(n.button)
            let actionTop = top + 100 + n.height
            if r.isRecording {
                // Still being written: nothing to send or delete until it ends.
                top = actionTop + 14
                continue
            }
            let deleting = confirmingRecording == r.id
            m.append(.init(id: "rec:send:\(r.id)", rect: CGRect(x: 0.03, y: Self.y(actionTop), width: 0.465, height: Self.y(96.8)),
                           label: recordingNote ?? String(localized: "Send"), wide: true, icon: "square.and.arrow.up", style: .row,
                           value: developer || recordingNote != nil ? "" : sent, accent: recordingNote != nil))
            m.append(.init(id: "rec:delete:\(r.id)", rect: CGRect(x: 0.515, y: Self.y(actionTop), width: 0.465, height: Self.y(96.8)),
                           label: deleting ? String(localized: "Tap again to delete") : String(localized: "Delete"), wide: true, icon: "trash", style: .row, accent: deleting))
            top = actionTop + 110
            if developer {
                m.append(.init(id: "rec:dev:\(r.id)", rect: CGRect(x: 0.03, y: Self.y(top - 8), width: 0.95, height: Self.y(96.8)),
                               label: String(localized: "Send to developer"), wide: true, icon: "envelope", style: .row, value: sent))
                top += 104
            }
        }
        if recordings.count > shown.count {
            let n = note("note:more", String(localized: "Older recordings not shown: \(recordings.count - shown.count)"), y: top)
            m.append(n.button)
            top += n.height
        }
        if recordings.contains(where: { !$0.isRecording }) {
            m.append(.init(id: "rec:deleteall", rect: CGRect(x: 0.03, y: Self.y(top + 10), width: 0.95, height: Self.y(96.8)),
                           label: confirmingAll ? String(localized: "Tap again to delete all") : String(localized: "Delete all"), wide: true, icon: "trash", style: .row, accent: confirmingAll))
        }
        if now() - recordingsAt > 5 { refreshRecordings() }
        panel.set(buttons: m, version: "recordings|\(recordings.map { "\($0.id)\($0.bytes)\($0.isRecording)\($0.sentAt ?? 0)" }.joined())|\(confirmingRecording ?? "")|\(confirmingAll)|\(recordingNote ?? "")|\(developer)")
    }

    func press(_ id: String) {
        if id != "traces:delete" { confirmingDelete = false }
        if !id.hasPrefix("rec:delete") { confirmingRecording = nil; confirmingAll = false }
        if id != "toggle:images" { confirmingImages = false }
        if pressOnTrackerPages(id) { layout(); return }
        switch id {
        case "minus:renderScale": settings.renderScalePercent = max(25, settings.renderScalePercent - 10)
        case "plus:renderScale": settings.renderScalePercent = min(200, settings.renderScalePercent + 10)
        case "minus:fps": settings.targetFrameRate = max(30, settings.targetFrameRate - 30)
        case "plus:fps": settings.targetFrameRate = min(120, settings.targetFrameRate + 30)
        case "minus:textScale": settings.textScaleLive = max(50, settings.textScaleLive - 10)
        case "plus:textScale": settings.textScaleLive = min(300, settings.textScaleLive + 10)
        case "minus:handHz": settings.handHzLive = max(5, settings.handHzLive - 5)
        case "plus:handHz": settings.handHzLive = min(60, settings.handHzLive + 5)
        case "minus:prediction": settings.extraPredictionMs = max(0, settings.extraPredictionMs - 4)
        case "plus:prediction": settings.extraPredictionMs = min(60, settings.extraPredictionMs + 4)
        case "minus:smoothing": settings.headSmoothing = max(0, settings.headSmoothing - 25)
        case "plus:smoothing": settings.headSmoothing = min(100, settings.headSmoothing + 25)
        case "toggle:passthrough": settings.passthrough.toggle()
        case "toggle:hands": settings.showHandsLive.toggle()
        case "toggle:dof": if !settings.ownTracker { settings.degreesOfFreedom = settings.degreesOfFreedom == 3 ? 6 : 3 }
        case "toggle:surfaces": settings.surfaces.toggle()
        case "toggle:occlusion": settings.occlusion.toggle()
        case "toggle:depth": settings.depthPassthrough.toggle()
        case "toggle:phone": settings.phoneView.toggle()
        case "toggle:passcode": if hasPasscode() { onRemovePasscode?() } else { onSetPasscode?() }
        case "toggle:trackrec": settings.trackRecording.toggle()
        case "toggle:tracker": if settings.ownTracker || allows(.ultraWideTracking) { settings.ownTracker.toggle() } else { onLocked?(.ultraWideTracking) }
        case "traces:share":
            switch onShareTraces?() {
            case .presented: shareNote = String(localized: "Sheet is on the phone screen")
            case .nothingToShare: shareNote = String(localized: "No traces yet")
            case .busy: shareNote = String(localized: "Finish the open send first")
            case .unavailable, nil: shareNote = String(localized: "Share is not available here")
            }
            shareNoteAt = now()
        case "traces:dev":
            // With the switch still on, the newest trace is the one being written, and an older one is not what was meant.
            if settings.trackRecording { sendNote = String(localized: "Stop the recording first"); sendNoteAt = now(); break }
            switch onSendTrace?() {
            case .presented: sendNote = String(localized: "Sheet is on the phone screen")
            case .nothingToShare: sendNote = String(localized: "No traces yet")
            case .busy: sendNote = String(localized: "Finish the open send first")
            case .unavailable, nil: sendNote = String(localized: "Share is not available here")
            }
            sendNoteAt = now()
        case "traces:delete":
            if confirmingDelete, now() - armedAt <= Self.confirmWindow {
                recording?.deleteTraces()
                confirmingDelete = false
            } else {
                confirmingDelete = true
                armedAt = now()
            }
        default: break
        }
        layout()
    }

    /// The own tracker's pages. True when the press was theirs.
    private func pressOnTrackerPages(_ id: String) -> Bool {
        switch id {
        case "nav:tracker": page = .tracker; refreshRecordings(synchronously: true)
        case "nav:main": page = .main
        case "nav:details": page = .details; detailPage = 0
        case "detail:next": detailPage += 1; if detailPage >= Self.detailPages(Self.detailTexts()).count { detailPage = 0 }
        case "nav:recordings": page = .recordings; refreshRecordings(synchronously: true)
        case "toggle:status": settings.showTrackerStatus.toggle()
        case "toggle:record":
            guard settings.ownTracker else { return true }
            settings.recordTrackerSession.toggle()
            if settings.recordTrackerSession { settings.recordingStopReason = nil }
            // Each recording needs its own choice about images: they go back off when one ends.
            if !settings.recordTrackerSession { settings.recordTrackerImages = false; refreshRecordings() }
        case "toggle:images":
            if !settings.recordTrackerSession, settings.ownTracker {
                // Turning images ON asks twice (they can show the room and people); off is one press.
                if settings.recordTrackerImages { settings.recordTrackerImages = false; confirmingImages = false }
                else if confirmingImages, now() - armedAt <= Self.confirmWindow { settings.recordTrackerImages = true; confirmingImages = false }
                else { confirmingImages = true; armedAt = now() }
            }
        case "rec:deleteall":
            if confirmingAll, now() - armedAt <= Self.confirmWindow {
                store.deleteAll()
                confirmingAll = false
                refreshRecordings(synchronously: true)
            } else { confirmingAll = true; confirmingRecording = nil; armedAt = now() }
        default:
            if id.hasPrefix("rec:delete:") {
                let rid = String(id.dropFirst("rec:delete:".count))
                if confirmingRecording == rid, now() - armedAt <= Self.confirmWindow {
                    store.delete(id: rid)
                    confirmingRecording = nil
                    refreshRecordings(synchronously: true)
                } else { confirmingRecording = rid; confirmingAll = false; armedAt = now() }
            } else if id.hasPrefix("rec:send:") || id.hasPrefix("rec:dev:") {
                let toDeveloper = id.hasPrefix("rec:dev:")
                let rid = String(id.dropFirst(toDeveloper ? "rec:dev:".count : "rec:send:".count))
                switch onSendRecording?(rid, toDeveloper) {
                case .presented: recordingNote = String(localized: "Sheet is on the phone screen")
                case .busy: recordingNote = String(localized: "Finish the open send first")
                case .unavailable, nil: recordingNote = String(localized: "Share is not available here")
                }
                recordingNoteAt = now()
            } else { return false }
        }
        return true
    }

    static func smoothingName(_ percent: Int) -> String {
        switch percent {
        case ..<1: String(localized: "Off")
        case ..<26: String(localized: "Low")
        case ..<51: String(localized: "Medium")
        case ..<76: String(localized: "High")
        default: String(localized: "Max")
        }
    }

    func render() {
        panel.render(ButtonsView(size: CGSize(width: Self.pixelWidth, height: Self.pixelHeight), buttons: panel.buttons, hovered: panel.hovered, title: nil, titleHighlight: false))
    }
}
