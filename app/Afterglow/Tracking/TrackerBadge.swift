import AfterglowPoseSeam
import Metal
import SwiftUI
import simd

/// Where the own tracker's health pill hangs and how big its type is (the angles are computed,
/// as RecordingBadge's are): small, low and to the left, so it never sits where the REC pill or
/// what is looked at is.
enum TrackerBadgeLayout {
    static let pixelWidth = 560, pixelHeight = 150
    static let widthMeters = 0.26
    static let fontPoints = 96.0
    static let distance = 1.0
    /// Below and left of straight ahead: about 13 degrees down, 12 degrees left.
    static let dropMeters = 0.23
    static let leftMeters = 0.21
    /// How tall the type looks from the head, degrees (the app's floor for text in the lens is 2.5).
    static var textDegrees: Double { atan(fontPoints * widthMeters / Double(pixelWidth) / distance) * 180 / .pi }
}

/// The own tracker's health, shown while it is the pose source: a light and one word. It hangs
/// in front of the head (it follows it) and never takes layout space; it is drawn only while the
/// own tracker runs, so ARKit and the 3DoF source never show it.
@MainActor
final class TrackerBadge {
    let panel: ScenePanel
    private var key = ""

    init(device: MTLDevice) {
        panel = ScenePanel(device: device, pixelWidth: TrackerBadgeLayout.pixelWidth, pixelHeight: TrackerBadgeLayout.pixelHeight)
        panel.pane.widthMeters = Float(TrackerBadgeLayout.widthMeters)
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
            HStack(spacing: 24) {
                Circle().fill(color).frame(width: 52, height: 52)
                Text(TrackerBadge.text(state))
                    .font(.system(size: CGFloat(TrackerBadgeLayout.fontPoints), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .padding(.horizontal, 36)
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
