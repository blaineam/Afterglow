// SPDX-License-Identifier: AGPL-3.0-or-later

/// Where the head pose comes from. ARKit stays the default and nothing changes unless the own
/// tracker is asked for: by the Settings window's switch (off by default, saved) or by the hidden
/// developer launch option `poseSource 2`.
public enum PoseSourceKind: Int, Sendable, CaseIterable, CustomStringConvertible {
    /// ARKit world tracking (6DoF), the default.
    case arkit = 0
    /// The ultra-wide through AVFoundation, rotation from the motion sensors (3DoF).
    case ultraWide3DoF = 1
    /// The own visual-inertial tracker (core/vio) fed by AVFoundation and raw CoreMotion samples.
    case vio = 2

    public var description: String {
        switch self {
        case .arkit: return "arkit"
        case .ultraWide3DoF: return "ultra-wide 3DoF"
        case .vio: return "vio"
        }
    }

    /// The source to run. `requested` is the launch option (nil or 0: none; 2: the own tracker;
    /// anything else is ignored). `ownTracker` is the saved switch (off by default). Either one
    /// runs the own tracker whatever the DoF setting says, so the app's forced 6DoF/3DoF swaps
    /// do not restart it. Otherwise `degreesOfFreedom`, the saved setting, decides exactly as
    /// before: 3 picks the ultra-wide 3DoF source, anything else ARKit.
    public static func resolve(requested: Int?, degreesOfFreedom: Int, ownTracker: Bool = false) -> PoseSourceKind {
        if requested == PoseSourceKind.vio.rawValue || ownTracker { return .vio }
        return degreesOfFreedom == 3 ? .ultraWide3DoF : .arkit
    }
}

/// The camera the own tracker opens: the widest the device has. Decided from what the device
/// lists at run time, never from its model name.
public enum TrackerCamera: String, Sendable {
    case ultraWide = "ultra-wide"
    case wide = "wide"

    /// The ultra-wide when the device has one, else the wide camera, else nothing.
    public static func choose(hasUltraWide: Bool, hasWide: Bool) -> TrackerCamera? {
        if hasUltraWide { return .ultraWide }
        return hasWide ? .wide : nil
    }
}

/// The platform's thermal state mapped onto the core's neutral scale (AG_THERMAL_*). The platform
/// passes its own state as 0 nominal, 1 fair, 2 serious, 3 critical (Foundation's order); values
/// outside are clamped.
public enum ThermalLevel {
    public static func core(fromPlatform raw: Int) -> Int32 { Int32(min(max(raw, 0), 3)) }
}
