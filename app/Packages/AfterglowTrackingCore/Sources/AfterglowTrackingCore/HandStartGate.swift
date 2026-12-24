/// When camera images may start going to the hand tracker after ARKit's session starts.
///
/// The first image makes Vision load its hand-pose model on the Neural Engine. In 9 of 13 App Store
/// abort logs that load was running while ARKit aborted setting up its own segmentation model, so no
/// image goes until ARKit first reports normal tracking. Not proven to be the cause: the other 4 logs
/// show no Vision work.
public struct HandStartGate: Sendable {
    /// Seconds after the first image at which the hands start even without normal tracking (a dark
    /// room may never reach it). The aborts came 1.6 to 3.8 s after launch.
    public static let longestWait = 5.0

    private var first: Double?
    private var open = false

    public init() {}

    /// Whether the image taken at `timestamp` (seconds) may go to the hand tracker. Once true, stays true.
    public mutating func admits(trackingNormal: Bool, timestamp: Double) -> Bool {
        if open { return true }
        let start = first ?? timestamp
        first = start
        open = trackingNormal || timestamp - start >= Self.longestWait
        return open
    }
}
