/// Whether the thumb and index fingertips are pinched together, from how far apart they are. A
/// pinch starts closer than it ends, so the state doesn't flicker near the threshold (the Unity
/// app's 2.5 cm to close, 4.5 cm to open; this port closes at 2.0 cm), and ends only after the tips have stayed apart for a
/// moment, with the tips seen: a hand turning hides a fingertip, Vision then guesses it, and
/// one guessed result broke a held pinch (2026-11-06). A guessed tip holds the state as it is.
///
/// The debounce is in time, not in results (M2 fix 4): at 20 Hz a result is 50 ms, so three results
/// in a row are 0.1 s of closeness, and at 30 or 60 Hz the same 0.1 s is more results, not a
/// quicker pinch. Each result adds the time since the one before it (at most 0.075 s, so a stalled
/// detector does not count as a long hold).
struct PinchDetector {
    let closeDistance: Float
    let openDistance: Float
    /// Seconds past the open distance before a pinch ends, and within the close distance (with a
    /// start allowed) before one begins: a C-shaped hand turned so its tips cross in the image
    /// passes through that in less time than a pinch is held (owner, 2026-11-06).
    let releaseSeconds: Double
    var startSeconds: Double
    private(set) var isPinched = false
    private var openTime = 0.0
    private var closeTime = 0.0
    private var closeRun = 0
    /// Time with the tips this close in a row: the tips in contact (a person's meaning of a pinch, 1.5 cm), which a longer
    /// start requirement (WebXR's) does not have to wait out (M2b D).
    let contactDistance: Float
    private var contactTime = 0.0
    private var contactRun = 0
    private var pausedTime = 0.0
    private var lastTime: Double?

    /// The seconds one result stands for at the 20 Hz the detector has run at, so the old counts (three results) keep their meaning.
    static let nominalResultSeconds = 0.05
    private static let slack = 1e-6
    private static let longestStep = 0.075

    /// 2 cm to close and 0.1 s (three results at 20 Hz) in a row: the phone's log had real pinches
    /// start at a median 1.6 cm, and the quarter that started between 2.2 and 3 cm fired before the
    /// fingers met (owner, 2026-11-08). 4.5 cm to open.
    init(closeDistance: Float = 0.02, openDistance: Float = 0.045, releaseResults: Int = 3, startResults: Int = 3, contactDistance: Float = 0.015) {
        self.contactDistance = contactDistance
        self.closeDistance = closeDistance
        self.openDistance = openDistance
        self.releaseSeconds = Double(max(releaseResults - 1, 0)) * Self.nominalResultSeconds
        self.startSeconds = Double(max(startResults - 1, 0)) * Self.nominalResultSeconds
    }

    /// Results (at 20 Hz) a start needs, for the WebXR setting and the trace header, which count in results.
    var startResults: Int {
        get { Int((startSeconds / Self.nominalResultSeconds).rounded()) + 1 }
        set { startSeconds = Double(max(newValue - 1, 0)) * Self.nominalResultSeconds }
    }

    /// Takes the fingertips' distance in metres at `time` (seconds). `allowStart` false keeps an open hand open (the
    /// tips at the image's edge, or the palm edge-on); `tipsSure` false means a tip was not really
    /// seen, so a held pinch stays as it is; `startCounts` false (both tips guessed) neither counts
    /// towards a start nor clears one under way.
    ///
    /// A start counts the time under the close distance and keeps it through results
    /// between the close and open distances and through results that cannot count, for a fifth of
    /// a second: a quick pinch and release had to be held, since one guessed or wobbling result
    /// anywhere in it cleared the count (owner, 2026-11-08: "I have to pinch and hold every time").
    @discardableResult
    mutating func update(tipDistance: Float, time: Double, allowStart: Bool = true, tipsSure: Bool = true, startCounts: Bool = true) -> Bool {
        let step = lastTime.map { min(max(time - $0, 0), Self.longestStep) } ?? 0
        lastTime = time
        if isPinched {
            guard tipsSure else { return isPinched }
            if tipDistance > openDistance {
                if openStarted { openTime += step }
                openStarted = true
                if openTime >= releaseSeconds - Self.slack {
                    isPinched = false
                    clearOpen()
                }
            } else {
                clearOpen()
            }
        } else if !allowStart || tipDistance > openDistance {
            clearClose()
        } else if tipDistance < closeDistance && startCounts {
            closeTime += closeRun == 0 ? 0 : step
            closeRun += 1
            pausedTime = 0
            if tipDistance < contactDistance {
                contactTime += contactRun == 0 ? 0 : step
                contactRun += 1
            } else {
                contactTime = 0; contactRun = 0
            }
            // The tips in contact for the native hold (0.1 s) start a pinch at any setting: a longer requirement is for the marginal
            // close, which is what pages acting on every select suffered from (owner, 2026-11-07).
            if closeTime >= startSeconds - Self.slack || contactTime >= min(startSeconds, Self.contactSeconds) - Self.slack {
                isPinched = true
                clearOpen()
                clearClose()
            }
        } else if closeRun > 0 {
            // Between the distances, or a guessed tip: the count waits, for a little while.
            pausedTime += step
            if pausedTime > Self.maxPausedSeconds + Self.slack { clearClose() }
        }
        return isPinched
    }

    private var openStarted = false
    private mutating func clearOpen() { openTime = 0; openStarted = false }
    private mutating func clearClose() { closeTime = 0; closeRun = 0; pausedTime = 0; contactTime = 0; contactRun = 0 }
    /// Seconds in contact (three results at 20 Hz) that start a pinch whatever the start requirement.
    static let contactSeconds = 0.1

    /// How long a start's count waits through unclear results before it clears: a fifth of a second (four results at 20 Hz).
    static let maxPausedSeconds = 0.2

    /// A hand back in view: its pinch stands only if the tips are still together.
    mutating func resume(tipDistance: Float) {
        if isPinched && tipDistance > closeDistance { isPinched = false }
        clearOpen()
        clearClose()
        lastTime = nil
    }

    mutating func reset() {
        isPinched = false
        clearOpen()
        clearClose()
        lastTime = nil
    }
}
