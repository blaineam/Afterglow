import AVKit
import GameController
import Metal
import SwiftUI
import UIKit
import AfterglowTrackingCore

/// What a recording attaches to: the hand tracker, in the app. A recording sets `recorder` when it starts (which also resets the
/// tracker's solver) and clears it when it ends or fails.
protocol TraceRecordingTarget: AnyObject {
    var recorder: HandRecorder? { get set }
    var pinchStartResults: Int { get }
}

extension HandTracker: TraceRecordingTarget {}

/// What Settings > Share traces did, for a note in the viewer (the share sheet itself shows on the phone's screen).
enum TraceShareOutcome: Equatable {
    case presented
    case nothingToShare
    case unavailable
    /// Another send is still open on the phone's screen.
    case busy
}

/// Where the recording pill hangs and how big its type is, so the angles the docs quote are computed, not asserted.
enum RecordingBadge {
    static let pixelWidth = 760, pixelHeight = 180
    static let widthMeters = 0.32
    static let fontPoints = 104.0
    /// Metres in front of the head, and below the line of sight: about 9 degrees down, inside the lens's clear centre.
    static let distance = 1.0
    static let dropMeters = 0.16
    /// How tall the type looks from the head, degrees.
    static var textDegrees: Double { atan(fontPoints * widthMeters / Double(pixelWidth) / distance) * 180 / .pi }
    /// How far below straight ahead the pill's centre sits, degrees.
    static var dropDegrees: Double { atan(dropMeters / distance) * 180 / .pi }
    /// Seconds of recording after which a pill with no label press yet shows a `?`.
    static let noLabelHintSeconds = 30.0
}

/// Hands a press of any label input to whichever recording is running, from any thread.
final class LabelSink: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: HandRecorder?

    func set(_ recorder: HandRecorder?) {
        lock.lock(); self.recorder = recorder; lock.unlock()
    }

    /// A press at `time` on the capture clock (now by default).
    func press(at time: Double? = nil) {
        lock.lock(); let r = recorder; lock.unlock()
        r?.pinchPressed(at: time)
    }
}

/// Starts and stops hand-trace recordings from the settings (the Settings switch or the launch option
/// `TRACKREC`), shows the recording badge, and listens for the owner's pinch label while one runs.
///
/// The label, by input:
///  - A volume button: `AVCaptureEventInteraction` on the stereo view. The system delivers the press to the app instead of changing
///    the volume (no audio session, no playback, no volume change, no volume HUD), which is the point of the interaction, and it is
///    enabled only while recording. The system sends these events only to an app that is using the camera, which Afterglow is
///    whenever hand tracking runs, and which is exactly when a recording runs. It is the sanctioned way on current iOS to take the
///    volume buttons without moving the volume (NOT VERIFIED ON A PHONE YET: step 0 of docs/RECORDING.md checks that the pill turns to "Pinch" on a press, and the pill shows a "?" after
///    30 s of recording with no label press, so a label input that never arrives is seen at once, not after the session);
///    observing `AVAudioSession.outputVolume` instead would change the loudness the user hears with every press, needs an active
///    audio session, stops reporting at the ends of the volume range, and shows the system HUD over the viewer.
///  - A hardware keyboard's space bar (GameController keyboard input), ignored while a text field has the keyboard (a space typed there is not a label).
///  - A controller's X button (`Controllers.onLabel`).
/// Each press toggles "pinching now" (`PinchLabeler`) and is written with the capture clock, so it lines up with the frames.
@MainActor
final class HandRecording {
    nonisolated static let summaryQueueName = String("afterglow-trackrec-summary")
    let settings: Settings
    let directory: URL
    /// The badge's panel: a small pill that hangs in front of the head while recording and never takes layout space.
    let badge: ScenePanel
    let sink = LabelSink()
    private(set) var recorder: HandRecorder?
    private let tracker: (any TraceRecordingTarget)?
    private let limits: TraceRecorderLimits
    private let makeRecorder: (String, Int, Int) -> HandRecorder
    private let summaryQueue = DispatchQueue(label: HandRecording.summaryQueueName, qos: .utility)
    private var source: String
    private var summaryAt = -100.0
    private(set) var traceCount = 0
    private(set) var traceBytes: Int64 = 0
    private var badgeKey = ""
    private var interaction: AVCaptureEventInteraction?
    private var keyboardObserver: NSObjectProtocol?

    /// `makeRecorder(source, hertz, pinchStartResults)` builds a session's recorder; tests give their own (a temp folder, a clock).
    init(settings: Settings, tracker: (any TraceRecordingTarget)?, device: MTLDevice, directory: URL = HandRecorder.defaultDirectory,
         limits: TraceRecorderLimits = TraceRecorderLimits(), makeRecorder: ((String, Int, Int) -> HandRecorder)? = nil) {
        self.settings = settings
        self.tracker = tracker
        self.directory = directory
        self.limits = limits
        self.makeRecorder = makeRecorder ?? { source, hertz, pinchStartResults in
            HandRecorder(directory: directory, source: source, hertz: hertz, pinchStartResults: pinchStartResults, stamp: HandRecorder.stamp(), limits: limits)
        }
        source = settings.degreesOfFreedom == 3 ? "ultrawide" : "wide"
        badge = ScenePanel(device: device, pixelWidth: RecordingBadge.pixelWidth, pixelHeight: RecordingBadge.pixelHeight)
        badge.pane.widthMeters = Float(RecordingBadge.widthMeters)
        refreshSummary(inBackground: false)
    }

    /// Where the recording is now, for the Settings rows: "3 files, 41 MB".
    var summary: String {
        traceCount == 0 ? "-" : "\(traceCount) · \(ByteCountFormatter.string(fromByteCount: traceBytes, countStyle: .file))"
    }

    /// Counts the files. From the render loop it runs in the background (a directory listing and a stat per file is file IO, not for
    /// the frame); at start, stop and delete, where the answer is wanted at once, it does not.
    func refreshSummary(inBackground: Bool = false) {
        if !inBackground {
            let all = TraceStore.list(in: directory)
            traceCount = all.count
            traceBytes = all.reduce(0) { $0 + $1.bytes }
            return
        }
        let directory = directory
        summaryQueue.async { [weak self] in
            let all = TraceStore.list(in: directory)
            let bytes = all.reduce(Int64(0)) { $0 + $1.bytes }
            Task { @MainActor [weak self] in
                self?.traceCount = all.count
                self?.traceBytes = bytes
            }
        }
    }

    /// The lens a recording's header and file name say: the one the pose source has open ("wide", "ultra-wide"), which is not always
    /// what the DoF setting says (the own tracker opens the ultra-wide whatever the setting). The setting answers while no camera runs.
    static func lens(camera: String?, degreesOfFreedom: Int) -> String {
        switch camera {
        case "ultra-wide": return "ultrawide"
        case "wide": return "wide"
        default: return degreesOfFreedom == 3 ? "ultrawide" : "wide"
        }
    }

    /// Every frame, from the renderer: follows the setting, keeps the badge and the Settings numbers current, hangs the badge in front of the head.
    func tick(now: Double, head: simd_float4x4, camera: String? = nil) {
        let want = settings.trackRecording && tracker != nil
        let wantSource = Self.lens(camera: camera, degreesOfFreedom: settings.degreesOfFreedom)
        if want, recorder == nil { start(source: wantSource) }
        else if !want, recorder != nil { stop() }
        else if want, wantSource != source { stop(); start(source: wantSource) }   // the lens changed: a new file, with its own header
        if now - summaryAt > 3 { summaryAt = now; refreshSummary(inBackground: true) }
        guard let recorder else { return }
        let status = recorder.status
        let failed = status.failure != nil
        // A recording whose file failed (disk full, folder gone) captures nothing more: it is taken off the tracker, so the hands queue
        // stops doing the rounding for it, and the pill says so until it is switched off.
        if failed, tracker?.recorder === recorder { tracker?.recorder = nil }
        let clock = String(format: "%d:%02d", Int(status.seconds) / 60, Int(status.seconds) % 60)
        let text = failed ? String(localized: "REC stopped") : String(localized: "REC \(clock)")
        let noLabel = !failed && status.labels == 0 && status.seconds >= RecordingBadge.noLabelHintSeconds
        let key = "\(text)|\(status.pinching)|\(failed)|\(status.dropped > 0)|\(noLabel)"
        if key != badgeKey {
            badgeKey = key
            badge.set(buttons: [], version: key)
            badge.render(RecordingBadgeView(text: text, pinching: status.pinching, failed: failed, dropping: status.dropped > 0, noLabel: noLabel))
        }
        // Hung in front of the head, low and centred: it follows the head, so it is always there and never in the way of what is looked at.
        let position = head.columns.3.xyz, right = head.columns.0.xyz, up = head.columns.1.xyz, forward = -head.columns.2.xyz
        badge.pane.centre = position + forward * Float(RecordingBadge.distance) - up * Float(RecordingBadge.dropMeters)
        badge.pane.right = right
        badge.pane.up = up
    }

    /// The badge's texture while a recording runs; nil otherwise.
    var badgeTexture: MTLTexture? { recorder == nil ? nil : badge.texture }

    // MARK: start and stop

    private func start(source: String) {
        guard let tracker else { return }
        self.source = source
        let r = makeRecorder(source, settings.handHzLive, tracker.pinchStartResults)
        recorder = r
        sink.set(r)
        tracker.recorder = r      // the tracker resets its solver here: the file replays from a new solver
        badgeKey = ""
        setInputs(enabled: true)
    }

    /// Ends the recording. The file is closed on the recorder's own queue: this returns at once (the writer may be waiting on a slow
    /// disk, and this runs on the render loop), and `completion` runs there when the file is closed.
    func stop(completion: (@Sendable () -> Void)? = nil) {
        guard let r = recorder else { completion?(); return }
        setInputs(enabled: false)
        tracker?.recorder = nil
        sink.set(nil)
        recorder = nil
        badgeKey = ""
        r.finish { [weak self] in
            Task { @MainActor in self?.refreshSummary() }
            completion?()
        }
    }

    /// The app left the foreground: the recording ends (the camera stops), and a new one starts when it is back and the setting is still on.
    /// The file is closed in the background time the system grants for it.
    func appBackgrounded() {
        guard recorder != nil else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "afterglow.trackrec.close")
        stop { if task != .invalid { Task { @MainActor in UIApplication.shared.endBackgroundTask(task) } } }
    }

    // MARK: the label inputs

    /// Puts the volume-button interaction on the stereo view (once; it does nothing until a recording enables it).
    func installButtons(on view: UIView) {
        guard interaction == nil else { return }
        let sink = self.sink
        // Either volume button (the event does not say which); only the press, not the release.
        let interaction = AVCaptureEventInteraction { event in
            if event.phase == .began { sink.press() }
        }
        interaction.isEnabled = recorder != nil
        view.addInteraction(interaction)
        self.interaction = interaction
    }

    private func setInputs(enabled: Bool) {
        interaction?.isEnabled = enabled
        hookKeyboard(enabled: enabled)
        if enabled, keyboardObserver == nil {
            // A keyboard connected mid-recording.
            keyboardObserver = NotificationCenter.default.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hookKeyboard(enabled: true) }
            }
        } else if !enabled, let o = keyboardObserver {
            NotificationCenter.default.removeObserver(o)
            keyboardObserver = nil
        }
    }

    private func hookKeyboard(enabled: Bool) {
        let sink = self.sink
        GCKeyboard.coalesced?.keyboardInput?.button(forKeyCode: .spacebar)?.pressedChangedHandler = enabled ? { _, _, pressed in
            guard pressed else { return }
            // Stamped at the press; dropped if a text field has the keyboard (a space typed into one is not a label).
            let at = CACurrentMediaTime()
            DispatchQueue.main.async { if !Self.textInputIsFocused() { sink.press(at: at) } }
        } : nil
    }

    /// Whether any view in the app's windows is a text input that is first responder.
    @MainActor
    static func textInputIsFocused() -> Bool {
        func focused(_ view: UIView) -> Bool {
            if view.isFirstResponder && view is UITextInput { return true }
            return view.subviews.contains(where: focused)
        }
        return UIApplication.shared.connectedScenes.contains { scene in
            (scene as? UIWindowScene)?.windows.contains(where: focused) ?? false
        }
    }

    // MARK: the files

    /// Every trace on the phone, oldest first, for sharing.
    func files() -> [URL] { TraceStore.list(in: directory).map(\.url) }

    /// The newest finished recording, for "Send hand trace to developer"; nil when there is none.
    func latestSession() -> (day: String, parts: [URL])? { TraceStore.latestSession(in: directory, writing: recorder?.currentFile) }

    /// Deletes the traces (not the file being written); returns how many went.
    @discardableResult
    func deleteTraces() -> Int {
        let keep = Set([recorder?.currentFile].compactMap { $0 })
        let n = TraceStore.deleteAll(in: directory, keeping: keep)
        refreshSummary()
        log("[TrackRec] Deleted \(n) trace file(s)")
        return n
    }
}

/// The badge: a red dot and the elapsed time, a green fill and "Pinch" while the owner's label says pinching, a plain "REC stopped" if writing failed.
/// Type is big enough to read through the lenses (`RecordingBadge.textDegrees`, about 2.5 degrees at its distance, about 9 degrees below straight ahead).
/// A `?` after the time: 30 s in and no label press has arrived. No yellow: red for recording, cyan-green for the label.
struct RecordingBadgeView: View {
    let text: String
    let pinching: Bool
    let failed: Bool
    let dropping: Bool
    var noLabel = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 90, style: .continuous)
                .fill(pinching ? Color(red: 0.05, green: 0.55, blue: 0.40).opacity(0.92) : Color.black.opacity(0.62))
                .overlay(RoundedRectangle(cornerRadius: 90, style: .continuous).strokeBorder(Color.white.opacity(0.35), lineWidth: 4))
            HStack(spacing: 28) {
                Circle().fill(failed ? Color.gray : Color(red: 1.0, green: 0.18, blue: 0.22)).frame(width: 64, height: 64)
                Text(pinching && !failed ? String(localized: "Pinch") : text)
                    .font(.system(size: CGFloat(RecordingBadge.fontPoints), weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if noLabel && !pinching {
                    Text("?").font(.system(size: CGFloat(RecordingBadge.fontPoints), weight: .heavy, design: .rounded)).foregroundStyle(Color(red: 0.55, green: 0.85, blue: 1.0))
                }
                if dropping && !pinching {
                    Text("!").font(.system(size: 104, weight: .heavy, design: .rounded)).foregroundStyle(Color(red: 1.0, green: 0.55, blue: 0.75))
                }
            }
            .padding(.horizontal, 40)
        }
    }
}
