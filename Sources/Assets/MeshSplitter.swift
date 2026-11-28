import Foundation
import simd

/// Splits imported meshes that weren't authored as separate parts.
///
/// - `findWheels`: most downloadable car models merge all four tyres into one
///   mesh per material, so wheels are found geometrically: connected pieces that
///   are round in side view, touch the ground and sit in a corner. Everything
///   within each tyre's cylinder (rim, bolts, disc) joins that wheel.
/// - `pieces`: city kits that are one big mesh become individual buildings,
///   either one connected piece each (OSM extrusions) or by clustering
///   overlapping fragments (STL-style kits where windows aren't welded to walls).
///
/// Thresholds were tuned on the bundled car, building and palm models.
enum MeshSplitter {

    struct Wheel {
        let triangles: [Int]
        let center: SIMD3<Float>
        let radius: Float
    }

    struct WheelSplit {
        let body: [Int]
        /// Front-left, front-right, rear-left, rear-right (car faces +Z, left = +X).
        let wheels: [Wheel]
    }

    private struct Piece {
        let triangles: [Int]
        let bounds: AxisBounds
    }

    // MARK: - Wheels

    static func findWheels(in soup: TriangleSoup) -> WheelSplit? {
        let all = soup.bounds()
        guard !all.isEmpty else { return nil }
        let size = all.size
        let tolerance = simd_length(size) * 1e-4
        let pieces = soup.connectedComponents(weldTolerance: tolerance).map {
            Piece(triangles: $0, bounds: soup.bounds(of: $0))
        }

        // Tyre candidates: round in side view, narrow, low, touching the ground, off-centre.
        var best: [Int: Piece] = [:]   // quadrant -> tallest candidate
        for piece in pieces {
            let s = piece.bounds.size
            let c = piece.bounds.center
            guard s.y > 0, s.z > 0 else { continue }
            let roundness = s.y / s.z
            guard roundness > 0.75, roundness < 1.33,
                  s.x < 0.9 * s.y,
                  s.y > 0.12 * size.y, s.y < 0.75 * size.y,
                  c.y < all.min.y + 0.5 * size.y,
                  piece.bounds.min.y < all.min.y + 0.08 * size.y,
                  abs(c.x) > 0.2 * size.x else { continue }
            let quadrant = quadrantIndex(x: c.x, z: c.z)
            if let current = best[quadrant], current.bounds.size.y >= s.y { continue }
            best[quadrant] = piece
        }
        guard best.count == 4 else { return nil }

        var used = Set<Int>()   // indices into `pieces` already assigned
        var wheels: [Wheel] = []
        for quadrant in 0..<4 {
            guard let tyre = best[quadrant] else { return nil }
            let center = tyre.bounds.center
            let radius = max(tyre.bounds.size.y, tyre.bounds.size.z) / 2
            let halfWidth = max(tyre.bounds.size.x, 0.05) * 0.75 + 0.02
            var triangles: [Int] = []
            for (index, piece) in pieces.enumerated() where !used.contains(index) {
                let c = piece.bounds.center
                guard abs(c.y - center.y) < radius * 1.02,
                      abs(c.z - center.z) < radius * 1.02,
                      abs(c.x - center.x) < halfWidth,
                      max(piece.bounds.size.x, piece.bounds.size.y, piece.bounds.size.z) <= 2.2 * radius else { continue }
                used.insert(index)
                triangles.append(contentsOf: piece.triangles)
            }
            wheels.append(Wheel(triangles: triangles, center: center, radius: radius))
        }

        var body: [Int] = []
        for (index, piece) in pieces.enumerated() where !used.contains(index) {
            body.append(contentsOf: piece.triangles)
        }
        guard !body.isEmpty else { return nil }
        return WheelSplit(body: body, wheels: wheels)
    }

    /// 0 FL (+X,+Z), 1 FR (-X,+Z), 2 RL (+X,-Z), 3 RR (-X,-Z).
    private static func quadrantIndex(x: Float, z: Float) -> Int {
        (z >= 0 ? 0 : 2) + (x >= 0 ? 0 : 1)
    }

    // MARK: - Kit pieces

    /// Splits a kit into building-sized pieces (triangle lists), tallest first.
    /// - Parameters:
    ///   - clusterGapFraction: if set, pieces whose footprints overlap (within this
    ///     fraction of the kit width) are merged; for kits made of loose fragments.
    ///   - minHeightFraction: drop pieces shorter than this fraction of the kit height.
    static func pieces(of soup: TriangleSoup, clusterGapFraction: Float?, minHeightFraction: Float,
                       minFootprintFraction: Float = 0.01) -> [[Int]] {
        let all = soup.bounds()
        guard !all.isEmpty else { return [] }
        let tolerance = simd_length(all.size) * 1e-4
        var pieces = soup.connectedComponents(weldTolerance: tolerance).map {
            Piece(triangles: $0, bounds: soup.bounds(of: $0))
        }

        if let gapFraction = clusterGapFraction {
            pieces = cluster(pieces, margin: gapFraction * max(all.size.x, all.size.z))
        }

        let minHeight = minHeightFraction * all.size.y
        let minFootprint = minFootprintFraction * max(all.size.x, all.size.z)
        return pieces
            .filter { $0.bounds.size.y >= minHeight && max($0.bounds.size.x, $0.bounds.size.z) >= minFootprint }
            .sorted { $0.bounds.size.y > $1.bounds.size.y }
            .map { $0.triangles }
    }

    /// Union of pieces whose XZ footprints overlap (sweep along X).
    private static func cluster(_ pieces: [Piece], margin: Float) -> [Piece] {
        let order = pieces.indices.sorted { pieces[$0].bounds.min.x < pieces[$1].bounds.min.x }
        var parent = Array(pieces.indices)
        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root { root = parent[root] }
            var current = x
            while parent[current] != root {
                let next = parent[current]
                parent[current] = root
                current = next
            }
            return root
        }

        for (position, i) in order.enumerated() {
            let a = pieces[i].bounds
            var next = position + 1
            while next < order.count {
                let j = order[next]
                let b = pieces[j].bounds
                if b.min.x - margin > a.max.x + margin { break }
                if b.min.z - margin <= a.max.z + margin && a.min.z - margin <= b.max.z + margin {
                    let ra = find(i), rb = find(j)
                    if ra != rb { parent[rb] = ra }
                }
                next += 1
            }
        }

        var groups: [Int: [Int]] = [:]
        for i in pieces.indices { groups[find(i), default: []].append(i) }
        return groups.values.map { members -> Piece in
            var bounds = AxisBounds()
            var triangles: [Int] = []
            for m in members {
                bounds.include(pieces[m].bounds.min)
                bounds.include(pieces[m].bounds.max)
                triangles.append(contentsOf: pieces[m].triangles)
            }
            return Piece(triangles: triangles, bounds: bounds)
        }
    }

    /// Yaw (radians, for `Transform3D.rotationY`) that makes a piece's footprint
    /// axis-aligned, e.g. OSM buildings that follow a diagonal street grid.
    static func footprintAngle(of triangles: [Int], in soup: TriangleSoup) -> Float {
        let points = soup.vertices(of: triangles).map { soup.position($0) }
        guard points.count > 2 else { return 0 }
        var bestAngle: Float = 0
        var bestArea = Float.greatestFiniteMagnitude
        var degrees: Float = 0
        while degrees < 90 {
            let angle = degrees * Float.pi / 180
            let c = cos(angle), s = sin(angle)
            var minX = Float.greatestFiniteMagnitude, maxX = -Float.greatestFiniteMagnitude
            var minZ = Float.greatestFiniteMagnitude, maxZ = -Float.greatestFiniteMagnitude
            for p in points {
                let x = p.x * c - p.z * s
                let z = p.x * s + p.z * c
                minX = min(minX, x); maxX = max(maxX, x)
                minZ = min(minZ, z); maxZ = max(maxZ, z)
            }
            let area = (maxX - minX) * (maxZ - minZ)
            if area < bestArea {
                bestArea = area
                bestAngle = angle
            }
            degrees += 2
        }
        // The test rotation above equals rotationY(-angle).
        return -bestAngle
    }
}
