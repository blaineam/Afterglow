import AfterglowPlus
import Foundation

/// Each feature's words and symbol, for the headset's window and the plans on the phone.
extension PlusFeature {
    var title: String {
        switch self {
        case .ultraWideTracking: String(localized: "Ultra-wide 6DoF tracking")
        case .unlimitedExperiences: String(localized: "Unlimited WebXR")
        case .savedPasswords: String(localized: "Saved passwords")
        case .passcodeLock: String(localized: "Passcode lock")
        case .filesPlayer: String(localized: "Files player")
        case .allPlaces: String(localized: "Every place")
        case .ownPlaces: String(localized: "Your own places")
        case .gameStreaming: String(localized: "Game streaming")
        case .protectedVideo: String(localized: "Streaming services")
        }
    }

    var detail: String {
        switch self {
        case .ultraWideTracking: String(localized: "Walk around with the ultra-wide camera's wider view. Experimental.")
        case .unlimitedExperiences: String(localized: "Open as many WebXR experiences as you like. Without Plus, \(ExperienceAllowance.freePerWeek) different ones a week.")
        case .savedPasswords: String(localized: "The browser saves your logins on this iPhone and fills them in.")
        case .passcodeLock: String(localized: "A six-digit passcode keeps Afterglow to yourself.")
        case .filesPlayer: String(localized: "Play the videos and pictures in your own files and folders.")
        case .allPlaces: String(localized: "The full catalog of places. A few are always free.")
        case .ownPlaces: String(localized: "Use your own 360 pictures as the world around you.")
        case .gameStreaming: String(localized: "Play your computer's games on a giant screen, with a controller.")
        case .protectedVideo: String(localized: "Watch your streaming services on a giant screen.")
        }
    }

    var symbol: String {
        switch self {
        case .ultraWideTracking: "move.3d"
        case .unlimitedExperiences: "infinity"
        case .savedPasswords: "key.fill"
        case .passcodeLock: "lock.fill"
        case .filesPlayer: "folder.fill"
        case .allPlaces: "mountain.2.fill"
        case .ownPlaces: "pano.fill"
        case .gameStreaming: "gamecontroller.fill"
        case .protectedVideo: "play.tv.fill"
        }
    }
}
