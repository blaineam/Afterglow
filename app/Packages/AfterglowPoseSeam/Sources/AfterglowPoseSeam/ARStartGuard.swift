// Recovers from an ARKit that aborts while starting. On some iOS 27.2/27.3 iPhones ARKit's own
// semantic-segmentation setup calls abort() a second or two after launch, on its own thread, where
// no app code can catch it (crash reports, 2026-12). All the app can see is that its last start
// never got as far as running, so it remembers that and asks ARKit for less next time.
import Foundation

// Unchecked for UserDefaults, which is thread-safe; `level` does not change after `init`.
public struct ARStartGuard: @unchecked Sendable {
    /// How much of ARKit to ask for.
    public enum Level: Int, Sendable, Comparable {
        /// World tracking with plane detection.
        case full = 0
        /// World tracking without plane detection, the one thing the app asks for that needs
        /// ARKit's scene understanding. A theory about the crash, so there is a step below it.
        case noPlanes = 1
        /// No ARKit at all.
        case noARKit = 2

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// Unfinished starts in a row before stepping down: one can be the person closing the app.
    public static let strikesToStepDown = 2

    private enum Key {
        static let system = "arStart.system"
        static let level = "arStart.level"
        static let strikes = "arStart.strikes"
        static let pending = "arStart.pending"
    }

    private let defaults: UserDefaults
    public private(set) var level: Level

    /// Call once per launch: a start still pending here never finished. `system` is the OS version
    /// with its build; a different one forgets everything, as the fault is the OS's.
    public init(defaults: UserDefaults, system: String) {
        self.defaults = defaults
        if defaults.string(forKey: Key.system) != system {
            for key in [Key.level, Key.strikes, Key.pending] { defaults.removeObject(forKey: key) }
            defaults.set(system, forKey: Key.system)
        }
        level = Level(rawValue: defaults.integer(forKey: Key.level)) ?? .full
        guard defaults.bool(forKey: Key.pending) else { return }
        defaults.set(false, forKey: Key.pending)
        let strikes = defaults.integer(forKey: Key.strikes) + 1
        if strikes >= Self.strikesToStepDown, let next = Level(rawValue: level.rawValue + 1) {
            level = next
            defaults.set(next.rawValue, forKey: Key.level)
            defaults.set(0, forKey: Key.strikes)
        } else {
            defaults.set(strikes, forKey: Key.strikes)
        }
    }

    /// ARKit is about to start.
    public func starting() { defaults.set(true, forKey: Key.pending) }

    /// It has been running long enough to be past its setup.
    public func survived() {
        defaults.set(false, forKey: Key.pending)
        defaults.set(0, forKey: Key.strikes)
    }

    /// It was stopped, interrupted or reported an error before that: no verdict either way.
    public func abandoned() { defaults.set(false, forKey: Key.pending) }
}
