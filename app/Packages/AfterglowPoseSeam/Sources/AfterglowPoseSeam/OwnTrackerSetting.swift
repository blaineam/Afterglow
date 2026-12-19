// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// The Settings window's "Own tracker" switch: off by default, saved, and overridden for one
/// launch by a launch option of the same name. The app's `Settings` reads and writes it through
/// here, so the rule (and the key the saved value lives under) is tested on the host.
public enum OwnTrackerSetting {
    /// The name in launch options; the saved value lives under `"setting." + name`, as every
    /// other saved setting of the app does.
    public static let name = "ownTracker"
    public static var key: String { "setting." + name }

    /// The switch at launch: a numeric launch option wins (nonzero is on); else the saved value
    /// when saving is on; else off. Anything that is not a number counts as not given.
    public static func read(launchOptions: [String: String], defaults: UserDefaults, persisted: Bool = true) -> Bool {
        if let text = launchOptions[name], let number = Int(text) { return number != 0 }
        if persisted, let saved = defaults.object(forKey: key) as? Int { return saved != 0 }
        return false
    }

    /// Saves the switch (1 or 0, as the app's other switches are saved).
    public static func write(_ on: Bool, defaults: UserDefaults) {
        defaults.set(on ? 1 : 0, forKey: key)
    }
}

/// What the small tracker-health pill shows while the own tracker is the pose source: a light
/// and one short word, from the core's health and what is being shown. Never shown for ARKit or
/// the ultra-wide 3DoF source.
public enum TrackerBadgeState: Int, Sendable, CaseIterable {
    /// The core's 6DoF pose is shown (health good).
    case tracking = 0
    /// Starting up: no metric scale yet; the motion sensors' attitude (3DoF) is shown.
    case starting = 1
    /// Few landmarks or scale not known well enough now; 3DoF is shown.
    case limited = 2
    /// The core lost track and is starting over; 3DoF is shown.
    case lost = 3
    /// No core yet (no camera frame has arrived, or the camera could not open).
    case noCamera = 4

    public static func from(health: TrackerHealth?) -> TrackerBadgeState {
        guard let health else { return .noCamera }
        switch health {
        case .good: return .tracking
        case .initialising: return .starting
        case .degraded: return .limited
        case .lost: return .lost
        }
    }

    /// The light: 2 green (6DoF from the tracker), 1 blue (starting or limited, 3DoF shown),
    /// 0 red (lost or no camera). The app maps these to its colours.
    public var light: Int {
        switch self {
        case .tracking: return 2
        case .starting, .limited: return 1
        case .lost, .noCamera: return 0
        }
    }

    /// Degrees of freedom of the pose shown in this state.
    public var degreesOfFreedom: Int { self == .tracking ? 6 : 3 }
}

/// The rate-limited `[VIO]` tracker line, from counters summed over the log interval.
public enum TrackerLogLine {
    /// images: images the front-end processed; features: tracks handed over, summed; tracked: of
    /// them, followed from the image before, summed; previousFeatures: the previous image's
    /// tracks, summed over the same images (survival is tracked over it); costNs: the tracker's
    /// measured cost (front-end and filter), summed, and its worst; the working image the
    /// front-end used and its reduction from the camera's; the health now.
    public static func text(images: Int, features: Int, tracked: Int, previousFeatures: Int, costNs: Int64, worstCostNs: Int64,
                            workingWidth: Int, workingHeight: Int, reduction: Int, health: String) -> String {
        guard images > 0 else { return "[VIO] tracker: no images in the interval; health \(health)" }
        let n = Double(images)
        let survival = previousFeatures > 0 ? Double(tracked) / Double(previousFeatures) * 100 : 0
        // A log line: the same digits in every locale.
        func f(_ x: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", locale: nil, x) }
        return "[VIO] tracker: \(images) images at \(workingWidth)x\(workingHeight) (1/\(max(reduction, 1))), "
            + "\(f(Double(features) / n, 1)) features per image, \(f(survival, 1))% of tracks survive to the next image, "
            + "\(f(Double(costNs) / n / 1e6, 2)) ms per image (worst \(f(Double(worstCostNs) / 1e6, 2)) ms, front-end and filter), health \(health)"
    }
}

/// The Settings window's "Show tracker status" switch: the tracker's health pill is a debugging
/// aid, so it is hidden unless this is on, and the row exists only while the own tracker is on.
/// Saved like the app's other switches; off by default.
public enum TrackerStatusSetting {
    public static let name = "showTrackerStatus"
    public static var key: String { "setting." + name }

    public static func read(defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: key) as? Int).map { $0 != 0 } ?? false
    }

    public static func write(_ on: Bool, defaults: UserDefaults) {
        defaults.set(on ? 1 : 0, forKey: key)
    }

    /// The pill is drawn only while the own tracker is the pose source and the switch is on.
    public static func visible(ownTrackerRunning: Bool, showStatus: Bool) -> Bool { ownTrackerRunning && showStatus }

    /// The row is offered only while the own tracker is switched on.
    public static func rowVisible(ownTrackerOn: Bool) -> Bool { ownTrackerOn }
}
