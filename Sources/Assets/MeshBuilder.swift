import Foundation
import SceneKit
import simd

/// Accumulates procedural geometry (boxes, tubes, palms, shrubs, decals) with
/// UVs in metres and builds one `SCNGeometry` with one element per material.
///
/// UV convention (shared with `TriangleSoup` box UVs): horizontal faces use
/// (x, z), vertical faces use (horizontal metres, -y), so tiling materials only
/// need a `contentsTransform` of 1 / tile size to line up everywhere.
///
/// `PaletteAtlas` materials are the exception: while `atlasUV` is set, every
/// face drawn with an atlas material gets that constant UV (one colour from the
/// atlas), and faces with ordinary materials keep their metre UVs.
final class MeshBuilder {
    private var positions: [Float] = []
    private var normals: [Float] = []
    private var uvs: [Float] = []
    private var elementIndices: [[UInt32]] = []
    private var materials: [SCNMaterial] = []
    private var elementIsAtlas: [Bool] = []
    private var elementForMaterial: [ObjectIdentifier: Int] = [:]
    /// Constant UV for atlas-material faces (nil: use the UVs passed in).
    var atlasUV: SIMD2<Float>?
    private var activeUV: SIMD2<Float>?

    var isEmpty: Bool { positions.isEmpty }
    var triangleCount: Int { elementIndices.reduce(0) { $0 + $1.count } / 3 }

    // MARK: - Primitives

    /// Element for `material`; also decides whether the following vertices take `atlasUV`.
    private func element(for material: SCNMaterial) -> Int {
        let key = ObjectIdentifier(material)
        let index: Int
        if let existing = elementForMaterial[key] {
            index = existing
        } else {
            index = elementIndices.count
            elementForMaterial[key] = index
            elementIndices.append([])
            materials.append(material)
            elementIsAtlas.append(PaletteAtlas.atlas(for: material) != nil)
        }
        activeUV = elementIsAtlas[index] ? atlasUV : nil
        return index
    }

    private func vertex(_ p: SIMD3<Float>, _ n: SIMD3<Float>, _ uv: SIMD2<Float>) -> UInt32 {
        let index = UInt32(positions.count / 3)
        let finalUV = activeUV ?? uv
        positions.append(contentsOf: [p.x, p.y, p.z])
        normals.append(contentsOf: [n.x, n.y, n.z])
        uvs.append(contentsOf: [finalUV.x, finalUV.y])
        return index
    }

    /// Runs `body` with `atlasUV` set, then restores the previous value.
    func withAtlasUV(_ uv: SIMD2<Float>, _ body: () -> Void) {
        let previous = atlasUV
        atlasUV = uv
        body()
        atlasUV = previous
    }

    /// Triangle with explicit per-corner normals and UVs (counter-clockwise = front).
    func addTriangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>,
                     normals na: SIMD3<Float>, _ nb: SIMD3<Float>, _ nc: SIMD3<Float>,
                     uvs ua: SIMD2<Float>, _ ub: SIMD2<Float>, _ uc: SIMD2<Float>, material: SCNMaterial) {
        let e = element(for: material)
        let i0 = vertex(a, na, ua), i1 = vertex(b, nb, ub), i2 = vertex(c, nc, uc)
        elementIndices[e].append(contentsOf: [i0, i1, i2])
    }

    /// Flat quad facing `outward`, UVs projected in metres from world position.
    func addQuad(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>,
                 outward: SIMD3<Float>, material: SCNMaterial) {
        var corners = [p0, p1, p2, p3]
        if simd_dot(simd_cross(p1 - p0, p2 - p0), outward) < 0 { corners.reverse() }
        let n = TriangleSoup.safeNormalize(outward)
        let a = simd_abs(n)
        let uv: (SIMD3<Float>) -> SIMD2<Float> = { p in
            if a.y >= a.x && a.y >= a.z { return SIMD2<Float>(p.x, p.z) }
            if a.x >= a.z { return SIMD2<Float>(p.z, -p.y) }
            return SIMD2<Float>(p.x, -p.y)
        }
        let e = element(for: material)
        let i = corners.map { vertex($0, n, uv($0)) }
        elementIndices[e].append(contentsOf: [i[0], i[1], i[2], i[0], i[2], i[3]])
    }

    /// Horizontal rectangle (decal, ground patch) centred at `center`, rotated by `yaw`.
    func addFlatRect(center: SIMD3<Float>, width: Float, length: Float, yaw: Float = 0, material: SCNMaterial) {
        let c = cos(yaw), s = sin(yaw)
        let ax = SIMD3<Float>(c, 0, -s) * (width / 2)
        let az = SIMD3<Float>(s, 0, c) * (length / 2)
        addQuad(center - ax - az, center + ax - az, center + ax + az, center - ax + az,
                outward: SIMD3<Float>(0, 1, 0), material: material)
    }

    /// Box standing on `base` (bottom-centre), rotated by `yaw`. No bottom face.
    func addBox(base: SIMD3<Float>, size: SIMD3<Float>, yaw: Float = 0,
                side: SCNMaterial, top: SCNMaterial? = nil) {
        let c = cos(yaw), s = sin(yaw)
        let ax = SIMD3<Float>(c, 0, -s)
        let az = SIMD3<Float>(s, 0, c)
        let hx = ax * (size.x / 2), hz = az * (size.z / 2)
        let up = SIMD3<Float>(0, size.y, 0)
        let b0 = base - hx - hz, b1 = base + hx - hz, b2 = base + hx + hz, b3 = base - hx + hz

        addQuad(b0, b1, b1 + up, b0 + up, outward: -az, material: side)
        addQuad(b1, b2, b2 + up, b1 + up, outward: ax, material: side)
        addQuad(b2, b3, b3 + up, b2 + up, outward: az, material: side)
        addQuad(b3, b0, b0 + up, b3 + up, outward: -ax, material: side)
        addQuad(b0 + up, b1 + up, b2 + up, b3 + up, outward: SIMD3<Float>(0, 1, 0), material: top ?? side)
    }

    /// Tube along `path` (ring centres, bottom to top) with per-ring radii.
    /// UVs: u = metres around, v = -metres along. `inward` flips it inside-out.
    func addTube(path: [SIMD3<Float>], radii: [Float], sides: Int, material: SCNMaterial,
                 inward: Bool = false, capTop: SCNMaterial? = nil) {
        guard path.count >= 2, path.count == radii.count, sides >= 3 else { return }
        let e = element(for: material)
        var rings: [[UInt32]] = []
        var travelled: Float = 0
        for (k, center) in path.enumerated() {
            if k > 0 { travelled += simd_length(center - path[k - 1]) }
            var ring: [UInt32] = []
            for j in 0...sides {
                let angle = Float(j) / Float(sides) * 2 * Float.pi
                let dir = SIMD3<Float>(cos(angle), 0, sin(angle))
                let p = center + dir * radii[k]
                let n = inward ? -dir : dir
                ring.append(vertex(p, n, SIMD2<Float>(angle * max(radii[0], 0.05), -travelled)))
            }
            rings.append(ring)
        }
        for k in 0..<(rings.count - 1) {
            for j in 0..<sides {
                let a = rings[k][j], b = rings[k][j + 1], c = rings[k + 1][j + 1], d = rings[k + 1][j]
                if inward {
                    elementIndices[e].append(contentsOf: [a, b, c, a, c, d])
                } else {
                    elementIndices[e].append(contentsOf: [a, c, b, a, d, c])
                }
            }
        }
        if let capTop, let last = path.last, let radius = radii.last {
            addDisk(center: last, radius: radius, sides: sides, material: capTop)
        }
    }

    /// Upward-facing disk.
    func addDisk(center: SIMD3<Float>, radius: Float, sides: Int, material: SCNMaterial) {
        let e = element(for: material)
        let up = SIMD3<Float>(0, 1, 0)
        let middle = vertex(center, up, SIMD2<Float>(center.x, center.z))
        var rim: [UInt32] = []
        for j in 0...sides {
            let angle = Float(j) / Float(sides) * 2 * Float.pi
            let p = center + SIMD3<Float>(cos(angle), 0, sin(angle)) * radius
            rim.append(vertex(p, up, SIMD2<Float>(p.x, p.z)))
        }
        for j in 0..<sides {
            elementIndices[e].append(contentsOf: [middle, rim[j + 1], rim[j]])
        }
    }

    /// Flat ring (top of a fountain basin wall).
    func addAnnulus(center: SIMD3<Float>, inner: Float, outer: Float, sides: Int, material: SCNMaterial) {
        let e = element(for: material)
        let up = SIMD3<Float>(0, 1, 0)
        var ringIn: [UInt32] = [], ringOut: [UInt32] = []
        for j in 0...sides {
            let angle = Float(j) / Float(sides) * 2 * Float.pi
            let dir = SIMD3<Float>(cos(angle), 0, sin(angle))
            let pi = center + dir * inner, po = center + dir * outer
            ringIn.append(vertex(pi, up, SIMD2<Float>(pi.x, pi.z)))
            ringOut.append(vertex(po, up, SIMD2<Float>(po.x, po.z)))
        }
        for j in 0..<sides {
            elementIndices[e].append(contentsOf: [ringIn[j], ringIn[j + 1], ringOut[j + 1],
                                                  ringIn[j], ringOut[j + 1], ringOut[j]])
        }
    }

    /// Simple cone (beach umbrella canopy).
    func addCone(base: SIMD3<Float>, radius: Float, height: Float, sides: Int, material: SCNMaterial) {
        let apex = base + SIMD3<Float>(0, height, 0)
        for j in 0..<sides {
            let a0 = Float(j) / Float(sides) * 2 * Float.pi
            let a1 = Float(j + 1) / Float(sides) * 2 * Float.pi
            let p0 = base + SIMD3<Float>(cos(a0), 0, sin(a0)) * radius
            let p1 = base + SIMD3<Float>(cos(a1), 0, sin(a1)) * radius
            let n = TriangleSoup.safeNormalize(simd_cross(p0 - apex, p1 - apex)) * -1
            addTriangle(apex, p1, p0, normals: n, n, n,
                        uvs: SIMD2<Float>(0.5, 0), SIMD2<Float>(1, 1), SIMD2<Float>(0, 1), material: material)
        }
    }

    // MARK: - Vegetation

    /// Curved palm: tapered trunk plus a crown of drooping fronds (~200 triangles).
    func addPalm<G: RandomNumberGenerator>(base: SIMD3<Float>, height: Float, trunk: SCNMaterial,
                                           frond: SCNMaterial, using rng: inout G) {
        let leanAngle = Float.random(in: 0..<(2 * Float.pi), using: &rng)
        let lean = SIMD3<Float>(cos(leanAngle), 0, sin(leanAngle)) * (height * Float.random(in: 0.04...0.14, using: &rng))
        let segments = 7
        var path: [SIMD3<Float>] = []
        var radii: [Float] = []
        for k in 0...segments {
            let t = Float(k) / Float(segments)
            path.append(base + SIMD3<Float>(0, height * t, 0) + lean * (t * t))
            radii.append(0.2 * (1 - 0.35 * t) + 0.1 * pow(1 - t, 4))
        }
        addTube(path: path, radii: radii, sides: 7, material: trunk)

        guard let top = path.last else { return }
        let fronds = 9
        let spin = Float.random(in: 0..<(2 * Float.pi), using: &rng)
        for f in 0..<fronds {
            let angle = spin + Float(f) / Float(fronds) * 2 * Float.pi + Float.random(in: -0.15...0.15, using: &rng)
            let length = height * Float.random(in: 0.3...0.42, using: &rng)
            let lift = Float.random(in: 0.2...0.6, using: &rng)
            addFrond(origin: top, angle: angle, length: length, lift: lift, material: frond)
        }
    }

    private func addFrond(origin: SIMD3<Float>, angle: Float, length: Float, lift: Float, material: SCNMaterial) {
        let dir = SIMD3<Float>(cos(angle), 0, sin(angle))
        let side = SIMD3<Float>(-dir.z, 0, dir.x)
        let steps = 5
        var left: [SIMD3<Float>] = [], right: [SIMD3<Float>] = [], spine: [SIMD3<Float>] = []
        for k in 0...steps {
            let t = Float(k) / Float(steps)
            let center = origin + dir * (length * t) + SIMD3<Float>(0, lift * t - (lift + length * 0.55) * t * t, 0)
            let width = length * (0.16 * sin(Float.pi * min(t * 1.1, 1)) + 0.02)
            spine.append(center)
            // Slight V-fold: edges drop below the midrib.
            left.append(center + side * width + SIMD3<Float>(0, -width * 0.35, 0))
            right.append(center - side * width + SIMD3<Float>(0, -width * 0.35, 0))
        }
        for k in 0..<steps {
            let v0 = Float(k) / Float(steps), v1 = Float(k + 1) / Float(steps)
            let n0 = TriangleSoup.safeNormalize(simd_cross(spine[k + 1] - spine[k], left[k] - spine[k]))
            let n1 = TriangleSoup.safeNormalize(simd_cross(right[k] - spine[k], spine[k + 1] - spine[k]))
            addTriangle(spine[k], left[k], left[k + 1], normals: n0, n0, n0,
                        uvs: SIMD2<Float>(0.5, v0), SIMD2<Float>(0, v0), SIMD2<Float>(0, v1), material: material)
            addTriangle(spine[k], left[k + 1], spine[k + 1], normals: n0, n0, n0,
                        uvs: SIMD2<Float>(0.5, v0), SIMD2<Float>(0, v1), SIMD2<Float>(0.5, v1), material: material)
            addTriangle(spine[k], spine[k + 1], right[k + 1], normals: n1, n1, n1,
                        uvs: SIMD2<Float>(0.5, v0), SIMD2<Float>(0.5, v1), SIMD2<Float>(1, v1), material: material)
            addTriangle(spine[k], right[k + 1], right[k], normals: n1, n1, n1,
                        uvs: SIMD2<Float>(0.5, v0), SIMD2<Float>(1, v1), SIMD2<Float>(1, v0), material: material)
        }
    }

    /// Crossed alpha-cutout leaf cards: `cards` vertical quads fanned round the
    /// stem (alternately tilted out), a lower skirt of shorter cards, and a
    /// near-flat crown card on top. Normals are bent away from the cluster's
    /// core (and up), so the bush shades as one volume instead of as flat
    /// planes. ~20 triangles for a planter shrub. `cell` picks one of the
    /// 2 × 2 leaf atlas cells (see `ProceduralTextures.leafCards`).
    /// - Returns: the cluster's bounding sphere (centre, radius) for camera blockers.
    @discardableResult
    func addLeafCards<G: RandomNumberGenerator>(base: SIMD3<Float>, radius: Float, height: Float, cell: Int,
                                                material: SCNMaterial, using rng: inout G) -> (SIMD3<Float>, Float) {
        let u0 = Float(cell % 2) * 0.5, v0 = Float(cell / 2) * 0.5
        let core = base + SIMD3<Float>(0, height * 0.35, 0)
        func normal(_ p: SIMD3<Float>) -> SIMD3<Float> {
            TriangleSoup.safeNormalize(TriangleSoup.safeNormalize(p - core) + SIMD3<Float>(0, 0.6, 0))
        }
        func card(center: SIMD3<Float>, yaw: Float, tilt: Float, width: Float, tall: Float) {
            let across = SIMD3<Float>(cos(yaw), 0, sin(yaw))
            let out = SIMD3<Float>(-sin(yaw), 0, cos(yaw))
            let upward = TriangleSoup.safeNormalize(SIMD3<Float>(0, 1, 0) * cos(tilt) + out * sin(tilt))
            let b0 = center - across * (width / 2), b1 = center + across * (width / 2)
            let t0 = b0 + upward * tall, t1 = b1 + upward * tall
            // Atlas cell with a small inset so neighbouring cells don't bleed in.
            let uvA = SIMD2<Float>(u0 + 0.01, v0 + 0.49), uvB = SIMD2<Float>(u0 + 0.49, v0 + 0.49)
            let uvC = SIMD2<Float>(u0 + 0.49, v0 + 0.01), uvD = SIMD2<Float>(u0 + 0.01, v0 + 0.01)
            addTriangle(b0, b1, t1, normals: normal(b0), normal(b1), normal(t1), uvs: uvA, uvB, uvC, material: material)
            addTriangle(b0, t1, t0, normals: normal(b0), normal(t1), normal(t0), uvs: uvA, uvC, uvD, material: material)
        }
        let cards = radius > 0.55 ? 5 : 3
        let spin = Float.random(in: 0..<Float.pi, using: &rng)
        for k in 0..<cards {
            let yaw = spin + Float(k) * Float.pi / Float(cards) + Float.random(in: -0.15...0.15, using: &rng)
            let tilt: Float = (k % 2 == 0 ? 0.18 : -0.18) * Float.random(in: 0.6...1.3, using: &rng)
            card(center: base, yaw: yaw, tilt: tilt, width: radius * 2.1, tall: height)
        }
        // Skirt: shorter cards leaning out, filling the base.
        for k in 0..<cards {
            let angle = spin + (Float(k) + 0.5) * 2 * Float.pi / Float(cards)
            let offset = SIMD3<Float>(cos(angle), 0, sin(angle)) * radius * 0.45
            card(center: base + offset, yaw: angle + Float.pi / 2, tilt: 0.55, width: radius * 1.3, tall: height * 0.6)
        }
        // Crown: tilted almost flat so the bush doesn't look like a fan from above.
        card(center: base + SIMD3<Float>(0, height * 0.62, 0) - SIMD3<Float>(cos(spin), 0, sin(spin)) * radius * 0.5,
             yaw: spin + Float.pi / 2, tilt: 1.15, width: radius * 1.6, tall: radius * 1.1)
        return (base + SIMD3<Float>(0, height * 0.5, 0), max(radius, height * 0.5))
    }

    /// UV sphere (spherical UVs), for bollards and the like.
    func addSphere(center: SIMD3<Float>, radius: Float, rings: Int = 6, sides: Int = 10, material: SCNMaterial) {
        func point(_ r: Int, _ j: Int) -> (SIMD3<Float>, SIMD3<Float>, SIMD2<Float>) {
            let phi = Float(r) / Float(rings) * Float.pi
            let theta = Float(j) / Float(sides) * 2 * Float.pi
            let n = SIMD3<Float>(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
            return (center + n * radius, n, SIMD2<Float>(Float(j) / Float(sides), Float(r) / Float(rings)))
        }
        for r in 0..<rings {
            for j in 0..<sides {
                let a = point(r, j), b = point(r, j + 1), c = point(r + 1, j + 1), d = point(r + 1, j)
                if r > 0 { addTriangle(a.0, b.0, c.0, normals: a.1, b.1, c.1, uvs: a.2, b.2, c.2, material: material) }
                if r < rings - 1 { addTriangle(a.0, c.0, d.0, normals: a.1, c.1, d.1, uvs: a.2, c.2, d.2, material: material) }
            }
        }
    }

    // MARK: - Output

    func makeNode(name: String) -> SCNNode? {
        guard !positions.isEmpty else { return nil }
        let sources = [
            TriangleSoup.makeSource(positions, semantic: .vertex, components: 3),
            TriangleSoup.makeSource(normals, semantic: .normal, components: 3),
            TriangleSoup.makeSource(uvs, semantic: .texcoord, components: 2)
        ]
        var elements: [SCNGeometryElement] = []
        var used: [SCNMaterial] = []
        for (index, list) in elementIndices.enumerated() where !list.isEmpty {
            elements.append(SCNGeometryElement(indices: list, primitiveType: .triangles))
            used.append(materials[index])
        }
        let geometry = SCNGeometry(sources: sources, elements: elements)
        geometry.materials = used
        let node = SCNNode(geometry: geometry)
        node.name = name
        node.castsShadow = true
        return node
    }
}
