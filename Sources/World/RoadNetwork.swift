import Foundation
import simd

/// The city's road grid as a graph, shared by AI traffic, pedestrians and the minimap.
///
/// Roads run along every line in `lines`, both along x (at z = line) and along z
/// (at x = line), from `-reach` to `reach`. Intersections are graph nodes; node
/// `i * count + j` sits at (lines[i], 0, lines[j]). Traffic drives on the right,
/// `laneOffset` metres from the centre line. Every query is allocation-free.
struct RoadNetwork {
    let lines: [Float]
    let reach: Float
    let roadWidth: Float
    let laneOffset: Float
    /// Centres of the city blocks (pedestrians walk loops around their sidewalks).
    let blockCenters: [SIMD2<Float>]
    let blockSize: Float
    /// Half-size of the pedestrian loop around a block centre.
    let sidewalkPath: Float
    let curbHeight: Float
    /// x where the beach starts and where the sea begins (minimap).
    let beachStart: Float
    let shoreX: Float
    let worldHalf: Float

    var count: Int { lines.count }
    var nodeCount: Int { lines.count * lines.count }

    func node(_ i: Int, _ j: Int) -> Int { i * lines.count + j }

    func position(of node: Int) -> SIMD3<Float> {
        SIMD3<Float>(lines[node / lines.count], 0, lines[node % lines.count])
    }

    /// The `k`-th of up to four neighbours (k in 0..<4), or -1 if that side is off the grid.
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

    /// Unit vector to the right of a horizontal direction (right-hand traffic).
    static func right(of direction: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(-direction.z, 0, direction.x)
    }
}
