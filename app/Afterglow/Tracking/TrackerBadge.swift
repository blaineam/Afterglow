import AfterglowPoseSeam
import Metal
import SwiftUI
import UIKit
import simd

/// Where the own tracker's health pill hangs and how big its type is (the angles are computed,
/// as RecordingBadge's are): small, low and to the left, so it never sits where the REC pill or
/// what is looked at is.
enum TrackerBadgeLayout {
    /// The narrowest pill; it grows with the widest word of the language (see `pixelWidth(for:)`).
    static let minPixelWidth = 560, pixelHeight = 150
    /// Metres per panel pixel: fixed, so the type's angle never depends on the word's length.
    static let metersPerPixel = 0.26 / 560
    static let fontPoints = 96.0
    static let horizontalPadding = 36.0, dotSize = 52.0, spacing = 24.0
    /// The panel width that fits every state's word at full size (no shrinking: shrunk type would
    /// fall under the 2.5 degree floor), measured with the pill's own font in this language.
    static func pixelWidth(for words: [String]) -> Int {
        let base = UIFont.systemFont(ofSize: CGFloat(fontPoints), weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: CGFloat(fontPoints)) } ?? base
        let widest = words.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let need = 2 * horizontalPadding + dotSize + spacing + Double(widest.rounded(.up)) + 8
        return max(minPixelWidth, Int(need.rounded(.up)))
    }
    static let distance = 1.0
    /// Below and left of straight ahead: about 13 degrees down, 12 degrees left.
    static let dropMeters = 0.23
    static let leftMeters = 0.21
    /// How tall the type looks from the head, degrees (the app's floor for text in the lens is 2.5),
    /// whatever the pill's width.
    static var textDegrees: Double { atan(fontPoints * metersPerPixel / distance) * 180 / .pi }
}

/// The own tracker's health, shown while it is the pose source: a light and one word. It hangs
/// in front of the head (it follows it) and never takes layout space; it is drawn only while the
/// own tracker runs, so ARKit and the 3DoF source never show it.
@MainActor
final class TrackerBadge {
    let panel: ScenePanel
    private var key = ""

    init(device: MTLDevice) {
        let width = TrackerBadgeLayout.pixelWidth(for: TrackerBadgeState.allCases.map(Self.text))
        panel = ScenePanel(device: device, pixelWidth: width, pixelHeight: TrackerBadgeLayout.pixelHeight)
        panel.pane.widthMeters = Float(Double(width) * TrackerBadgeLayout.metersPerPixel)
    }

    /// Every frame while the own tracker runs: redraws only when the state changed, and hangs the
    /// pill in front of the head.
    func tick(state: TrackerBadgeState, head: simd_float4x4) {
        let k = "\(state.rawValue)"
        if k != key {
            key = k
            panel.set(buttons: [], version: k)
            panel.render(TrackerBadgeView(state: state))
        }
        let position = head.columns.3.xyz, right = head.columns.0.xyz, up = head.columns.1.xyz, forward = -head.columns.2.xyz
        panel.pane.centre = position + forward * Float(TrackerBadgeLayout.distance) - up * Float(TrackerBadgeLayout.dropMeters)
            - right * Float(TrackerBadgeLayout.leftMeters)
        panel.pane.right = right
        panel.pane.up = up
    }

    var texture: MTLTexture? { panel.texture }

    static func text(_ state: TrackerBadgeState) -> String {
        switch state {
        case .tracking: return String(localized: "6DoF", comment: "Own tracker health pill: the tracker's own 6DoF pose is shown")
        case .starting: return String(localized: "Starting", comment: "Own tracker health pill: starting up, rotation only for now")
        case .limited: return String(localized: "Limited", comment: "Own tracker health pill: tracking is poor, rotation only for now")
        case .lost: return String(localized: "Lost", comment: "Own tracker health pill: the tracker lost track and starts over")
        case .noCamera: return String(localized: "No camera", comment: "Own tracker health pill: no camera image has arrived")
        }
    }
}

struct TrackerBadgeView: View {
    let state: TrackerBadgeState

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 75, style: .continuous)
                .fill(Color.black.opacity(0.55))
                .overlay(RoundedRectangle(cornerRadius: 75, style: .continuous).strokeBorder(Color.white.opacity(0.3), lineWidth: 4))
            HStack(spacing: CGFloat(TrackerBadgeLayout.spacing)) {
                Circle().fill(color).frame(width: CGFloat(TrackerBadgeLayout.dotSize), height: CGFloat(TrackerBadgeLayout.dotSize))
                Text(TrackerBadge.text(state))
                    .font(.system(size: CGFloat(TrackerBadgeLayout.fontPoints), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, CGFloat(TrackerBadgeLayout.horizontalPadding))
        }
    }

    /// Green while the tracker's 6DoF pose is shown, blue while it falls back to 3DoF, red when
    /// lost or without a camera (never yellow).
    private var color: Color {
        switch state.light {
        case 2: return Color(red: 0.2, green: 0.85, blue: 0.45)
        case 1: return Color(red: 0.35, green: 0.65, blue: 1.0)
        default: return Color(red: 1.0, green: 0.25, blue: 0.3)
        }
    }
}

/// The small pill that shows a tracker recording is running (the person switched recording on):
/// a red dot, the elapsed time, and a camera glyph while images are being recorded. It hangs in
/// front of the head (below and to the right, mirroring the status pill), takes no layout space,
/// and is drawn for as long as a recording runs, whatever the status pill's setting says.
@MainActor
final class TrackerRecordPill {
    let panel: ScenePanel
    private var key = ""
    static let iconExtra = 100

    init(device: MTLDevice) {
        let width = TrackerBadgeLayout.pixelWidth(for: [String(localized: "REC \("88:88")")]) + Self.iconExtra
        panel = ScenePanel(device: device, pixelWidth: width, pixelHeight: TrackerBadgeLayout.pixelHeight)
        panel.pane.widthMeters = Float(Double(width) * TrackerBadgeLayout.metersPerPixel)
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return "\(s / 60):" + (s % 60 < 10 ? "0" : "") + "\(s % 60)"
    }

    func tick(seconds: Double, images: Bool, head: simd_float4x4) {
        let clock = Self.clock(seconds)
        let k = "\(clock)|\(images)"
        if k != key {
            key = k
            panel.set(buttons: [], version: k)
            panel.render(TrackerRecordPillView(clock: clock, images: images))
        }
        let position = head.columns.3.xyz, right = head.columns.0.xyz, up = head.columns.1.xyz, forward = -head.columns.2.xyz
        panel.pane.centre = position + forward * Float(TrackerBadgeLayout.distance) - up * Float(TrackerBadgeLayout.dropMeters)
            + right * Float(TrackerBadgeLayout.leftMeters)
        panel.pane.right = right
        panel.pane.up = up
    }

    var texture: MTLTexture? { panel.texture }
}

struct TrackerRecordPillView: View {
    let clock: String
    let images: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 75, style: .continuous)
                .fill(Color.black.opacity(0.55))
                .overlay(RoundedRectangle(cornerRadius: 75, style: .continuous).strokeBorder(Color.white.opacity(0.3), lineWidth: 4))
            HStack(spacing: CGFloat(TrackerBadgeLayout.spacing)) {
                Circle().fill(Color(red: 1.0, green: 0.25, blue: 0.3)).frame(width: CGFloat(TrackerBadgeLayout.dotSize), height: CGFloat(TrackerBadgeLayout.dotSize))
                Text(String(localized: "REC \(clock)"))
                    .font(.system(size: CGFloat(TrackerBadgeLayout.fontPoints), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                if images {
                    Image(systemName: "camera.fill")
                        .font(.system(size: CGFloat(TrackerBadgeLayout.fontPoints) * 0.8, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, CGFloat(TrackerBadgeLayout.horizontalPadding))
        }
    }
}
