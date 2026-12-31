import AfterglowPlus
import MillerSuite
import SwiftUI

// What the plans' screen shows: its colours, pictures and words. What it sells and to whom is in PlusShowcaseStore.swift.

extension SuiteShowcaseStyle {
    static let afterglowXr = SuiteShowcaseStyle(always: .dark, SuiteTheme(background: ["#12031F", "#22083A"], surface: "#2B1147", surfaceStroke: "#493261", accent: ["#C2256E", "#7A2BE0"],
                                  textPrimary: "#ffffff", textSecondary: "#DDBFE6", titleDesign: .standard))
}

extension SuiteShowcaseContent {
    /// A row of the page and the features its pictures stand for.
    private struct Row { var features: [PlusFeature], section: Section }

    /// All that Plus holds today, and nothing that isn't built yet.
    @MainActor private static func rows() -> [Row] {
        // `from` is the width at which the wide drawing takes over from the narrow one.
        func card(_ title: String, _ detail: String, _ name: String, height: CGFloat, from: CGFloat = 520) -> Card {
            Card(title: title, detail: detail, artHeight: height, art: AnyViewBox(PaywallPicture(narrow: "Paywall-\(name)", wide: "Paywall-\(name)-wide", from: from)))
        }
        func small(_ title: String, _ detail: String, _ name: String) -> Card { card(title, detail, name, height: 168, from: 300) }

        let places = card(PlusFeature.allPlaces.title, String(localized: "The whole catalog. A few are always free."), "every-place", height: 206)
        // The Media window shows 360 pictures to everyone. What Plus adds is having one as the place around the windows.
        let own = small(String(localized: "Your own 360 pictures"), PlusFeature.ownPlaces.detail, "your-own-360-pictures")
        let webXR = small(PlusFeature.unlimitedExperiences.title, PlusFeature.unlimitedExperiences.detail, "unlimited-webxr")
        let files = card(String(localized: "Your files on a giant screen"), String(localized: "Videos and pictures from your own folders."), "your-files-on-a-giant-screen", height: 200)
        let passwords = small(PlusFeature.savedPasswords.title, String(localized: "The browser fills them in for you."), "saved-passwords")
        let lock = small(String(localized: "Keep it to yourself"), String(localized: "Lock Afterglow with a passcode."), "keep-it-to-yourself")
        // Walking around with the main camera is free, so this one keeps its exact name.
        let tracking = card(PlusFeature.ultraWideTracking.title, PlusFeature.ultraWideTracking.detail, "walk-around", height: 184)
        return [
            Row(features: [.allPlaces], section: .card(places)),
            Row(features: [.ownPlaces, .unlimitedExperiences], section: .pair(own, webXR)),
            Row(features: [.filesPlayer], section: .card(files)),
            Row(features: [.savedPasswords, .passcodeLock], section: .pair(passwords, lock)),
            Row(features: [.ultraWideTracking], section: .card(tracking)),
        ]
    }

    /// The features in the order their pictures come, with the one that was asked for in the first row.
    @MainActor static func features(asked: PlusFeature? = nil) -> [PlusFeature] { rows(asked: asked).flatMap(\.features) }
    @MainActor private static func rows(asked: PlusFeature?) -> [Row] {
        let all = rows()
        guard let asked, let at = all.firstIndex(where: { $0.features.contains(asked) }) else { return all }
        return [all[at]] + all[..<at] + all[(at + 1)...]
    }

    /// - Parameters:
    ///   - asked: the locked feature that opened the plans: its picture comes first.
    ///   - thanks: takes the place of the "free for everyone" line, for someone who has Plus or came before it.
    @MainActor static func afterglowXr(asked: PlusFeature? = nil, thanks: String? = nil) -> SuiteShowcaseContent {
        SuiteShowcaseContent(
            appName: "Afterglow XR",
            headline: String(localized: "Step into\nanywhere"),
            subheadline: String(localized: "Every place, every experience and your own pictures, all around you."),
            // The app is always on its side, so the scene's frame is wider than it is tall on every iPhone.
            hero: AnyViewBox(PaywallPicture(narrow: "Paywall-hero", wide: "Paywall-hero-wide", from: 300)),
            sections: rows(asked: asked).map(\.section),
            featured: PlusProducts.all,
            preselected: PlusProducts.yearly,
            bundlesTitle: String(localized: "Or unlock every game I make"),
            bundles: [
                .init(tier: .playerWon, title: String(localized: "Player Won"), detail: String(localized: "Afterglow and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.playerWon, own: PlusProducts.bundleID, colors: [Color(red: 1.000, green: 0.357, blue: 0.553), Color(red: 0.478, green: 0.169, blue: 0.878)]))),
                .init(tier: .ultimate, title: String(localized: "Ultimate"), detail: String(localized: "Every app and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.ultimate, own: PlusProducts.bundleID, colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.627, green: 0.169, blue: 0.878)]))),
            ],
            freeNote: thanks ?? String(localized: "Free for everyone: your room, your hands, twelve games and the browser."),
            supportNote: String(localized: "Paid features are completely optional. This is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find it useful, it is appreciated, and the app keeps working either way."),
            termsURL: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!,
            privacyURL: URL(string: "https://wemiller.com/privacy/")!)
    }
}
