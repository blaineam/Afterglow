import Foundation

/// Buying never happens inside the viewer. A press in there only remembers that the plans are
/// wanted; they open on the phone's screen once the wearer has left VR. This decides when that is.
///
/// Out of the viewer means one of three plain signs: the phone view is on (one picture, the phone in
/// the hand), the phone has been held upright for a second (the viewer holds it on its side), or
/// the app was left and come back to. An immersive WebXR session, the lock and a game in play always
/// come first: the plans wait until they are over.
public struct PlansHandoff: Equatable, Sendable {
    /// What the wearer asked about when they asked for the plans; nil when nothing is waiting.
    public private(set) var wanted: PlusFeature?
    public private(set) var waiting = false
    private var uprightSince: Double?
    private var cameBack = false

    /// Seconds the phone is upright before it counts as out of the viewer.
    static let uprightSeconds = 1.0
    /// How much of gravity lies along the phone's long side when it is upright.
    static let uprightShare = 0.8

    public init() {}

    public mutating func ask(about feature: PlusFeature?) {
        wanted = feature
        waiting = true
        uprightSince = nil
        cameBack = false
    }

    public mutating func cancel() { self = PlansHandoff() }

    /// The app is in front again after being left.
    public mutating func returnedToApp() { if waiting { cameBack = true } }

    public struct Moment: Sendable {
        public var immersive: Bool, locked: Bool, playing: Bool, phoneView: Bool
        /// Gravity along the phone's long side, -1 to 1, from the motion sensors; nil when unknown.
        public var gravityAlongPhone: Double?
        public init(immersive: Bool = false, locked: Bool = false, playing: Bool = false, phoneView: Bool = false, gravityAlongPhone: Double? = nil) {
            self.immersive = immersive; self.locked = locked; self.playing = playing; self.phoneView = phoneView; self.gravityAlongPhone = gravityAlongPhone
        }
    }

    /// Whether the phone looks to be out of the viewer now. Call it often; it keeps the time the phone has been upright.
    public mutating func outOfViewer(_ moment: Moment, now: Double) -> Bool {
        if let g = moment.gravityAlongPhone, abs(g) >= Self.uprightShare {
            if uprightSince == nil { uprightSince = now }
        } else { uprightSince = nil }
        let upright = uprightSince.map { now - $0 >= Self.uprightSeconds } ?? false
        return moment.phoneView || upright || cameBack
    }

    /// True once, when the waiting plans should open.
    public mutating func shouldOpen(_ moment: Moment, now: Double) -> Bool {
        let out = outOfViewer(moment, now: now)
        guard waiting, out, !moment.immersive, !moment.locked, !moment.playing else {
            // Coming back only counts at that moment: by the time a lock or a session is over, the phone may be in the viewer again.
            if moment.immersive || moment.locked || moment.playing { cameBack = false }
            return false
        }
        waiting = false
        cameBack = false
        return true
    }
}
