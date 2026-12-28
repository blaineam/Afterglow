import AfterglowStream
import CoreHaptics
import GameController

/// A controller as the computer's games see it, and the hold that gives it back to Afterglow.
extension PadState {
    init(_ g: GCExtendedGamepad) {
        self.init()
        func set(_ button: GCControllerButtonInput?, _ b: Buttons) { if button?.isPressed == true { buttons.insert(b) } }
        set(g.dpad.up, .up); set(g.dpad.down, .down); set(g.dpad.left, .left); set(g.dpad.right, .right)
        set(g.buttonA, .a); set(g.buttonB, .b); set(g.buttonX, .x); set(g.buttonY, .y)
        set(g.leftShoulder, .lb); set(g.rightShoulder, .rb)
        set(g.leftThumbstickButton, .l3); set(g.rightThumbstickButton, .r3)
        set(g.buttonMenu, .start); set(g.buttonOptions, .back); set(g.buttonHome, .guide)
        leftTrigger = Self.trigger(g.leftTrigger.value)
        rightTrigger = Self.trigger(g.rightTrigger.value)
        leftX = Self.stick(g.leftThumbstick.xAxis.value)
        leftY = Self.stick(g.leftThumbstick.yAxis.value)
        rightX = Self.stick(g.rightThumbstick.xAxis.value)
        rightY = Self.stick(g.rightThumbstick.yAxis.value)
    }
}

/// Start and Select held together for a second hand the controller over, either way: there has to
/// be a way back to Afterglow's own windows that no game uses.
struct PadSwitch {
    static let hold = 1.0
    private var since: Double?
    private var done = false

    /// True once per hold.
    mutating func held(_ s: PadState, at now: Double) -> Bool {
        guard s.buttons.isSuperset(of: [.start, .back]) else { since = nil; done = false; return false }
        if since == nil { since = now }
        if !done, now - since! >= Self.hold { done = true; return true }
        return false
    }
}

/// Plays a game's rumble on a controller that has motors.
@MainActor
final class PadRumble {
    private var engines: [ObjectIdentifier: (engine: CHHapticEngine, player: CHHapticAdvancedPatternPlayer)] = [:]

    func play(_ pad: GCController, low: Float, high: Float) {
        let id = ObjectIdentifier(pad)
        if engines[id] == nil {
            guard let engine = pad.haptics?.createEngine(withLocality: .default) else { return }
            let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1), CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5)],
                                      relativeTime: 0, duration: 30)
            do {
                try engine.start()
                let player = try engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
                player.loopEnabled = true
                engines[id] = (engine, player)
            } catch { return }
        }
        guard let player = engines[id]?.player else { return }
        let strength = max(low, high)
        do {
            if strength < 0.01 { try player.stop(atTime: CHHapticTimeImmediate); return }
            try player.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: strength, relativeTime: 0),
                                       CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: high - 0.5, relativeTime: 0)], atTime: CHHapticTimeImmediate)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch { engines[id] = nil }
    }

    func stop() {
        for e in engines.values { try? e.player.stop(atTime: CHHapticTimeImmediate); e.engine.stop() }
        engines = [:]
    }
}
