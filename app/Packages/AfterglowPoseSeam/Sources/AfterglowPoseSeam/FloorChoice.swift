// SPDX-License-Identifier: AGPL-3.0-or-later

/// The floor's height, chosen from level surfaces or downward rays: the rule `RoomModel` used
/// inline, lifted out unchanged as pure functions (plan M1) so any pose source's surfaces can use
/// it and it can be tested on the host. World y is up, metres.
public enum FloorChoice {
    /// One plane the room tracker found.
    public struct Plane: Sendable, Equatable {
        public var centreY: Float
        /// Full width and depth (not half extents), so the area is their product.
        public var width: Float
        public var depth: Float
        public var isHorizontal: Bool
        /// "floor", "table", "seat", "ceiling", "wall", ... ("surface" when unclassified).
        public var classification: String
        public init(centreY: Float, width: Float, depth: Float, isHorizontal: Bool, classification: String) {
            self.centreY = centreY
            self.width = width
            self.depth = depth
            self.isHorizontal = isHorizontal
            self.classification = classification
        }
        public var area: Float { width * depth }
    }

    public enum Reason: Sendable, Equatable {
        /// A plane the tracker labels floor, of this area in square metres.
        case labelledFloor(area: Float)
        /// The lowest large level plane well below the head.
        case lowestLargeLevelPlane
    }

    public static let minLabelledArea: Float = 0.3
    public static let minFallbackArea: Float = 1.0
    /// Level surfaces count only this far below the head (tables and floors both).
    public static let levelBelowHead: Float = 0.3
    /// The unlabelled fallback must be this far below the head (not a table).
    public static let fallbackBelowHead: Float = 0.9
    /// A ray-down estimate must be this far below the head, and is kept this long.
    public static let rayBelowHead: Float = 0.7
    public static let rayWindowSeconds = 10.0

    /// The floor among the planes. A level plane labelled floor of at least 0.3 m2 wins, the
    /// largest such (stairs and a sunken step are floor too); failing that, the lowest level plane
    /// of at least 1.0 m2 at least 0.9 m below the head that is not a table or a seat. Ceilings and
    /// anything less than 0.3 m below the head are never the floor. Nil when none qualifies.
    public static func fromPlanes(_ planes: [Plane], headY: Float) -> (y: Float, reason: Reason)? {
        let level = planes.filter { $0.isHorizontal && $0.classification != "ceiling" && $0.centreY < headY - levelBelowHead }
        if let labelled = level.filter({ $0.classification == "floor" && $0.area >= minLabelledArea }).max(by: { $0.area < $1.area }) {
            return (labelled.centreY, .labelledFloor(area: labelled.area))
        }
        let fallback = level.filter {
            $0.classification != "table" && $0.classification != "seat" && $0.area >= minFallbackArea && $0.centreY < headY - fallbackBelowHead
        }.map(\.centreY).min()
        return fallback.map { ($0, .lowestLargeLevelPlane) }
    }

    /// Ray-down estimates, kept for ten seconds: drops those older than ten seconds before `now`
    /// from `estimates` (in place) and returns the lowest remaining one at least 0.7 m below the
    /// head, or nil.
    public static func fromRays(_ estimates: inout [(y: Float, time: Double)], headY: Float, now: Double) -> Float? {
        estimates.removeAll { now - $0.time > rayWindowSeconds }
        return estimates.filter { headY - $0.y > rayBelowHead }.map(\.y).min()
    }
}
