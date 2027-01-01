/// Which camera images go to the hand detector, at a wanted number a second.
///
/// A camera gives images on its own beat, and the wanted interval is often a whole number of them: 20 a second is every third image
/// of 60. "Not before the last one plus 50 ms" then hangs on a hair. A tester's iPhone gives an image every 16.673 ms, so its third comes
/// at 50.019 ms and is taken; a camera a thousandth quicker gives its third at 49.97 ms, which was refused, and the hands were found 15 times
/// a second instead of 20. The same rule gave 20 for 25, and 15 for 20 once a warm phone's camera drops to 30.
///
/// So an image is taken when it is the nearest one to its turn (up to half an image early), and the turns keep their own beat, so a rate the
/// camera's does not divide into is still met on average.
public struct ImageCadence: Sendable {
    /// Images a second.
    public var hertz: Int
    private var due: Double?
    private var last: Double?
    /// The camera's interval as the offered images show it.
    private var spacing = 0.0

    public init(hertz: Int) { self.hertz = hertz }

    /// Whether the image taken at `time` (seconds) is due; `free` false means the detector is still at work on another, which passes this one by.
    public mutating func takes(imageAt time: Double, free: Bool = true) -> Bool {
        if let last {
            let gap = time - last
            // Time went back (another camera's clock) or stood still for a second: start over.
            if gap <= 0 || gap > 1 { due = nil; spacing = 0 } else { spacing = spacing == 0 ? gap : min(spacing * 1.05, gap) }
        }
        last = time
        guard free else { return false }
        let interval = 1 / Double(max(hertz, 1))
        guard let turn = due else { due = time + interval; return true }
        guard time >= turn - spacing / 2 else { return false }
        // The next turn is counted from this one's, not from the image; a detector that fell a whole turn behind does not catch up in a burst.
        due = time - turn < interval ? turn + interval : time + interval
        return true
    }
}
