import Foundation
import simd

/// Where vegetation may grow. The city builder registers every grass parcel,
/// planter bed and tree pit it builds, plus exclusions (roads, zebras, the
/// pedestrian walking lanes, corner landings). Every palm and shrub is checked
/// before it's placed: its whole footprint must sit inside a parcel that allows
/// that kind of plant and clear of every exclusion. Anything else is dropped and
/// counted, so no layout change can put a bush back on the asphalt or the sidewalk.
struct VegetationZones {
    enum Kind {
        case palm
        case shrub
    }

    /// Axis-aligned rectangle on the ground plane (x, z).
    struct Rect {
        var min: SIMD2<Float>
        var max: SIMD2<Float>

        init(center: SIMD2<Float>, size: SIMD2<Float>) {
            min = center - size / 2
            max = center + size / 2
        }

        /// The whole circle lies inside.
        func contains(_ c: SIMD2<Float>, radius r: Float) -> Bool {
            c.x - r >= min.x && c.x + r <= max.x && c.y - r >= min.y && c.y + r <= max.y
        }

        /// The circle touches the rectangle.
        func intersects(_ c: SIMD2<Float>, radius r: Float) -> Bool {
            let nearest = simd_clamp(c, min, max)
            return simd_length_squared(c - nearest) < r * r
        }
    }

    private struct Parcel {
        var rect: Rect
        var palms: Bool
        var shrubs: Bool
    }

    private var parcels: [Parcel] = []
    private var exclusions: [Rect] = []
    private(set) var rejected = 0
    private(set) var accepted = 0

    mutating func addParcel(center: SIMD3<Float>, size: SIMD2<Float>, palms: Bool, shrubs: Bool) {
        parcels.append(Parcel(rect: Rect(center: SIMD2<Float>(center.x, center.z), size: size),
                              palms: palms, shrubs: shrubs))
    }

    mutating func addExclusion(center: SIMD3<Float>, size: SIMD2<Float>) {
        exclusions.append(Rect(center: SIMD2<Float>(center.x, center.z), size: size))
    }

    /// True (and counted as accepted) if a plant of `kind` with footprint `radius`
    /// may stand at `position`; otherwise counted as rejected.
    mutating func allows(_ kind: Kind, at position: SIMD3<Float>, radius: Float) -> Bool {
        let c = SIMD2<Float>(position.x, position.z)
        let inParcel = parcels.contains { parcel in
            (kind == .palm ? parcel.palms : parcel.shrubs) && parcel.rect.contains(c, radius: radius)
        }
        guard inParcel, !exclusions.contains(where: { $0.intersects(c, radius: radius) }) else {
            rejected += 1
            return false
        }
        accepted += 1
        return true
    }
}
