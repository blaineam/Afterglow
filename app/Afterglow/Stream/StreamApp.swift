import AfterglowStream
import AVFoundation
import CoreVideo
import GameController
import Metal
import simd
import SwiftUI
import UIKit

/// The Computer window: a paired computer's whole screen on a very large one a few metres away,
/// with its sound, and the phone's controllers playing its games. The computer runs `streamer/`.
/// Logs [Stream].
@MainActor
final class StreamApp {
    enum Screen: Equatable { case list, pairing, connecting(String), playing, problem(String) }

    /// The list of computers, or word of what is happening, in the window itself.
    let panel: ScenePanel
    /// The row under the picture.
    let controls: ScenePanel
    private(set) var screen = Screen.list
    private(set) var pane = BrowserWindow()
    /// Whether the controllers play the computer's games now, or Afterglow's own windows.
    private(set) var padsAway = false
    /// Whether the gaze is the computer's mouse.
    private(set) var pointer = false
    private(set) var typing = false
    private(set) var controlsHidden = false

    private let device: MTLDevice
    private var store = StreamApp.kept ?? ComputerStore.load() { didSet { Self.kept = store } }
    /// Known until the app quits, even when the Keychain keeps nothing.
    private static var kept: ComputerStore?
    private var client: StreamClient?
    private var using: Computer?
    private var sound: SoundPlayer?
    private let rumble = PadRumble()
    private let pictures: Pictures
    private var numbers = StreamNumbers()
    private var realPads = true
    private var searching = false
    private var resume = false
    private var lastPoint = SIMD2<Float>(-1, -1)
    private weak var controllers: Controllers?
    private var forgetting = false

    /// How far away the screen hangs, against an ordinary window's distance. It is as much wider.
    static let scale: Float = 3

    init(device: MTLDevice, controllers: Controllers) {
        self.device = device
        self.controllers = controllers
        pictures = Pictures(device: device)
        panel = ScenePanel(device: device, pixelWidth: 1600, pixelHeight: 900)
        controls = ScenePanel(device: device, pixelWidth: 1600, pixelHeight: 200)
        layout()
    }

    var isPlaying: Bool { screen == .playing }

    // MARK: Joining

    private func pair() {
        screen = .pairing
        log("[Stream] Looking for a computer's code")
        CodeReader.shared.start { [weak self] invitation in
            Task { @MainActor in self?.accept(invitation) }
        }
        layout()
    }

    /// A code read by the camera, or handed over by the test script.
    func accept(_ invitation: Invitation) {
        CodeReader.shared.stop()
        join(Computer(key: invitation.host, name: "", addresses: invitation.addresses), secret: invitation.secret)
    }

    private func join(_ computer: Computer, secret: Data? = nil) {
        end()
        guard let key = store.key else { return fail(String(localized: "This phone's key can't be read. Pair the computer again.")) }
        using = computer
        screen = .connecting(computer.name)
        numbers = StreamNumbers()
        let c = StreamClient(computer: computer, key: key, secret: secret, phoneName: UIDevice.current.name)
        let decoder = FrameDecoder(), pictures = pictures
        decoder.onPicture = { pictures.put($0.buffer) }
        c.onFrame = { decoder.decode($0) }
        let sound = SoundPlayer()
        c.onSound = { sound.push($0, $1) }
        c.onState = { [weak self, weak c] s in Task { @MainActor in if let self, let c, self.client === c { self.changed(s) } } }
        c.onNumbers = { [weak self, weak c] n in Task { @MainActor in if let self, let c, self.client === c { self.numbers = n; self.logNumbers(); self.layout() } } }
        c.onRumble = { [weak self] pad, low, high in
            Task { @MainActor in
                let all = GCController.controllers()
                if let self, all.indices.contains(pad) { self.rumble.play(all[pad], low: low, high: high) }
            }
        }
        client = c
        self.sound = sound
        c.start()
        log("[Stream] Connecting (\(computer.addresses.count) addresses\(secret == nil ? "" : ", pairing"))")
        layout()
    }

    private func changed(_ s: StreamState) {
        switch s {
        case .connecting: break
        case .searching:
            searching = true
            log("[Stream] Nothing heard; trying every address")
        case .connected(let name, let pads):
            realPads = pads
            searching = false
            if screen != .playing {
                screen = .playing
                if var c = using { c.name = name; using = c; store.remember(c); store.save() }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.005)
                try? AVAudioSession.sharedInstance().setActive(true)
                do { try sound?.start() } catch { log("[Stream] No sound: \(error.localizedDescription)") }
                takePads()
                log("[Stream] Connected; games there see \(pads ? "a real controller" : "keys and the mouse")")
            }
        case .ended(let why):
            let name = using?.name ?? ""
            let playing = screen == .playing
            end()
            log("[Stream] Ended: \(why)")
            switch why {
            case .byPhone: screen = .list
            case .byComputer: fail(name.isEmpty ? String(localized: "The computer ended the session.") : String(localized: "\(name) ended the session."))
            case .lost: fail(String(localized: "The connection was lost."))
            case .noAnswer:
                fail(playing || !name.isEmpty ? String(localized: "\(name) doesn't answer. Is it awake, with Afterglow Streamer running?")
                     : String(localized: "The computer doesn't answer. Is this phone on the same network? A code works once, for five minutes."))
            }
        }
        layout()
    }

    private func fail(_ why: String) { screen = .problem(why); layout() }

    /// Lets go of the session, and of everything that belongs to it.
    private func end() {
        client?.stop()
        client = nil
        sound?.stop()
        sound = nil
        pictures.clear()
        givePads()
        rumble.stop()
        (pointer, typing, searching, controlsHidden) = (false, false, false, false)
    }

    func close() {
        CodeReader.shared.stop()
        end()
        screen = .list
    }

    /// iOS stops an app's sockets in the background, so the session is ended and joined again.
    func background() {
        guard client != nil else { return }
        resume = true
        end()
    }

    func foreground() {
        guard resume, let using else { return }
        resume = false
        join(using)
    }

    // MARK: Controllers

    private func takePads() {
        guard !padsAway, let client else { return }
        padsAway = true
        controllers?.away = { index, state in client.pad(index, state) }
        layout()
    }

    private func givePads() {
        controllers?.away = nil
        padsAway = false
    }

    private var padSwitch = PadSwitch()
    private func checkSwitch(at time: Double) {
        guard let state = controllers?.held, padSwitch.held(state, at: time) else { return }
        if padsAway { givePads(); log("[Stream] Controllers back to Afterglow") } else if screen == .playing { takePads(); log("[Stream] Controllers to the computer") }
        layout()
    }

    // MARK: The window

    func place(_ w: BrowserWindow) {
        pane = w
        panel.pane.centre = w.centre; panel.pane.right = w.right; panel.pane.up = w.up; panel.pane.widthMeters = w.widthMeters
        // The picture keeps its own shape inside the window.
        if let aspect = pictures.aspect { pane.aspect = aspect; pane.widthMeters = min(w.widthMeters, w.heightMeters * aspect) }
        controls.pane.widthMeters = w.widthMeters * 0.7
        controls.pane.right = w.right
        let hung = w.hanging(height: controls.pane.heightMeters, gap: 0.03 * Self.scale)
        controls.pane.up = hung.up
        controls.pane.centre = hung.centre
    }

    /// The computer's picture for this frame, when there is one.
    func picture() -> MTLTexture? { screen == .playing ? pictures.texture() : nil }

    private func layout() {
        var b: [ScenePanel.Button] = []
        var version = "\(screen)"
        switch screen {
        case .list:
            b.append(.init(id: "title", rect: CGRect(x: 0.04, y: 0.03, width: 0.6, height: 0.13), label: String(localized: "Your computers"), wide: true, style: .label))
            for (i, c) in store.computers.prefix(4).enumerated() {
                let y = 0.18 + CGFloat(i) * 0.145
                b.append(.init(id: "join:\(i)", rect: CGRect(x: 0.04, y: y, width: 0.74, height: 0.13), label: c.name, wide: true, icon: "desktopcomputer", style: .row))
                b.append(.init(id: "forget:\(i)", rect: CGRect(x: 0.80, y: y, width: 0.16, height: 0.13), label: forgetting ? String(localized: "Forget") : "", wide: true, icon: forgetting ? nil : "trash", style: .pill, accent: forgetting))
            }
            if store.computers.isEmpty {
                b.append(.init(id: "help", rect: CGRect(x: 0.06, y: 0.2, width: 0.88, height: 0.5), label: String(localized: "Run Afterglow Streamer on your PC or Mac. It shows a code. Then press Pair a computer and look at that code."), wide: true, style: .label, lines: 5))
            }
            b.append(.init(id: "pair", rect: CGRect(x: 0.04, y: 0.80, width: 0.92, height: 0.16), label: String(localized: "Pair a computer"), wide: true, icon: "qrcode.viewfinder", style: .pill, accent: true))
            version += store.computers.map(\.name).joined(separator: "|") + "\(forgetting)"
        case .pairing:
            b.append(.init(id: "help", rect: CGRect(x: 0.06, y: 0.12, width: 0.88, height: 0.6), label: String(localized: "Look at the code on your computer's screen, from about arm's length."), wide: true, style: .label, lines: 4))
            b.append(.init(id: "back", rect: CGRect(x: 0.3, y: 0.80, width: 0.4, height: 0.16), label: String(localized: "Cancel"), wide: true, style: .pill))
        case .connecting(let name):
            b.append(.init(id: "help", rect: CGRect(x: 0.06, y: 0.12, width: 0.88, height: 0.6), label: name.isEmpty ? String(localized: "Connecting…") : String(localized: "Connecting to \(name)…"), wide: true, style: .label, lines: 3))
            b.append(.init(id: "back", rect: CGRect(x: 0.3, y: 0.80, width: 0.4, height: 0.16), label: String(localized: "Cancel"), wide: true, style: .pill))
        case .problem(let why):
            b.append(.init(id: "help", rect: CGRect(x: 0.06, y: 0.1, width: 0.88, height: 0.62), label: why, wide: true, style: .label, lines: 5))
            b.append(.init(id: "back", rect: CGRect(x: 0.3, y: 0.80, width: 0.4, height: 0.16), label: String(localized: "Your computers"), wide: true, style: .pill, accent: true))
        case .playing: break
        }
        panel.set(buttons: b, version: version)
        let h: CGFloat = 0.52
        var c: [ScenePanel.Button] = [
            .init(id: "leave", rect: CGRect(x: 0.02, y: 0.04, width: 0.23, height: h), label: String(localized: "Disconnect"), wide: true, icon: "xmark", style: .pill),
            .init(id: "pads", rect: CGRect(x: 0.265, y: 0.04, width: 0.23, height: h), label: String(localized: "Controller"), wide: true, icon: "gamecontroller.fill", style: .pill, accent: padsAway),
            .init(id: "pointer", rect: CGRect(x: 0.51, y: 0.04, width: 0.23, height: h), label: String(localized: "Mouse"), wide: true, icon: "cursorarrow", style: .pill, accent: pointer),
            .init(id: "keys", rect: CGRect(x: 0.755, y: 0.04, width: 0.10, height: h), label: String(localized: "Keyboard"), icon: "keyboard", style: .round, accent: typing),
            .init(id: "hide", rect: CGRect(x: 0.87, y: 0.04, width: 0.10, height: h), label: String(localized: "Hide the controls"), icon: "eye.slash", style: .round),
        ]
        c.append(.init(id: "state", rect: CGRect(x: 0.02, y: 0.6, width: 0.96, height: 0.38), label: status, wide: true, style: .label, lines: 1, fontPoints: 48))
        controls.set(buttons: c, version: "\(padsAway)|\(pointer)|\(typing)|\(status)")
    }

    private var status: String {
        if searching { return String(localized: "Looking for the computer again…") }
        if padsAway { return String(localized: "Hold Start and Select to get your controller back · \(Int(numbers.ageMs.rounded())) ms") }
        return String(localized: "\(Int(numbers.framesPerSecond.rounded())) pictures a second · \(Int(numbers.ageMs.rounded())) ms · \(Int(numbers.megabits.rounded())) Mbit/s")
    }

    func press(_ id: String) {
        switch id {
        case "pair": pair()
        case "back": close()
        case "leave": end(); screen = .list
        case "pads": if padsAway { givePads() } else { takePads() }
        case "pointer": pointer.toggle()
        case "keys": typing.toggle()
        case "hide": controlsHidden = true
        default:
            if id.hasPrefix("join:"), let i = Int(id.dropFirst(5)), store.computers.indices.contains(i) { join(store.computers[i]) }
            else if id.hasPrefix("forget:"), let i = Int(id.dropFirst(7)), store.computers.indices.contains(i) {
                // The first press asks, the second forgets.
                if forgetting { store.forget(store.computers[i]); store.save() }
                forgetting.toggle()
            }
        }
        layout()
    }

    /// Per frame: the gaze on the panel, the controls and the screen. True when it used the select.
    func frame(origin: SIMD3<Float>, forward: SIMD3<Float>, select: Bool, time: Double) -> Bool {
        checkSwitch(at: time)
        guard screen == .playing else {
            let hit = panel.pane.hit(origin: origin, direction: forward)
            _ = panel.hover(hit?.uv)
            render()
            if select, hit != nil, let id = panel.hovered { press(id); return true }
            return false
        }
        let onControls = controlsHidden ? nil : controls.pane.hit(origin: origin, direction: forward)
        _ = controls.hover(onControls?.uv)
        render()
        if select, onControls != nil, let id = controls.hovered { press(id); return true }
        guard let hit = pane.hit(origin: origin, direction: forward) else { return false }
        if pointer {
            if simd_distance(hit.uv, lastPoint) > 0.0008 {
                lastPoint = hit.uv
                client?.input(.move(hit.uv.x, hit.uv.y))
            }
            if select { client?.input(.button(0, down: true)); client?.input(.button(0, down: false)); return true }
        }
        if select, controlsHidden { controlsHidden = false; return true }
        return false
    }

    func type(_ text: String) { for c in text.unicodeScalars where c.value >= 32 { client?.input(.character(c)) } }

    func key(_ name: String) {
        let usages: [String: UInt16] = ["Enter": 0x28, "Escape": 0x29, "Backspace": 0x2a, "Tab": 0x2b, "ArrowRight": 0x4f, "ArrowLeft": 0x50, "ArrowDown": 0x51, "ArrowUp": 0x52]
        guard let usage = usages[name] else { return }
        client?.input(.key(usage, down: true))
        client?.input(.key(usage, down: false))
    }

    private func render() {
        if screen == .playing {
            if !controlsHidden { controls.render(ButtonsView(size: CGSize(width: 1600, height: 200), buttons: controls.buttons, hovered: controls.hovered, title: nil, titleHighlight: false)) }
        } else {
            panel.render(ButtonsView(size: CGSize(width: 1600, height: 900), buttons: panel.buttons, hovered: panel.hovered, title: nil, titleHighlight: false))
        }
    }

    private var logged = 0
    private func logNumbers() {
        logged += 1
        guard logged % 5 == 1 else { return }
        let heard = sound?.heard ?? (packets: 0, loudest: 0)
        log(String(format: "[Stream] %.0f pictures/s, %.1f ms screen to phone, %.1f ms round trip, %.1f Mbit/s, %.1f%% lost, %d rebuilt, %d given up; %d decoded; %d sound packets, loudest %.0f%%",
                   numbers.framesPerSecond, numbers.ageMs, numbers.roundTripMs, numbers.megabits, numbers.lostPercent, numbers.rebuilt, numbers.lostFrames, pictures.count, heard.packets, heard.loudest * 100))
    }
}

/// The newest decoded picture, from the decoder's thread to the renderer's, as a texture with no copy.
private final class Pictures: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: CVMetalTextureCache?
    private var waiting: CVPixelBuffer?
    /// The pictures the GPU may still be reading.
    private var shown: [(CVPixelBuffer, CVMetalTexture, MTLTexture)] = []
    private var made = 0

    init(device: MTLDevice) { CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) }

    var count: Int { lock.withLock { made } }
    var aspect: Float? { lock.withLock { shown.last.map { Float($0.2.width) / Float(max($0.2.height, 1)) } } }

    func put(_ b: CVPixelBuffer) { lock.withLock { waiting = b; made += 1 } }
    func clear() { lock.withLock { waiting = nil; shown = []; made = 0 } }

    func texture() -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        if let b = waiting, let cache {
            waiting = nil
            var t: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, .bgra8Unorm, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 0, &t)
            if let t, let m = CVMetalTextureGetTexture(t) {
                shown.append((b, t, m))
                if shown.count > 4 { shown.removeFirst() }
            }
        }
        return shown.last?.2
    }
}
