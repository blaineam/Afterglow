import AfterglowPlus
import Metal
import SwiftUI

/// Afterglow Plus inside the viewer: what it holds, what the wearer has, and a button that asks for
/// the plans. Nothing is bought in here. The button only remembers the wish, whatever is running
/// goes on, and the plans open on the phone's screen once it is out of the viewer.
///
/// When a fourth WebXR experience in a week was asked for, the window shows the week's three first,
/// each of which can be swapped for the new one.
@MainActor
final class PlusWindow {
    static let pixels = CGSize(width: 1600, height: 1240)
    static let aspect = Float(pixels.width / pixels.height)

    enum Page: Equatable { case features(PlusFeature?), experiences }
    let panel: ScenePanel
    private(set) var page = Page.features(nil)
    private let plus: Plus
    /// Closes the window.
    var onClose: (() -> Void)?
    /// The week's place went to the new experience: its page can be asked again.
    var onSwapped: ((String) -> Void)?
    /// The phone is in the hand, not the viewer: the plans open at once.
    var phoneView: () -> Bool = { false }

    init(device: MTLDevice, plus: Plus) {
        self.plus = plus
        panel = ScenePanel(device: device, pixelWidth: Int(Self.pixels.width), pixelHeight: Int(Self.pixels.height))
        layout()
    }

    convenience init(device: MTLDevice) { self.init(device: device, plus: .shared) }

    /// What to show: the feature that was asked for first, or the week's experiences when they are full.
    func show(_ feature: PlusFeature?) {
        page = feature == .unlimitedExperiences && plus.waitingExperience != nil ? .experiences : .features(feature)
        layout()
    }

    private static func y(_ pixel: CGFloat) -> CGFloat { pixel / pixels.height }

    func layout() {
        if page == .experiences, plus.waitingExperience == nil || plus.allows(.unlimitedExperiences) { page = .features(.unlimitedExperiences) }
        switch page {
        case .features(let asked): layoutFeatures(asked)
        case .experiences: layoutExperiences()
        }
    }

    /// The bottom of both pages: how buying works, and the two buttons.
    private func footer(_ buttons: inout [ScenePanel.Button]) {
        let waiting = plus.handoff.waiting
        let note = waiting ? String(localized: "Carry on. The plans open when you take the phone out of the viewer.")
            : String(localized: "Plans are bought on your phone, outside the viewer.")
        buttons.append(.init(id: "note", rect: CGRect(x: 0.04, y: Self.y(1010), width: 0.92, height: Self.y(84)), label: note, style: .label, accent: waiting, lines: 1, fontPoints: 56))
        let see = phoneView() ? String(localized: "See the plans") : waiting ? String(localized: "We'll show you the plans") : String(localized: "See the plans after VR")
        buttons.append(.init(id: "plans", rect: CGRect(x: 0.03, y: Self.y(1100), width: 0.64, height: Self.y(124)), label: see, wide: true, icon: waiting ? "checkmark" : "sparkles", style: .pill, accent: true))
        buttons.append(.init(id: "later", rect: CGRect(x: 0.69, y: Self.y(1100), width: 0.28, height: Self.y(124)), label: waiting ? String(localized: "Close") : String(localized: "Not now"), wide: true, style: .pill))
    }

    private func layoutFeatures(_ asked: PlusFeature?) {
        var b: [ScenePanel.Button] = []
        let paid = plus.isPaid
        let heading = asked.map { paid ? $0.title : String(localized: "\($0.title) is part of Plus") }
            ?? (paid ? String(localized: "You have Afterglow Plus. Thank you!") : String(localized: "More of everything in Afterglow"))
        b.append(.init(id: "heading", rect: CGRect(x: 0.04, y: Self.y(130), width: 0.92, height: Self.y(90)), label: heading, style: .label, accent: true, lines: 1, fontPoints: 66))
        b.append(.init(id: "detail", rect: CGRect(x: 0.04, y: Self.y(222), width: 0.92, height: Self.y(144)),
                       label: asked?.detail ?? String(localized: "Look at a feature and select it to see what it does."), style: .label, lines: 2, fontPoints: 58))
        // Every feature on sale, two across: a tick when the wearer has it, a lock when not.
        for (i, feature) in PlusFeature.offered.enumerated() {
            let has = plus.allows(feature)
            b.append(.init(id: "feature:\(feature.rawValue)", rect: CGRect(x: 0.03 + CGFloat(i % 2) * 0.475, y: Self.y(390 + CGFloat(i / 2) * 150), width: 0.465, height: Self.y(142)),
                           label: feature.title, wide: true, icon: has ? "checkmark.circle.fill" : "lock.fill", style: .pill, accent: feature == asked))
        }
        if paid {
            b.append(.init(id: "later", rect: CGRect(x: 0.69, y: Self.y(1100), width: 0.28, height: Self.y(124)), label: String(localized: "Close"), wide: true, style: .pill, accent: true))
        } else {
            footer(&b)
        }
        panel.set(buttons: b, version: "plus|\(asked?.rawValue ?? "")|\(plus.isPaid)|\(PlusFeature.offered.map { plus.allows($0) ? "1" : "0" }.joined())|\(plus.handoff.waiting)|\(phoneView())")
    }

    private func layoutExperiences() {
        var b: [ScenePanel.Button] = []
        let held = plus.heldExperiences
        let waiting = plus.waitingExperience?.title ?? ""
        b.append(.init(id: "heading", rect: CGRect(x: 0.04, y: Self.y(130), width: 0.92, height: Self.y(90)),
                       label: String(localized: "You have your \(ExperienceAllowance.freePerWeek) WebXR experiences this week"), style: .label, accent: true, lines: 1, fontPoints: 66))
        b.append(.init(id: "detail", rect: CGRect(x: 0.04, y: Self.y(222), width: 0.92, height: Self.y(144)),
                       label: String(localized: "Pick one to swap for \(waiting), or get Plus for as many as you like."), style: .label, lines: 2, fontPoints: 58))
        for (i, one) in held.enumerated() {
            b.append(.init(id: "swap:\(i)", rect: CGRect(x: 0.03, y: Self.y(390 + CGFloat(i) * 150), width: 0.94, height: Self.y(142)),
                           label: one.title, wide: true, icon: "arrow.triangle.2.circlepath", style: .row, value: String(localized: "Swap")))
        }
        if let renews = plus.allowanceRenews {
            b.append(.init(id: "renews", rect: CGRect(x: 0.04, y: Self.y(860), width: 0.92, height: Self.y(100)),
                           label: String(localized: "A new week starts \(renews.formatted(date: .abbreviated, time: .omitted))."), style: .label, lines: 1, fontPoints: 56))
        }
        footer(&b)
        panel.set(buttons: b, version: "plus3|\(held.map(\.id).joined())|\(waiting)|\(plus.handoff.waiting)|\(phoneView())")
    }

    func press(_ id: String) {
        switch id {
        case "plans":
            if case .features(let asked) = page { plus.askForPlans(about: asked) } else { plus.askForPlans(about: .unlimitedExperiences) }
        case "later":
            onClose?()
        default:
            if id.hasPrefix("feature:"), let feature = PlusFeature(rawValue: String(id.dropFirst(8))) { page = .features(feature) }
            if id.hasPrefix("swap:"), let i = Int(id.dropFirst(5)), plus.heldExperiences.indices.contains(i) {
                let name = plus.waitingExperience?.title ?? ""
                if plus.swapExperience(out: plus.heldExperiences[i].id) { onSwapped?(name); onClose?(); return }
            }
        }
        layout()
    }

    func render() {
        panel.render(ButtonsView(size: Self.pixels, buttons: panel.buttons, hovered: panel.hovered, title: "Afterglow Plus", titleHighlight: false))
    }
}
