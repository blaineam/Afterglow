import Foundation

/// Without Plus, a week holds three different WebXR experiences. Going back to one of the three
/// costs nothing, and any of them can be swapped out for another at any time. A week starts with
/// the first experience opened and ends seven days later, when the three places are empty again.
public struct ExperienceAllowance: Codable, Equatable, Sendable {
    public static let freePerWeek = 3
    static let week: TimeInterval = 7 * 86_400

    public struct Held: Codable, Equatable, Sendable, Identifiable {
        public var id: String      // ExperienceKey
        public var title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
    }

    public private(set) var started: Date?
    private var kept: [Held] = []

    public init() {}

    public enum Decision: Equatable, Sendable {
        /// Already one of this week's.
        case again
        /// A new one, with room for it.
        case new
        /// The week's three are taken by others: swap one of them, or Plus.
        case full
    }

    private func current(_ now: Date) -> Bool {
        guard let started else { return false }
        return now.timeIntervalSince(started) < Self.week
    }

    /// This week's experiences, oldest first.
    public func held(at now: Date) -> [Held] { current(now) ? kept : [] }

    /// When the three places empty, while any is taken.
    public func renews(at now: Date) -> Date? { held(at: now).isEmpty ? nil : started?.addingTimeInterval(Self.week) }

    public func decide(_ id: String, at now: Date) -> Decision {
        let held = held(at: now)
        if held.contains(where: { $0.id == id }) { return .again }
        return held.count < Self.freePerWeek ? .new : .full
    }

    /// Counts an experience. False, and nothing counted, when the week is full.
    @discardableResult
    public mutating func use(_ experience: Held, at now: Date) -> Bool {
        switch decide(experience.id, at: now) {
        case .again: return true
        case .full: return false
        case .new:
            if !current(now) { started = now; kept = [] }
            kept.append(experience)
            return true
        }
    }

    /// Gives one of this week's places to another experience.
    @discardableResult
    public mutating func swap(out: String, for experience: Held, at now: Date) -> Bool {
        guard current(now), let i = kept.firstIndex(where: { $0.id == out }) else { return use(experience, at: now) }
        kept.remove(at: i)
        return use(experience, at: now)
    }

    private static let key = "plus.experiences"

    public static func load(from defaults: UserDefaults) -> ExperienceAllowance {
        guard let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(ExperienceAllowance.self, from: data) else { return ExperienceAllowance() }
        return saved
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
