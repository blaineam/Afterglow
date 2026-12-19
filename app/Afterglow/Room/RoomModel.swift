import AfterglowPoseSeam
import ARKit
import simd

/// The surfaces ARKit found: each plane anchor's mesh in world space, kept up to date from the
/// session's anchor callbacks, and the floor's height (the lowest large horizontal plane). The
/// Unity app's `RoomBoundary`, as a model the renderer draws and the environments and games read.
final class RoomModel: @unchecked Sendable {
    struct Surface {
        let id: UUID
        var transform: simd_float4x4
        var vertices: [SurfaceVertex]
        var indices: [UInt32]
        var extent: SIMD2<Float>
        var isHorizontal: Bool
        var classification: String
        var center: SIMD3<Float> { (transform * SIMD4(0, 0, 0, 1)).xyz }
    }

    private let lock = NSLock()
    private var surfaces: [UUID: Surface] = [:]
    /// The floor: a plane ARKit calls the floor, else a large level plane well below the head,
    /// else the lowest level surface a downward ray from the camera finds. Nil until one of them.
    var floorHeight: Float? { planeFloor ?? estimatedFloor }
    private var planeFloor: Float?
    private var estimatedFloor: Float?
    private var headY: Float = 0
    private var estimates: [(y: Float, time: Double)] = []
    private var lastLog: Double = 0
    private var added = 0

    var all: [Surface] {
        lock.lock(); defer { lock.unlock() }
        return Array(surfaces.values)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return surfaces.count }

    func update(_ anchors: [ARAnchor]) {
        for anchor in anchors {
            guard let plane = anchor as? ARPlaneAnchor else { continue }
            let geometry = plane.planeExtent
            let extent = SIMD2(geometry.width / 2, geometry.height / 2)
            // The plane's mesh, with each vertex's place on the plane for the marks.
            var vertices: [SurfaceVertex] = []
            vertices.reserveCapacity(plane.geometry.vertices.count)
            for v in plane.geometry.vertices {
                let world = (plane.transform * SIMD4(v, 1)).xyz
                vertices.append(SurfaceVertex(position: world, local: SIMD2(v.x, v.z), extent: extent))
            }
            let indices = Self.triangleIndices(plane.geometry.triangleIndices, vertexCount: vertices.count)
            let surface = Surface(id: plane.identifier, transform: plane.transform, vertices: vertices, indices: indices, extent: extent,
                                  isHorizontal: plane.alignment == .horizontal, classification: Self.name(plane.classification))
            lock.lock()
            if surfaces[plane.identifier] == nil { added += 1 }
            surfaces[plane.identifier] = surface
            lock.unlock()
        }
        recomputeFloor()
    }

    /// ARKit's plane triangle indices are signed 16-bit, and a negative one stopped the app here
    /// (build 7). An index is never negative, so the bits are read as unsigned; a triangle that
    /// still names a vertex the mesh lacks, or is incomplete, is left out whole.
    static func triangleIndices(_ raw: [Int16], vertexCount: Int) -> [UInt32] {
        var indices: [UInt32] = []
        indices.reserveCapacity(raw.count)
        for first in stride(from: 0, to: raw.count - 2, by: 3) {
            let triangle = raw[first..<first + 3].map { UInt32(UInt16(bitPattern: $0)) }
            if triangle.allSatisfy({ $0 < vertexCount }) { indices += triangle }
        }
        return indices
    }

    func remove(_ anchors: [ARAnchor]) {
        lock.lock()
        for anchor in anchors { surfaces[anchor.identifier] = nil }
        lock.unlock()
        recomputeFloor()
    }

    /// A synthetic room for the Simulator: a floor and a wall ahead.
    func addFake(floorY: Float) {
        func plane(id: UUID, transform: simd_float4x4, w: Float, h: Float, horizontal: Bool, name: String) -> Surface {
            let corners: [SIMD3<Float>] = [SIMD3(-w / 2, 0, -h / 2), SIMD3(w / 2, 0, -h / 2), SIMD3(w / 2, 0, h / 2), SIMD3(-w / 2, 0, h / 2)]
            let vertices = corners.map { c in SurfaceVertex(position: (transform * SIMD4(c, 1)).xyz, local: SIMD2(c.x, c.z), extent: SIMD2(w / 2, h / 2)) }
            return Surface(id: id, transform: transform, vertices: vertices, indices: [0, 1, 2, 0, 2, 3], extent: SIMD2(w / 2, h / 2), isHorizontal: horizontal, classification: name)
        }
        let floor = plane(id: UUID(), transform: simd_float4x4.translation(SIMD3(0, floorY, -1)), w: 4, h: 4, horizontal: true, name: "floor")
        var wallTransform = simd_float4x4(simd_quatf(angle: .pi / 2, axis: SIMD3(1, 0, 0)))
        wallTransform.columns.3 = SIMD4(0, floorY + 1.3, -2.5, 1)
        let wall = plane(id: UUID(), transform: wallTransform, w: 4, h: 2.6, horizontal: false, name: "wall")
        lock.lock()
        surfaces[floor.id] = floor
        surfaces[wall.id] = wall
        lock.unlock()
        recomputeFloor()
        log("[Room] Fake floor and wall added for the desk")
    }

    /// The head's height, for telling a floor from a table.
    func noteHead(_ position: SIMD3<Float>) { headY = position.y }

    /// A level surface straight below the camera (an ARKit raycast against estimated planes): the
    /// lowest of the last ten seconds' that is at least 70 cm below the head stands in for the
    /// floor until a plane is found.
    func noteFloorEstimate(_ y: Float, time: Double) {
        estimates.append((y, time))
        let lowest = FloorChoice.fromRays(&estimates, headY: headY, now: time)
        if let lowest, estimatedFloor == nil || abs(lowest - estimatedFloor!) > 0.03 {
            estimatedFloor = lowest
            if planeFloor == nil { log(String(format: "[Room] Floor estimated at %.2f m from a ray down (no floor plane yet)", lowest)) }
        }
    }

    /// The floor among the planes (owner, 2026-11-08: the floor was drawn far above the real
    /// one). A plane ARKit classifies as floor wins, the largest such, since stairs and a sunken
    /// step are floor too; failing that, the lowest large level plane at least 90 cm below the
    /// head, never a table, a seat or a ceiling.
    private func recomputeFloor() {
        lock.lock()
        let planes = surfaces.values.map {
            FloorChoice.Plane(centreY: $0.center.y, width: $0.extent.x * 2, depth: $0.extent.y * 2,
                              isHorizontal: $0.isHorizontal, classification: $0.classification)
        }
        lock.unlock()
        // The rule itself is FloorChoice.fromPlanes (AfterglowPoseSeam), where the host tests pin it.
        let choice = FloorChoice.fromPlanes(planes, headY: headY)
        if let choice, planeFloor == nil || abs(choice.y - planeFloor!) > 0.02 {
            planeFloor = choice.y
            let what: String
            switch choice.reason {
            case .labelledFloor(let area): what = String(format: "a floor plane of %.1f m²", area)
            case .lowestLargeLevelPlane: what = "the lowest large level plane"
            }
            log(String(format: "[Room] Floor at %.2f m (%@, head at %.2f m)", choice.y, what, headY))
        }
    }

    func logStatus(now: Double) {
        guard now - lastLog >= 5 else { return }
        lastLog = now
        lock.lock()
        let n = surfaces.count
        let horizontal = surfaces.values.filter(\.isHorizontal).count
        let names = Dictionary(grouping: surfaces.values, by: \.classification).mapValues(\.count)
        lock.unlock()
        if n > 0 {
            log("[Room] \(n) surfaces (\(horizontal) horizontal): " + names.map { "\($0.value) \($0.key)" }.sorted().joined(separator: ", ") +
                (floorHeight.map { String(format: ", floor %.2f m", $0) } ?? ""))
        }
    }

    private static func name(_ c: ARPlaneAnchor.Classification) -> String {
        switch c {
        case .wall: return "wall"
        case .floor: return "floor"
        case .ceiling: return "ceiling"
        case .table: return "table"
        case .seat: return "seat"
        case .door: return "door"
        case .window: return "window"
        case .none: return "surface"
        @unknown default: return "surface"
        }
    }
}
