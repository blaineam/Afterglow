import AfterglowPlus
import MillerSuite
import SwiftUI

/// The plans, on the phone's own screen (landscape, like the app): what Plus holds as pictures on
/// the left, and on the right Afterglow's three plans with Player Won and Ultimate under them. The
/// screen is the shared one (`SuiteShowcaseView`); what it shows is in PaywallContent.swift and what
/// it sells in PlusShowcaseStore.swift. Every price is the App Store's.
struct PlusPaywall: View {
    @ObservedObject var plus: Plus = .shared
    @State private var store = PlusShowcaseStore.forThisRun()

    var body: some View {
        SuiteShowcaseView(store: store, content: .afterglowXr(asked: plus.asked, thanks: Self.thanks(paid: plus.isPaid, standing: plus.standing)),
                          style: .afterglowXr, focus: Self.focus) { _ in
            // The purchase opened everything: back to the app. Otherwise the rest is still for sale.
            if plus.isPaid { plus.plansShown = false }
        }
        .preferredColorScheme(.dark)
        // Bought, renewed or over elsewhere while the screen is up.
        .onChange(of: plus.standing) { Task { await store.lookAtWhatIsOwned() } }
    }

    /// The plan selected to begin with is Afterglow's own yearly one, since each lock opens with any of the three.
    private static var focus: String? {
        #if DEBUG
        return PlusCapture.product
        #else
        return nil
        #endif
    }

    /// In place of what is free for everyone: a word to those who have Plus, or who had it all before there was a Plus.
    static func thanks(paid: Bool, standing: PlusStanding) -> String? {
        if paid { return String(localized: "You have Afterglow Plus. Thank you!") }
        if PlusOwned.hadItAll(standing) { return String(localized: "You had Afterglow before Plus, so everything you had stays yours. Thank you!") }
        return nil
    }
}
