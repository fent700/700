import Foundation
import simd

/// The city's road grid as a graph, shared by AI traffic, pedestrians and the minimap.
///
/// Roads run along every line in `lines`, both along x (at z = line) and along z
/// (at x = line), from `-reach` to `reach`. Intersections are graph nodes; node
/// `i * count + j` sits at (lines[i], 0, lines[j]). Traffic drives on the right,
/// `laneOffset` metres from the centre line. Every query is allocation-free.
///
/// Cross-section of a block edge (metres from the block centre, 30 m blocks):
///
///     0 ─── 12.0 ── buildings end
///           12.6 … 13.3  pedestrian loop (two walking lanes, one per direction)
///           13.9 … 14.8  planter strip: palms, lamps, shrub beds (`planterStrip`)
///           15.0  curb ── road (10 m) ── curb
///
/// Zebra crossings sit `crosswalkOffset` from each junction centre; cars stop
/// with their nose at `stopLineOffset`.
struct RoadNetwork {
    let lines: [Float]
    let reach: Float
    let roadWidth: Float
    let laneOffset: Float
    /// Centres of the city blocks (pedestrians walk loops around their sidewalks).
    /// Index = (bx + blockGridRadius) * blocksPerSide + (bz + blockGridRadius).
    let blockCenters: [SIMD2<Float>]
    let blockSize: Float
    /// Distance between neighbouring block centres (block + road).
    let blockPitch: Float
    let blockGridRadius: Int
    /// Half-size of the pedestrian loop around a block centre.
    let sidewalkPath: Float
    let curbHeight: Float
    /// x where the beach starts and where the sea begins (minimap).
    let beachStart: Float
    let shoreX: Float
    let worldHalf: Float

    var count: Int { lines.count }
    var nodeCount: Int { lines.count * lines.count }
    var blocksPerSide: Int { 2 * blockGridRadius + 1 }
    var halfRoad: Float { roadWidth / 2 }
    /// Centre of each zebra crossing, measured from the junction centre along the arm.
    var crosswalkOffset: Float { halfRoad + 1.6 }
    /// Half the zebra's width along the arm.
    var crosswalkHalfWidth: Float { 1.2 }
    /// Where a waiting car's nose stops: just short of the zebra.
    var stopLineOffset: Float { crosswalkOffset + crosswalkHalfWidth + 0.5 }

    func node(_ i: Int, _ j: Int) -> Int { i * lines.count + j }

    func position(of node: Int) -> SIMD3<Float> {
        SIMD3<Float>(lines[node / lines.count], 0, lines[node % lines.count])
    }

    /// The `k`-th of up to four neighbours (k in 0..<4), or -1 if that side is off the grid.
    /// k matches `RoadNetwork.directionIndex`: 0 = +x, 1 = -x, 2 = +z, 3 = -z.
    func neighbor(of node: Int, _ k: Int) -> Int {
        let n = lines.count
        var i = node / n, j = node % n
        switch k {
        case 0: i += 1
        case 1: i -= 1
        case 2: j += 1
        default: j -= 1
        }
        guard i >= 0, j >= 0, i < n, j < n else { return -1 }
        return i * n + j
    }

    /// Node at a junction position (exact grid lines), or -1.
    func node(at position: SIMD2<Float>) -> Int {
        var i = -1, j = -1
        for (k, line) in lines.enumerated() {
            if abs(line - position.x) < 0.5 { i = k }
            if abs(line - position.y) < 0.5 { j = k }
        }
        guard i >= 0, j >= 0 else { return -1 }
        return node(i, j)
    }

    /// Picks where to go after reaching `node`, never straight back to `previous`
    /// unless it's a dead end. Going straight is twice as likely as turning.
    func nextNode(after node: Int, from previous: Int, using rng: inout SeededGenerator) -> Int {
        let incoming = simd_normalize(position(of: node) - position(of: previous))
        var totalWeight = 0
        for k in 0..<4 {
            let candidate = neighbor(of: node, k)
            guard candidate >= 0, candidate != previous else { continue }
            totalWeight += weight(from: node, to: candidate, incoming: incoming)
        }
        guard totalWeight > 0 else { return previous }
        var pick = Int.random(in: 0..<totalWeight, using: &rng)
        for k in 0..<4 {
            let candidate = neighbor(of: node, k)
            guard candidate >= 0, candidate != previous else { continue }
            pick -= weight(from: node, to: candidate, incoming: incoming)
            if pick < 0 { return candidate }
        }
        return previous
    }

    private func weight(from node: Int, to candidate: Int, incoming: SIMD3<Float>) -> Int {
        let outgoing = simd_normalize(position(of: candidate) - position(of: node))
        return simd_dot(incoming, outgoing) > 0.9 ? 2 : 1
    }

    // MARK: - Blocks & surfaces

    /// Grid coordinates of the block nearest to `p` (may be off the grid).
    func blockCoordinates(near p: SIMD2<Float>) -> (Int, Int) {
        (Int((p.x / blockPitch).rounded()), Int((p.y / blockPitch).rounded()))
    }

    /// Block index for grid coordinates, or -1 if off the grid.
    func blockIndex(_ bx: Int, _ bz: Int) -> Int {
        guard abs(bx) <= blockGridRadius, abs(bz) <= blockGridRadius else { return -1 }
        return (bx + blockGridRadius) * blocksPerSide + (bz + blockGridRadius)
    }

    /// Index of the block whose centre is nearest `p`, clamped onto the grid.
    func nearestBlock(to p: SIMD2<Float>) -> Int {
        let (bx, bz) = blockCoordinates(near: p)
        let r = blockGridRadius
        return blockIndex(min(max(bx, -r), r), min(max(bz, -r), r))
    }

    /// True if `p` is on a raised block (sidewalk, plaza, park).
    func isOnBlock(_ p: SIMD2<Float>, margin: Float = 0) -> Bool {
        let (bx, bz) = blockCoordinates(near: p)
        guard blockIndex(bx, bz) >= 0 else { return false }
        let center = SIMD2<Float>(Float(bx), Float(bz)) * blockPitch
        let half = blockSize / 2 + margin
        return abs(p.x - center.x) < half && abs(p.y - center.y) < half
    }

    /// Height of the walkable surface at `p` (curb top on blocks, 0 on asphalt).
    func groundHeight(at p: SIMD2<Float>) -> Float {
        isOnBlock(p) ? curbHeight : 0
    }

    // MARK: - Directions

    /// 0 = +x, 1 = -x, 2 = +z, 3 = -z (matches `neighbor(of:_:)`).
    static func directionIndex(_ v: SIMD3<Float>) -> Int {
        if abs(v.x) >= abs(v.z) { return v.x >= 0 ? 0 : 1 }
        return v.z >= 0 ? 2 : 3
    }

    static func direction(_ index: Int) -> SIMD3<Float> {
        switch index {
        case 0: return SIMD3<Float>(1, 0, 0)
        case 1: return SIMD3<Float>(-1, 0, 0)
        case 2: return SIMD3<Float>(0, 0, 1)
        default: return SIMD3<Float>(0, 0, -1)
        }
    }

    /// Unit vector to the right of a horizontal direction (right-hand traffic).
    static func right(of direction: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(-direction.z, 0, direction.x)
    }
}
