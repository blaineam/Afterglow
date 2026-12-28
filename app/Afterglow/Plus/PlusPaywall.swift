import AfterglowPlus
import MillerSuite
import StoreKit
import SwiftUI

/// The plans, on the phone's own screen (landscape, like the app): what Plus holds on the left,
/// Afterglow's three plans on the right, and under them Player Won and Miller Ultimate when they
/// are on sale here. Every price is the App Store's.
struct PlusPaywall: View {
    @ObservedObject var plus: Plus = .shared
    @State private var model = SuitePaywallModel(bundleID: PlusProducts.bundleID, family: .game, lifetimeProductID: PlusProducts.lifetime,
                                                 ownSubscriptionIDs: PlusProducts.subscriptions, ownName: "Afterglow Plus")

    private static let terms = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    private static let privacy = URL(string: "https://wemiller.com/privacy/")!
    private static let accent = LinearGradient(colors: [Color(red: 1, green: 0.3, blue: 0.75), Color(red: 0.54, green: 0.3, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [Color(red: 0.16, green: 0.1, blue: 0.3), Color(red: 0.04, green: 0.02, blue: 0.09)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            HStack(alignment: .top, spacing: 28) {
                ScrollView { features.padding(.vertical, 20) }.frame(maxWidth: .infinity)
                VStack(spacing: 0) {
                    ScrollView { plans.padding(.top, 52).padding(.bottom, 10) }
                    buy
                }
                .frame(maxWidth: 400)
            }
            .padding(.horizontal, 24)
            Button { plus.plansShown = false } label: {
                Image(systemName: "xmark.circle.fill").font(.title).symbolRenderingMode(.hierarchical).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("PlusClose")
            .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .tint(.white)
        .preferredColorScheme(.dark)
        .task {
            model.onPurchased = {
                await Plus.shared.refresh()
                if Plus.shared.isPaid { Plus.shared.plansShown = false }
            }
            await model.load()
            // Afterglow's own yearly plan, rather than a bundle's, is the one marked to begin with.
            if model.plans.contains(where: { $0.id == PlusProducts.yearly }) { model.selected = PlusProducts.yearly }
        }
    }

    // MARK: What it holds

    /// The feature that was asked for comes first.
    private var ordered: [PlusFeature] {
        guard let asked = plus.asked, PlusFeature.offered.contains(asked) else { return PlusFeature.offered }
        return [asked] + PlusFeature.offered.filter { $0 != asked }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: "Afterglow Plus").font(.system(size: 34, weight: .bold, design: .rounded))
            Text(plus.isPaid ? "You have Afterglow Plus. Thank you!" : "More of everything in Afterglow").font(.headline).foregroundStyle(.white.opacity(0.75))
            ForEach(ordered, id: \.self) { feature in
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: feature.symbol).font(.title3.weight(.semibold)).frame(width: 40, height: 40)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: feature.title).font(.headline)
                        Text(verbatim: feature.detail).font(.subheadline).foregroundStyle(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Text("Paid features are optional. One person makes this app, and your support pays for new features and for keeping up with new phones.")
                .font(.footnote).foregroundStyle(.white.opacity(0.6)).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: The plans

    private var own: [SuitePaywallModel.Plan] { model.plans.filter { $0.tier == nil }.sorted { $0.kind.rawValue < $1.kind.rawValue } }
    private var bundles: [SuitePaywallModel.Plan] { model.plans.filter { $0.tier != nil } }

    private var plans: some View {
        VStack(spacing: 10) {
            ForEach(own) { row($0) }
            if !bundles.isEmpty {
                Text("Or with my other apps").font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.7)).padding(.top, 8)
                ForEach(bundles) { row($0) }
            }
            if model.plans.isEmpty && model.busy { ProgressView().padding(40) }
            if let message = model.message { Text(verbatim: Self.localized(message)).font(.footnote).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center) }
        }
    }

    private func row(_ plan: SuitePaywallModel.Plan) -> some View {
        let selected = model.selected == plan.id
        return Button { model.selected = plan.id } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(verbatim: Self.name(plan)).font(.headline)
                        if let percent = model.savings(for: plan) {
                            Text("Save \(percent)%").font(.caption2.weight(.bold)).padding(.horizontal, 7).padding(.vertical, 2).background(Self.accent, in: Capsule())
                        }
                    }
                    Text(verbatim: Self.detail(plan)).font(.caption).foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 4)
                Text(verbatim: plan.displayPrice).font(.title3.weight(.bold))
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? .white : .white.opacity(0.4)).accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(.white.opacity(selected ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? AnyShapeStyle(Self.accent) : AnyShapeStyle(.white.opacity(0.18)), lineWidth: selected ? 2.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(plan.id)
    }

    private var buy: some View {
        VStack(spacing: 6) {
            Button { Task { await model.buySelected() } } label: {
                Text(verbatim: buttonTitle).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 13).background(Self.accent, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain).disabled(model.busy || model.selectedPlan == nil).opacity(model.busy || model.selectedPlan == nil ? 0.5 : 1)
            .accessibilityIdentifier("PlusBuy")
            if !bundles.isEmpty {
                Text("Bought Player Won or Miller Ultimate in another app? Open that app once, then come back here.")
                    .font(.caption2).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            if let line = renewal {
                Text(verbatim: line).font(.caption2).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                Button("Restore") { Task { await model.restore() } }.disabled(model.busy)
                if SuiteOfferCode.isSupported { Button("Redeem a code") { Task { await SuiteOfferCode.present() } } }
                Link("Terms", destination: Self.terms)
                Link("Privacy", destination: Self.privacy)
            }
            .font(.caption).foregroundStyle(.white.opacity(0.75)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(.top, 8).padding(.bottom, 10)
    }

    private var buttonTitle: String {
        guard let plan = model.selectedPlan else { return String(localized: "Get Plus") }
        if plan.kind == .lifetime { return String(localized: "Unlock for good") }
        if let days = plan.trialDays { return String(localized: "Try \(days) days free") }
        return String(localized: "Subscribe")
    }

    /// The price, that it renews, and where to cancel.
    private var renewal: String? {
        guard let plan = model.selectedPlan, plan.kind != .lifetime else { return nil }
        return SuiteCopy.renewalLine(period: plan.kind == .yearly ? .year : .month, trialDays: plan.trialDays, price: plan.displayPrice)
    }

    static func name(_ plan: SuitePaywallModel.Plan) -> String { name(tier: plan.tier, kind: plan.kind) }
    static func name(tier: SuiteTier?, kind: SuitePaywallModel.Kind) -> String {
        let period = switch kind {
        case .monthly: String(localized: "Monthly")
        case .yearly: String(localized: "Yearly")
        case .lifetime: String(localized: "Lifetime")
        }
        guard let tier else { return period }
        let bundle = tier == .playerWon ? "Player Won" : tier == .suite ? "Miller Suite" : "Miller Ultimate"
        return "\(bundle) \(period)"
    }

    private static func detail(_ plan: SuitePaywallModel.Plan) -> String {
        switch (plan.tier, plan.kind) {
        case (nil, .lifetime): String(localized: "One payment, yours for good")
        case (nil, .yearly): plan.trialDays.map { String(localized: "\($0) days free, then yearly") } ?? String(localized: "Billed yearly")
        case (nil, .monthly): plan.trialDays.map { String(localized: "\($0) days free, then monthly") } ?? String(localized: "Billed monthly")
        case (.playerWon?, _): String(localized: "Afterglow Plus and every game")
        default: String(localized: "Afterglow Plus and every app and game")
        }
    }

    /// The shared code's messages, in the app's language.
    static func localized(_ message: String) -> String {
        switch message {
        case "Purchases are not available right now.": String(localized: "Purchases are not available right now.")
        case "Could not reach the App Store. Try again later.": String(localized: "Could not reach the App Store. Try again later.")
        case "The purchase could not be verified.": String(localized: "The purchase could not be verified.")
        case "The purchase is waiting for approval.": String(localized: "The purchase is waiting for approval.")
        case "The purchase did not complete.": String(localized: "The purchase did not complete.")
        case "Purchases restored.": String(localized: "Purchases restored.")
        case "Could not restore purchases.": String(localized: "Could not restore purchases.")
        default: message
        }
    }
}
