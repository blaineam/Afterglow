import AfterglowPoseSeam
import Foundation
import MessageUI
import UIKit

/// Where the app keeps tracker recordings: Application Support (not shown in Files), excluded
/// from backups by the store. The rules, the writer and the archive are the seam package's.
extension TrackerRecordingStore {
    static let app: TrackerRecordingStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return TrackerRecordingStore(root: base.appendingPathComponent("TrackerRecordings", isDirectory: true))
    }()
}

/// The only facts about the phone and the app a recording carries: the OS and app version (the
/// model identifier comes from the capture code). Nothing identifies a person or one device.
enum RecordingFacts {
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown", build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

/// What the Send row of the recordings list did, for a note in the viewer (the sheets show on the
/// phone's screen, which the viewer hides).
enum RecordingSendOutcome: Equatable {
    case presented
    case unavailable
    /// A send is already under way (review sheet, building, or share sheet up).
    case busy
}

/// Sends one recording: a review sheet on the phone's screen (a picture from the recording if it
/// has images, what is inside, an optional note), then the system share sheet with ONE zip. The
/// person picks where it goes (Mail, AirDrop, Files...). The app opens no connection of its own
/// and nothing is sent unless the person finishes the share sheet. With a developer address set
/// in DeveloperContact "Send to developer" opens a prefilled mail instead. Hand recordings go the same way.
@MainActor
final class TrackerRecordingSender: NSObject, MFMailComposeViewControllerDelegate {
    private let store: TrackerRecordingStore
    private var scratch: URL?
    /// True from the review sheet until the share sheet (or mail) is finished or cancelled: one send at a time.
    private var busy = false
    var onShared: (() -> Void)?
    /// The archive could not be built (disk full, the recording went away): the viewer shows a note.
    var onFailed: (() -> Void)?

    nonisolated static let scratchPrefix = "afterglow-share-"

    /// Removes share folders a killed app left in the temporary directory (they can hold a full copy of a recording).
    nonisolated static func sweepScratch() {
        let fm = FileManager.default, tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix(scratchPrefix) {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    init(store: TrackerRecordingStore = .app) { self.store = store }

    func send(id: String, toDeveloper: Bool, from root: UIViewController) -> RecordingSendOutcome {
        guard store.folder(for: id) != nil, store.activeID != id else { return .unavailable }
        guard !busy else { return .busy }
        busy = true
        var top = root
        while let next = top.presentedViewController { top = next }
        let store = store
        let job = Job(subject: DeveloperContact.subject, body: DeveloperContact.body, toDeveloper: toDeveloper,
                      build: { note, folder in try store.buildArchive(id: id, note: note, into: folder) },
                      shared: { [weak self] in store.markShared(id: id, now: Date()); self?.onShared?() })
        let review = RecordingReviewController(contents: .head(image: store.thumbnail(id: id).flatMap(Self.image(from:))))
        present(review, for: job, from: top)
        log("[VIO] Reviewing a tracker recording before sending")
        return .presented
    }

    /// Sends one hand recording (its parts, in order) to the developer: the same review sheet, which says that it is the shape of
    /// the person's hands and the path of their head, and the same mail or share sheet.
    func sendHands(parts: [URL], day: String, from root: UIViewController) -> RecordingSendOutcome {
        guard !parts.isEmpty else { return .unavailable }
        guard !busy else { return .busy }
        busy = true
        var top = root
        while let next = top.presentedViewController { top = next }
        let model = HandRecorder.deviceModel
        let job = Job(subject: DeveloperContact.handSubject, body: DeveloperContact.handBody, toDeveloper: true,
                      build: { note, folder in
                          try HandRecordingArchive.build(parts: parts, day: day, deviceModel: model, osVersion: RecordingFacts.osVersion,
                                                         appVersion: RecordingFacts.appVersion, note: note, into: folder)
                      }, shared: {})
        present(RecordingReviewController(contents: .hands), for: job, from: top)
        log("[TrackRec] Reviewing a hand recording before sending (\(parts.count) part(s))")
        return .presented
    }

    /// What one send does once the person has looked at it: build the archive, then mail or share it.
    private struct Job: Sendable {
        var subject: String
        var body: String
        var toDeveloper: Bool
        var build: @Sendable (_ note: String?, _ folder: URL) throws -> URL
        /// The mail was sent or the share sheet finished.
        var shared: @MainActor @Sendable () -> Void
    }

    private func present(_ review: RecordingReviewController, for job: Job, from top: UIViewController) {
        review.onContinue = { [weak self, weak top] note in
            guard let self, let top else { self?.finishSend(); return }
            self.share(job, note: note, from: top)
        }
        review.onCancel = { [weak self] in self?.finishSend() }
        top.present(review, animated: true)
    }

    private func share(_ job: Job, note: String?, from top: UIViewController) {
        cleanUp(keepBusy: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.scratchPrefix)\(UUID().uuidString)", isDirectory: true)
        scratch = folder
        let build = job.build
        Task.detached(priority: .userInitiated) {
            let result = Result { try build(note, folder) }
            await MainActor.run { [weak self, weak top] in
                guard let self else { return }
                guard let top else { self.cleanUp(); return }
                switch result {
                case .failure(let error):
                    log("[VIO] Could not build the archive: \(error)")
                    self.cleanUp()
                    self.onFailed?()
                case .success(let archive):
                    self.present(archive: archive, for: job, from: top)
                }
            }
        }
    }

    private func present(archive: URL, for job: Job, from top: UIViewController) {
        let bytes = Int64((try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let offer = DeveloperContact.offer(archiveBytes: bytes)
        if job.toDeveloper, let address = DeveloperContact.resolved(), offer.composeWithAttachment, MFMailComposeViewController.canSendMail(),
           let data = try? Data(contentsOf: archive) {
            let mail = MFMailComposeViewController()
            mail.mailComposeDelegate = self
            mail.setToRecipients([address])
            mail.setSubject(job.subject)
            mail.setMessageBody(job.body, isHTML: false)
            mail.addAttachmentData(data, mimeType: "application/zip", fileName: archive.lastPathComponent)
            mailed = job
            top.present(mail, animated: true)
            return
        }
        var items: [Any] = [archive]
        if job.toDeveloper, let address = DeveloperContact.resolved() { items.append("\(job.subject) - \(address)\n\(job.body)") }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.completionWithItemsHandler = { [weak self] _, completed, _, _ in
            Task { @MainActor in
                if completed { job.shared() }
                self?.cleanUp()
            }
        }
        top.present(sheet, animated: true)
        log("[VIO] Sharing one recording archive (\(bytes >> 10) KB)")
    }

    /// The send whose mail is open.
    private var mailed: Job?

    nonisolated func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        Task { @MainActor in
            if result == .sent { self.mailed?.shared() }
            controller.dismiss(animated: true)
            self.cleanUp()
        }
    }

    private func finishSend() { busy = false }

    private func cleanUp(keepBusy: Bool = false) {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
        mailed = nil
        if !keepBusy { busy = false }
    }

    static func image(from pgm: (width: Int, height: Int, pixels: [UInt8])) -> UIImage? {
        guard let provider = CGDataProvider(data: Data(pgm.pixels) as CFData),
              let cg = CGImage(width: pgm.width, height: pgm.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: pgm.width,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// The review sheet: what is about to be shared (a head recording, with one picture from it when it
/// has images, or a hand recording), an optional note, then Continue (to the share sheet) or Cancel.
final class RecordingReviewController: UIViewController {
    var onContinue: ((String?) -> Void)?
    /// Called when the person cancels or swipes the sheet away without continuing.
    var onCancel: (() -> Void)?
    private var continued = false
    enum Contents {
        case head(image: UIImage?)
        case hands
    }
    private let contents: Contents
    private let note = UITextField()

    init(contents: Contents) {
        self.contents = contents
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// People sent head recordings to help with the hands: both places that explain a recording say which it is.
    static var headOnly: String { String(localized: "This records head tracking, not hands. For hands, use Record hand traces in Settings.") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        func label(_ text: String, _ style: UIFont.TextStyle, bold: Bool = false) -> UILabel {
            let l = UILabel()
            l.text = text
            l.numberOfLines = 0
            l.font = bold ? .preferredFont(forTextStyle: style).withWeight(.semibold) : .preferredFont(forTextStyle: style)
            l.adjustsFontForContentSizeCategory = true
            return l
        }
        stack.addArrangedSubview(label(String(localized: "Send this recording"), .title2, bold: true))
        stack.addArrangedSubview(label(String(localized: "You will see one archive with a manifest.json that lists what is inside. Nothing is sent until you finish the share sheet and pick where it goes."), .body))
        switch contents {
        case .hands:
            stack.addArrangedSubview(label(String(localized: "It holds the shape and movement of your hands and the path your head took, as numbers. No images or sound."), .footnote))
        case .head(let image?):
            let v = UIImageView(image: image)
            v.contentMode = .scaleAspectFit
            v.layer.cornerRadius = 12
            v.clipsToBounds = true
            v.heightAnchor.constraint(equalToConstant: 180).isActive = true
            stack.addArrangedSubview(v)
            stack.addArrangedSubview(label(String(localized: "This is one of the grayscale camera images in the recording. They can show your surroundings and people."), .footnote))
            stack.addArrangedSubview(label(Self.headOnly, .footnote))
        case .head(.none):
            stack.addArrangedSubview(label(String(localized: "This recording has no camera images."), .footnote))
            stack.addArrangedSubview(label(Self.headOnly, .footnote))
        }
        note.borderStyle = .roundedRect
        note.placeholder = String(localized: "Optional note for the developer")
        note.autocorrectionType = .yes
        note.returnKeyType = .done
        note.addTarget(self, action: #selector(dismissKeyboard), for: .editingDidEndOnExit)
        stack.addArrangedSubview(note)
        var go = UIButton.Configuration.filled()
        go.title = String(localized: "Continue")
        let goButton = UIButton(configuration: go, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            let text = self.note.text
            self.continued = true
            self.dismiss(animated: true) { self.onContinue?(text) }
        })
        var cancel = UIButton.Configuration.plain()
        cancel.title = String(localized: "Cancel")
        let cancelButton = UIButton(configuration: cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        stack.addArrangedSubview(goButton)
        stack.addArrangedSubview(cancelButton)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !continued, isBeingDismissed || presentingViewController == nil { onCancel?() }
    }

    @objc private func dismissKeyboard() { note.resignFirstResponder() }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}
