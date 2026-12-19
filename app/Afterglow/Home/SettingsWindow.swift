import Metal
import QuartzCore
import SwiftUI

/// The settings as a window of rows: each a name, a value and − and +, plus toggles. Display,
/// tracking (including the own tracker's switch, experimental), hands, browser text, the lock. The toolbar keeps the quick toggles.
@MainActor
final class SettingsWindow {
    let panel: ScenePanel
    let settings: Settings
    var onSetPasscode: (() -> Void)?
    var onRemovePasscode: (() -> Void)?
    var hasPasscode: () -> Bool = { false }
    /// Hand-trace recording: its numbers for the rows, and the share sheet.
    var recording: HandRecording?
    /// Shares the traces and says what happened (the share sheet shows on the phone's screen, not in the viewer).
    var onShareTraces: (() -> TraceShareOutcome)?
    /// Seconds, for the arming timeout and the note; tests give their own.
    var now: () -> Double = { CACurrentMediaTime() }
    /// Delete takes two presses within `confirmWindow`: the first asks, the next does it; any other press, or the time running out, cancels.
    private var confirmingDelete = false
    private var armedAt = 0.0
    static let confirmWindow = 3.0
    /// What the Share row says for a moment after it was pressed (the sheet is on the phone's screen, which the viewer hides).
    private var shareNote: String?
    private var shareNoteAt = 0.0
    static let noteSeconds = 3.0

    /// The panel's size in pixels: the rows below are laid out in these units (they were fractions of 1100 before the recording rows).
    static let pixelWidth: CGFloat = 1400
    static let pixelHeight: CGFloat = 1530
    /// The window's shape, for the renderer to open it with.
    static let aspect = Float(pixelWidth / pixelHeight)

    init(device: MTLDevice, settings: Settings) {
        self.settings = settings
        panel = ScenePanel(device: device, pixelWidth: Int(Self.pixelWidth), pixelHeight: Int(Self.pixelHeight))
        layout()
    }

    func layout() {
        // Time out a delete that was asked for and not confirmed, and the share note (this runs every frame while the window is open;
        // a window closed meanwhile is covered by the time check in `press`).
        if confirmingDelete, now() - armedAt > Self.confirmWindow { confirmingDelete = false }
        if shareNote != nil, now() - shareNoteAt > Self.noteSeconds { shareNote = nil }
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
            let value = overridden ? String(localized: "Own tracker") : on ? String(localized: "On") : String(localized: "Off")
            m.append(.init(id: "toggle:\(id)", rect: CGRect(x: 0.03 + CGFloat(i % 2) * 0.485, y: y(660 + CGFloat(i / 2) * 104.5), width: 0.465, height: y(96.8)),
                           label: label, wide: true, style: .row, value: value, accent: on && !overridden))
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
        panel.set(buttons: m, version: "settings|\(rows.map { $0.2 }.joined())|\(toggles.map { "\($0.2)" }.joined())|\(settings.ownTracker)|\(saved)|\(confirmingDelete)|\(shareNote ?? "")")
    }

    func press(_ id: String) {
        if id != "traces:delete" { confirmingDelete = false }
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
        case "toggle:tracker": settings.ownTracker.toggle()
        case "traces:share":
            switch onShareTraces?() {
            case .presented: shareNote = String(localized: "Sheet is on the phone screen")
            case .nothingToShare: shareNote = String(localized: "No traces yet")
            case .unavailable, nil: shareNote = String(localized: "Share is not available here")
            }
            shareNoteAt = now()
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
