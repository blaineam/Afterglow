import Foundation

/// The owner's pinch self-label: each press (a volume button, a key, a controller button) toggles
/// "pinching now". The first press is a pinch start, the next its end. Pure state; the time of a
/// press is given by the caller, on the same clock as the frames' capture times, so the label and
/// the detector results line up. Presses closer together than `debounce` seconds are one press
/// (a bouncing key, a button that reports twice).
public struct PinchLabeler: Sendable {
    public private(set) var pinching = false
    public var side: TraceLabel.Side
    public var debounce: Double
    private var lastPress = -Double.infinity

    public init(side: TraceLabel.Side = .unknown, debounce: Double = 0.15) {
        self.side = side
        self.debounce = debounce
    }

    /// A press at `time` (seconds): the label it makes, or nil when it is a bounce of the one before.
    public mutating func press(at time: Double) -> TraceLabel? {
        guard time - lastPress >= debounce else { return nil }
        lastPress = time
        pinching.toggle()
        return TraceLabel(micros: TraceFixed.micros(time), event: pinching ? .pinchStart : .pinchEnd, side: side)
    }

    /// The end of recording: a pinch left open is ended at `time`, so no label is left unpaired.
    public mutating func finish(at time: Double) -> TraceLabel? {
        guard pinching else { return nil }
        pinching = false
        return TraceLabel(micros: TraceFixed.micros(time), event: .pinchEnd, side: side)
    }
}
