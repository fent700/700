import Foundation
import SceneKit
import simd

/// Something solid to hide behind (police officers pick these in a gunfight).
struct CoverPoint {
    /// Centre of the footprint, on the ground.
    var center: SIMD3<Float>
    /// Rough footprint radius (m).
    var radius: Float
    /// Height (m): under ~1 m is crouch cover.
    var height: Float
}

/// Street clutter that doubles as cover, built from the city's PBR texture
/// sets (raw wood, brushed concrete, painted / rusty steel) into the chunk
/// meshes: no extra draw calls, colliders added by the caller.
///
/// - wooden shipping crates: plank faces with protruding edge battens and a
///   diagonal brace, optionally stacked
/// - pallet stacks: deck boards over three stringers, several high
/// - concrete jersey barriers (the real F-shape profile, 0.81 m tall)
/// - steel dumpsters: tapered body, rim, lids, side lift pockets, casters
/// - 200 l drums: ribbed, with lids
enum CoverProps {
    struct Materials {
        let wood: SCNMaterial
        let concrete: SCNMaterial
        let steel: SCNMaterial
        let paint: [SCNMaterial]
    }

    /// Footprint axes for `yaw` (x across, z along).
    private static func axes(_ yaw: Float) -> (SIMD3<Float>, SIMD3<Float>) {
        let c = cos(yaw), s = sin(yaw)
        return (SIMD3<Float>(c, 0, -s), SIMD3<Float>(s, 0, c))
    }

    /// A shipping crate of edge `size`, standing on `base`. Returns its top centre.
    @discardableResult
    static func crate(_ b: MeshBuilder, _ m: Materials, base: SIMD3<Float>, size: Float, yaw: Float) -> SIMD3<Float> {
        let (ax, az) = axes(yaw)
        let inset: Float = 0.03
        b.addBox(base: base, size: SIMD3<Float>(size - inset * 2, size - 0.02, size - inset * 2), yaw: yaw, side: m.wood)
        // Edge battens: vertical corners, top and bottom rims (stand proud of the planks).
        let t: Float = 0.075
        let h = size / 2 - t / 2
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                b.addBox(base: base + ax * (sx * h) + az * (sz * h), size: SIMD3<Float>(t, size, t), yaw: yaw, side: m.wood)
            }
        }
        for y: Float in [0, size - t] {
            for sz: Float in [-1, 1] {
                b.addBox(base: base + az * (sz * h) + SIMD3<Float>(0, y, 0), size: SIMD3<Float>(size, t, t), yaw: yaw,
                         side: m.wood)
                b.addBox(base: base + ax * (sz * h) + SIMD3<Float>(0, y, 0), size: SIMD3<Float>(t, t, size), yaw: yaw,
                         side: m.wood)
            }
        }
        // A diagonal brace on two faces.
        for sz: Float in [-1, 1] {
            let face = base + az * (sz * (size / 2 + 0.005))
            let p0 = face - ax * (size / 2 - t) + SIMD3<Float>(0, t, 0)
            let p1 = face + ax * (size / 2 - t) + SIMD3<Float>(0, size - t, 0)
            let along = simd_normalize(p1 - p0)
            let up = simd_normalize(simd_cross(az * sz, along)) * 0.045
            let out = az * (sz * 0.022)
            b.addQuad(p0 - up + out, p1 - up + out, p1 + up + out, p0 + up + out, outward: az * sz, material: m.wood)
        }
        return base + SIMD3<Float>(0, size, 0)
    }

    /// A stack of `count` pallets (1.2 × 1.0 m).
    static func palletStack(_ b: MeshBuilder, _ m: Materials, base: SIMD3<Float>, count: Int, yaw: Float) {
        let (ax, az) = axes(yaw)
        let length: Float = 1.2, width: Float = 1.0
        let stringer: Float = 0.1, board: Float = 0.022
        let height = stringer + board
        for level in 0..<count {
            let y = Float(level) * (height + 0.004)
            let shift = ax * Float.random(in: -0.03 ... 0.03) + az * Float.random(in: -0.03 ... 0.03)
            let floor = base + SIMD3<Float>(0, y, 0) + shift
            for k in [-1, 0, 1] as [Float] {
                b.addBox(base: floor + az * (k * (width / 2 - 0.05)), size: SIMD3<Float>(length, stringer, 0.09),
                         yaw: yaw, side: m.wood)
            }
            for k in 0..<7 {
                let x = -length / 2 + 0.06 + Float(k) * (length - 0.12) / 6
                b.addBox(base: floor + ax * x + SIMD3<Float>(0, stringer, 0), size: SIMD3<Float>(0.1, board, width),
                         yaw: yaw, side: m.wood)
            }
        }
    }

    /// A concrete F-shape barrier `length` long.
    static func jerseyBarrier(_ b: MeshBuilder, _ m: Materials, base: SIMD3<Float>, length: Float, yaw: Float) {
        let (ax, az) = axes(yaw)
        // Cross-section (half-width, height), base to crest.
        let profile: [(Float, Float)] = [(0.305, 0), (0.305, 0.075), (0.2, 0.33), (0.08, 0.81)]
        let half = az * (length / 2)
        for side: Float in [-1, 1] {
            for k in 0..<(profile.count - 1) {
                let (w0, y0) = profile[k], (w1, y1) = profile[k + 1]
                let a = base + ax * (side * w0) + SIMD3<Float>(0, y0, 0)
                let c = base + ax * (side * w1) + SIMD3<Float>(0, y1, 0)
                let normal = simd_normalize(ax * (side * (y1 - y0)) + SIMD3<Float>(0, w0 - w1, 0))
                b.addQuad(a - half, a + half, c + half, c - half, outward: normal, material: m.concrete)
            }
        }
        // Crest and end caps.
        let crestW = profile.last!.0, crestH = profile.last!.1
        let top = base + SIMD3<Float>(0, crestH, 0)
        b.addQuad(top - ax * crestW - half, top + ax * crestW - half, top + ax * crestW + half, top - ax * crestW + half,
                  outward: SIMD3<Float>(0, 1, 0), material: m.concrete)
        for end: Float in [-1, 1] {
            let e = base + az * (end * length / 2)
            for k in 0..<(profile.count - 1) {
                let (w0, y0) = profile[k], (w1, y1) = profile[k + 1]
                b.addQuad(e - ax * w0 + SIMD3<Float>(0, y0, 0), e + ax * w0 + SIMD3<Float>(0, y0, 0),
                          e + ax * w1 + SIMD3<Float>(0, y1, 0), e - ax * w1 + SIMD3<Float>(0, y1, 0),
                          outward: az * end, material: m.concrete)
            }
        }
        // Lifting slots at the foot.
        for slot: Float in [-0.3, 0.3] {
            b.addBox(base: base + az * (slot * length) + SIMD3<Float>(0, 0.01, 0), size: SIMD3<Float>(0.64, 0.06, 0.22),
                     yaw: yaw, side: m.steel)
        }
    }

    /// A 1.9 × 1.1 m steel dumpster, `paint` index into `m.paint`.
    static func dumpster(_ b: MeshBuilder, _ m: Materials, base: SIMD3<Float>, yaw: Float, paint: Int) {
        let (ax, az) = axes(yaw)
        let shell = m.paint[paint % max(m.paint.count, 1)]
        let wheel: Float = 0.12
        let floor = base + SIMD3<Float>(0, wheel, 0)
        // Tapered body: narrower at the bottom (two stacked boxes read as the slope).
        b.addBox(base: floor, size: SIMD3<Float>(1.8, 0.45, 0.95), yaw: yaw, side: shell)
        b.addBox(base: floor + SIMD3<Float>(0, 0.45, 0) + az * 0.03, size: SIMD3<Float>(1.86, 0.55, 1.06), yaw: yaw, side: shell)
        // Rim and the two lids (one propped a little open).
        b.addBox(base: floor + SIMD3<Float>(0, 1.0, 0) + az * 0.03, size: SIMD3<Float>(1.92, 0.06, 1.12), yaw: yaw, side: m.steel)
        b.addBox(base: floor + SIMD3<Float>(0, 1.06, 0) + ax * -0.47 + az * 0.03, size: SIMD3<Float>(0.9, 0.04, 1.1),
                 yaw: yaw, side: shell)
        b.addBox(base: floor + SIMD3<Float>(0, 1.1, 0) + ax * 0.47 + az * 0.08, size: SIMD3<Float>(0.9, 0.04, 1.1),
                 yaw: yaw + 0.02, side: shell)
        // Lift pockets on the sides and a front bar.
        for sx: Float in [-1, 1] {
            b.addBox(base: floor + ax * (sx * 0.96) + SIMD3<Float>(0, 0.55, 0), size: SIMD3<Float>(0.12, 0.16, 0.5),
                     yaw: yaw, side: m.steel)
        }
        b.addBox(base: floor + az * 0.6 + SIMD3<Float>(0, 0.78, 0), size: SIMD3<Float>(1.5, 0.05, 0.05), yaw: yaw,
                 side: m.steel)
        // Casters.
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                let p = base + ax * (sx * 0.75) + az * (sz * 0.36)
                b.addBox(base: p, size: SIMD3<Float>(0.08, wheel, 0.14), yaw: yaw, side: m.steel)
            }
        }
    }

    /// A ribbed 200 l steel drum.
    static func drum(_ b: MeshBuilder, _ m: Materials, base: SIMD3<Float>, paint: Int) {
        let shell = m.paint[paint % max(m.paint.count, 1)]
        let r: Float = 0.29, h: Float = 0.88
        var path: [SIMD3<Float>] = []
        var radii: [Float] = []
        for (y, rr) in [(0, r - 0.01), (0.02, r), (0.29, r), (0.3, r + 0.012), (0.31, r), (0.57, r), (0.58, r + 0.012),
                        (0.59, r), (0.86, r), (h, r - 0.01)] as [(Float, Float)] {
            path.append(base + SIMD3<Float>(0, y, 0))
            radii.append(rr)
        }
        b.addTube(path: path, radii: radii, sides: 14, material: shell)
        b.addDisk(center: base + SIMD3<Float>(0, h, 0), radius: r - 0.01, sides: 14, material: m.steel)
    }

    /// A small lot (construction / service yard) on a city block: barriers
    /// along the street side, crates, pallets, a dumpster and drums. `front`
    /// faces the street. Returns the cover pieces and their collider boxes
    /// (centre, size, yaw).
    static func lot(_ b: MeshBuilder, _ m: Materials, center: SIMD3<Float>, size: Float, yaw: Float,
                    rng: inout SeededGenerator) -> (covers: [CoverPoint], boxes: [(SIMD3<Float>, SIMD3<Float>, Float)]) {
        let (ax, az) = axes(yaw)
        let s = size / 8                       // layouts are drawn for an 8 m lot
        var covers: [CoverPoint] = []
        var boxes: [(SIMD3<Float>, SIMD3<Float>, Float)] = []
        func point(_ x: Float, _ z: Float) -> SIMD3<Float> { center + ax * (x * s) + az * (z * s) }
        func jitter(_ amount: Float) -> Float { Float.random(in: -amount ... amount, using: &rng) }

        // Barriers across the street side, with a gap to walk in.
        for x: Float in [-2.1, 2.1] {
            let p = point(x, 3.35)
            let length: Float = 3.0
            jerseyBarrier(b, m, base: p, length: length, yaw: yaw + Float.pi / 2 + jitter(0.06))
            boxes.append((p + SIMD3<Float>(0, 0.4, 0), SIMD3<Float>(0.6, 0.81, length), yaw + Float.pi / 2))
            covers.append(CoverPoint(center: p, radius: 1.3, height: 0.81))
        }
        // Dumpster at the back.
        let bin = point(2.2, -2.7)
        dumpster(b, m, base: bin, yaw: yaw + jitter(0.15), paint: Int.random(in: 0 ... 3, using: &rng))
        boxes.append((bin + SIMD3<Float>(0, 0.62, 0), SIMD3<Float>(1.9, 1.24, 1.1), yaw))
        covers.append(CoverPoint(center: bin, radius: 1.0, height: 1.24))
        // Crates: two side by side, one stacked on top.
        let crateYaw = yaw + jitter(0.3)
        let c1 = point(-2.0, 0.6), c2 = point(-0.75, 0.5)
        let top = crate(b, m, base: c1, size: 1.15, yaw: crateYaw)
        crate(b, m, base: c2, size: 1.1, yaw: crateYaw + jitter(0.2))
        if Bool.random(using: &rng) { crate(b, m, base: top, size: 0.85, yaw: crateYaw + jitter(0.4)) }
        for c in [c1, c2] {
            boxes.append((c + SIMD3<Float>(0, 0.57, 0), SIMD3<Float>(1.15, 1.15, 1.15), crateYaw))
        }
        covers.append(CoverPoint(center: (c1 + c2) / 2, radius: 1.2, height: 1.15))
        // Pallets.
        let pallets = point(1.7, 0.9)
        let count = Int.random(in: 4 ... 7, using: &rng)
        palletStack(b, m, base: pallets, count: count, yaw: yaw + jitter(0.25))
        let height = Float(count) * 0.126
        boxes.append((pallets + SIMD3<Float>(0, height / 2, 0), SIMD3<Float>(1.2, height, 1.0), yaw))
        covers.append(CoverPoint(center: pallets, radius: 0.7, height: height))
        // Drums in the back corner.
        for (dx, dz) in [(-2.9, -2.8), (-2.3, -2.9), (-2.6, -2.3)] as [(Float, Float)] {
            let p = point(dx, dz) + ax * jitter(0.05) + az * jitter(0.05)
            drum(b, m, base: p, paint: Int.random(in: 0 ... 3, using: &rng))
            boxes.append((p + SIMD3<Float>(0, 0.44, 0), SIMD3<Float>(0.58, 0.88, 0.58), 0))
        }
        covers.append(CoverPoint(center: point(-2.6, -2.65), radius: 0.7, height: 0.88))
        return (covers, boxes)
    }
}
