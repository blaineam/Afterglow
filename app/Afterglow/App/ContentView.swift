import AfterglowPlus
import MillerSuite
import SwiftUI

/// The stereo view with one thing over it: a cog in the top-right corner, outside what the lenses
/// show, with the settings that matter outside the viewer as checked items in its dropdown
/// (owner, 2026-11-08: instead of a strip hidden behind a two-finger tap). The own tracker's
/// switch is here too, so it can be turned off without the viewer's windows (if its pose is
/// wrong those are hard to reach); while it is on the 3DoF item does nothing and is dimmed. The
/// rest of the settings live in the Settings window inside the viewer.
struct ContentView: View {
    @StateObject private var settings = Settings.shared
    @StateObject private var model = StereoModel()
    @ObservedObject private var plus = Plus.shared

    var body: some View {
        // An overlay, so its size never changes the Metal view's: as a sibling in a stack the old
        // strip stretched the view past the screen and SwiftUI animated the drawable's width.
        MetalView(model: model)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) { HStack(spacing: 0) { waitingPlans; plansButton; cog } }
            .background(Color.black)
            .fullScreenCover(isPresented: $plus.plansShown) { PlusPaywall() }
            .task {
                plus.start()
                #if DEBUG
                if PlusCapture.product != nil { plus.openPlans() }
                #endif
            }
    }

    /// The plans asked for inside the viewer, waiting for the phone to come out of it. They open by
    /// themselves once it plainly has (PlansHandoff); this is for when it is held sideways in the hand.
    @ViewBuilder private var waitingPlans: some View {
        if plus.handoff.waiting {
            Button { plus.openPlans(about: plus.handoff.wanted) } label: {
                Text("See the plans").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7).background(Color(red: 0.75, green: 0.2, blue: 0.6), in: Capsule())
            }
            .padding(.top, 4)
            .accessibilityIdentifier("PlusWaiting")
        }
    }

    /// Outside what the lenses show, like the cog. Quiet once anything is owned.
    private var plansButton: some View {
        SuitePlansButton(owned: plus.standing.ownPlan || plus.standing.bundle || PlusOwned.hadItAll(plus.standing),
                         colors: [Color(red: 0.75, green: 0.2, blue: 0.6)], still: !settings.phoneView) { plus.openPlans() }
            .padding(.top, 4)
    }

    private var cog: some View {
        Menu {
            Button { plus.openPlans() } label: { Label { Text(verbatim: "Afterglow Plus") } icon: { Image(systemName: "sparkles") } }
            Toggle("Passthrough", isOn: $settings.passthrough)
            Toggle("3DoF", isOn: Binding(get: { settings.degreesOfFreedom == 3 },
                                         set: { settings.degreesOfFreedom = $0 ? 3 : 6 }))
                .disabled(settings.ownTracker)
            Toggle("Phone view", isOn: $settings.phoneView)
            Toggle("Own tracker", isOn: Binding(get: { settings.ownTracker },
                                                set: { if !$0 || plus.allows(.ultraWideTracking) { settings.ownTracker = $0 } else { plus.openPlans(about: .ultraWideTracking) } }))
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel("Settings")
        .padding(.top, 4)
        .padding(.trailing, 4)
    }
}

/// Owns the renderer and the AR session for the view's lifetime.
@MainActor
final class StereoModel: ObservableObject {
    let thermal = ThermalLog()
    let dictation = Dictation()
    private(set) var renderer: Renderer?
    private var started = false

    /// Builds the renderer for the screen the view landed on, then starts tracking. The screen's
    /// size is what the lens geometry is built from, so nothing can start before there is one.
    func start(on screen: UIScreen) {
        guard !started else { return }
        started = true
        renderer = Renderer(settings: Settings.shared, thermal: thermal, screen: screen)
        guard let renderer else { return }
        renderer.onDictate = { [weak self] in self?.dictate() }
        renderer.startSource()
        NotificationCenter.default.addObserver(forName: .afterglowBackground, object: nil, queue: .main) { _ in MainActor.assumeIsolated { renderer.appBackgrounded() } }
        NotificationCenter.default.addObserver(forName: .afterglowForeground, object: nil, queue: .main) { _ in MainActor.assumeIsolated { renderer.appForegrounded() } }
    }

    /// Push to talk: a press starts listening, the next stops it and types what was heard.
    func dictate() {
        guard let renderer else { return }
        if dictation.listening {
            dictation.stop()
            return
        }
        Task { @MainActor in
            guard await dictation.requestPermission() else { return }
            dictation.start { text in
                guard !text.isEmpty else { return }
                if renderer.places != nil, renderer.isPromptingForPlace { renderer.places?.generate(prompt: text); renderer.endPlacePrompt() }
                else if let media = renderer.media, media.isFiles { media.type(text) } else { renderer.browser?.type(text) }
            }
        }
    }
}

/// A UIView whose layer is a CAMetalLayer at the screen's native resolution, driven by a display
/// link at the frame rate the settings ask for.
struct MetalView: UIViewRepresentable {
    let model: StereoModel

    func makeUIView(context: Context) -> MetalLayerView {
        let view = MetalLayerView()
        view.model = model
        return view
    }

    func updateUIView(_ uiView: MetalLayerView, context: Context) {}
}

final class MetalLayerView: UIView, UIKeyInput {
    var model: StereoModel?
    private var displayLink: CADisplayLink?
    private var frameRate = 0
    private var lastSizeLog: Double = 0

    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = .black
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        // Three drawables. With two the loop blocked a whole frame on every drawable and the rate
        // halved to 30 fps (measured 2026-11-06); with three it runs up to two frames ahead of the
        // display, and the renderer measures how late each frame really appears and predicts the
        // head pose to that moment instead.
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        metalLayer.device = MTLCreateSystemDefaultDevice()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            model?.start(on: window.screen)
            model?.renderer?.attach(window: window)
            if let device = model?.renderer?.device { metalLayer.device = device }
            installGestures()
            model?.renderer?.handRecording?.installButtons(on: self)
            updateDrawableSize()
            startDisplayLink()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let scale = window?.screen.nativeScale else { return }
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 0 && size.height > 0 && metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            let now = CACurrentMediaTime()
            if now - lastSizeLog > 1 {
                lastSizeLog = now
                log("[Stereo] Drawable \(Int(size.width))x\(Int(size.height)) px (scale \(scale))")
            }
        }
    }

    private var gesturesInstalled = false
    private var lastPan = CGPoint.zero

    // A tap selects where it lands (the phone view) or at the gaze, a long press ends an immersive
    // session, a drag turns the head when nothing tracks it (the Simulator) and otherwise scrolls
    // the page or swipes between pictures. Typing is on the scene's own keyboard: the system one is
    // never shown, since in the viewer or over the windows there is no way to put it away.
    private func installGestures() {
        guard !gesturesInstalled else { return }
        gesturesInstalled = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 3.0
        addGestureRecognizer(hold)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let p = gesture.location(in: self)
        guard bounds.width > 0, bounds.height > 0 else { return }
        if Settings.shared.phoneView {
            model?.renderer?.screenTapped(at: SIMD2(Float(p.x / bounds.width), Float(p.y / bounds.height)))
        } else {
            model?.renderer?.screenTapped()
        }
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { model?.renderer?.screenHeld() }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.translation(in: self)
        if gesture.state == .began { lastPan = .zero }
        let dx = Float(point.x - lastPan.x), dy = Float(point.y - lastPan.y)
        lastPan = point
        model?.renderer?.panned(dx: dx, dy: dy, ended: gesture.state == .ended, totalDx: Float(point.x))
    }

    // A Bluetooth keyboard reaches a view only while it is the first responder, so this one is while
    // the scene's keyboard shows. Its input view is empty: the system keyboard never comes with it.
    private let noSystemKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { noSystemKeyboard }
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var keyboardType: UIKeyboardType = .webSearch
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    func insertText(_ text: String) {
        if text == "\n" { model?.renderer?.typedKey("Enter") } else { model?.renderer?.typed(text) }
    }
    func deleteBackward() { model?.renderer?.typedKey("Backspace") }

    /// Takes the hardware keyboard while the scene's keyboard shows and lets it go with it. A view
    /// that already holds it (a page's field in the browser) keeps it: taking it would blur the field.
    private func followSceneKeyboard(shown: Bool) {
        if !shown { if isFirstResponder { resignFirstResponder() } }
        else if !isFirstResponder, let window, !Self.holdsFirstResponder(window) { becomeFirstResponder() }
    }

    private static func holdsFirstResponder(_ view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains(where: holdsFirstResponder)
    }

    private func startDisplayLink() {
        displayLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        applyFrameRate(force: true)
    }

    private func applyFrameRate(force: Bool = false) {
        guard let renderer = model?.renderer, let link = displayLink else { return }
        let fps = renderer.applySettings()
        if fps != frameRate || force {
            frameRate = fps
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(fps), maximum: Float(fps), preferred: Float(fps))
            FrameTimingLog.displayHz = fps
            log("[Stereo] Target \(fps) fps, max queued frames 2, display link \(fps) Hz")
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let renderer = model?.renderer else { return }
        applyFrameRate()
        renderer.draw(to: metalLayer, timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
        followSceneKeyboard(shown: renderer.sceneKeyboardShown)
    }
}
