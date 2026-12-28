import AfterglowStream
import CoreVideo
import Foundation
import Vision

/// Reads a computer's pairing code out of the camera's pictures while the viewer is worn: look at
/// the computer's screen and it is paired. Off except while the Computer window asks for it, and
/// nothing but Afterglow's own kind of code is looked at.
final class CodeReader: @unchecked Sendable {
    static let shared = CodeReader()
    private let lock = NSLock()
    private var found: (@Sendable (Invitation) -> Void)?
    private var busy = false
    private var next = 0.0
    private var trouble: String?
    /// What Vision last refused, if it did.
    var problem: String? { lock.withLock { trouble } }
    private let queue = DispatchQueue(label: "afterglow.code", qos: .userInitiated)

    /// Looks until a code is found, or `stop`.
    func start(_ found: @escaping @Sendable (Invitation) -> Void) { lock.withLock { self.found = found } }
    func stop() { lock.withLock { found = nil } }

    /// Offers a camera picture; five a second are looked at, while a code is wanted.
    func offer(_ picture: CVPixelBuffer, at time: Double) {
        lock.lock()
        let take = found != nil && !busy && time >= next
        if take { busy = true; next = time + 0.2 }
        lock.unlock()
        guard take else { return }
        let boxed = Unchecked(picture)
        queue.async { [self] in
            let request = VNDetectBarcodesRequest()
            #if targetEnvironment(simulator)
            // The later ones need a neural engine, which the Simulator has not.
            if VNDetectBarcodesRequest.supportedRevisions.contains(1) { request.revision = 1 }
            #endif
            request.symbologies = [.qr]
            do { try VNImageRequestHandler(cvPixelBuffer: boxed.value).perform([request]) } catch {
                lock.withLock { trouble = "\(error)" }
            }
            let code = (request.results ?? []).lazy.compactMap { $0.payloadStringValue.flatMap(Invitation.init) }.first
            lock.lock()
            busy = false
            let tell = code == nil ? nil : found
            if code != nil { found = nil }
            lock.unlock()
            if let code { tell?(code) }
        }
    }
}
