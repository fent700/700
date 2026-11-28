import Foundation
import SceneKit
import simd

/// Accumulates procedural geometry (boxes, tubes, palms, shrubs, decals) with
/// UVs in metres and builds one `SCNGeometry` with one element per material.
///
/// UV convention (shared with `TriangleSoup` box UVs): horizontal faces use
/// (x, z), vertical faces use (horizontal metres, -y), so tiling materials only
/// need a `contentsTransform` of 1 / tile size to line up everywhere.
final class MeshBuilder {
    private var positions: [Float] = []
    private var normals: [Float] = []
    private var uvs: [Float] = []
    private var elementIndices: [[UInt32]] = []
    private var materials: [SCNMaterial] = []
    private var elementForMaterial: [ObjectIdentifier: Int] = [:]

    var isEmpty: Bool { positions.isEmpty }
    var triangleCount: Int { elementIndices.reduce(0) { $0 + $1.count } / 3 }

    // MARK: - Primitives

    private func element(for material: SCNMaterial) -> Int {
        let key = ObjectIdentifier(material)
        if let existing = elementForMaterial[key] { return existing }
        let index = elementIndices.count
        elementForMaterial[key] = index
        elementIndices.append([])
        materials.append(material)
        return index
    }

    private func vertex(_ p: SIMD3<Float>, _ n: SIMD3<Float>, _ uv: SIMD2<Float>) -> UInt32 {
        let index = UInt32(positions.count / 3)
        positions.append(contentsOf: [p.x, p.y, p.z])
        normals.append(contentsOf: [n.x, n.y, n.z])
        uvs.append(contentsOf: [uv.x, uv.y])
        return index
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

    /// Lumpy low-poly bush (~48 triangles) sitting on `base`.
    func addShrub<G: RandomNumberGenerator>(base: SIMD3<Float>, radius: Float, material: SCNMaterial,
                                            using rng: inout G) {
        let rings = 4, sides = 7
        let squash = Float.random(in: 0.65...0.9, using: &rng)
        var grid: [[SIMD3<Float>]] = []
        for r in 0...rings {
            let phi = Float(r) / Float(rings) * Float.pi          // 0 top ... π bottom
            var row: [SIMD3<Float>] = []
            for j in 0..<sides {
                let theta = Float(j) / Float(sides) * 2 * Float.pi
                let wobble = (r == 0 || r == rings) ? 1 : Float.random(in: 0.82...1.15, using: &rng)
                let dir = SIMD3<Float>(sin(phi) * cos(theta), cos(phi) * squash, sin(phi) * sin(theta))
                var p = base + SIMD3<Float>(0, radius * squash, 0) + dir * (radius * wobble)
                p.y = max(p.y, base.y)
                row.append(p)
            }
            grid.append(row)
        }
        let center = base + SIMD3<Float>(0, radius * squash, 0)
        for r in 0..<rings {
            for j in 0..<sides {
                let a = grid[r][j], b = grid[r][(j + 1) % sides], c = grid[r + 1][(j + 1) % sides], d = grid[r + 1][j]
                for tri in [[a, b, c], [a, c, d]] {
                    let n = TriangleSoup.safeNormalize((tri[0] + tri[1] + tri[2]) / 3 - center)
                    addTriangle(tri[0], tri[1], tri[2], normals: n, n, n,
                                uvs: SIMD2<Float>(tri[0].x, tri[0].y), SIMD2<Float>(tri[1].x, tri[1].y),
                                SIMD2<Float>(tri[2].x, tri[2].y), material: material)
                }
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
