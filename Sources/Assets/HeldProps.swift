import Foundation
import SceneKit
import simd

/// Hand-held props (the Glock, the tactical knife): works out each model's own
/// frame from its parts, so it can be held without hand-tuned offsets.
///
/// `prepare` re-roots a model so that, in its holder node, the grip point is
/// at the origin, the barrel / blade points along +Z, the top faces +Y, and
/// it's scaled to a real size:
/// - pistol: the slide (`cima`) gives the barrel axis and length (19 cm); the
///   magazine / grip (`tambor`, `borracha`) is below and behind it, which fixes
///   down and which end is the muzzle; the hand sits between them.
/// - knife: handle → blade is forward (30 cm overall); the blade's thinnest
///   extent is its flat side; the sheath (`scabbard`) is hidden.
///
/// `place` puts it in the right hand each frame, in character space, from the
/// hand and elbow joints, so it follows the procedural arm pose.
enum HeldProps {
    enum Kind { case pistol, knife }

    static func prepare(_ content: SCNNode, kind: Kind) -> SCNNode? {
        let holder = SCNNode()
        holder.name = kind == .pistol ? "HeldPistol" : "HeldKnife"
        let pivot = SCNNode()
        holder.addChildNode(pivot)
        pivot.addChildNode(content)

        func box(_ words: [String]) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            var found = false
            content.enumerateHierarchy { node, _ in
                guard let geometry = node.geometry else { return }
                let names = ([node.name ?? "", node.parent?.name ?? "", node.parent?.parent?.name ?? ""]
                             + geometry.materials.map { $0.name ?? "" }).joined(separator: " ").lowercased()
                guard words.contains(where: { names.contains($0) }) else { return }
                let (boxMin, boxMax) = geometry.boundingBox
                let a = SIMD3<Float>(boxMin), b = SIMD3<Float>(boxMax)
                for corner in 0..<8 {
                    let local = SIMD3<Float>(corner & 1 == 0 ? a.x : b.x, corner & 2 == 0 ? a.y : b.y, corner & 4 == 0 ? a.z : b.z)
                    let q = node.simdConvertPosition(local, to: holder)
                    lo = simd_min(lo, q); hi = simd_max(hi, q)
                    found = true
                }
            }
            return found ? (lo, hi) : nil
        }
        func center(_ b: (min: SIMD3<Float>, max: SIMD3<Float>)) -> SIMD3<Float> { (b.min + b.max) / 2 }
        func longestAxis(_ b: (min: SIMD3<Float>, max: SIMD3<Float>)) -> SIMD3<Float> {
            let s = b.max - b.min
            return s.x >= s.y && s.x >= s.z ? SIMD3<Float>(1, 0, 0) : (s.y >= s.z ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1))
        }
        func shortestAxis(_ b: (min: SIMD3<Float>, max: SIMD3<Float>)) -> SIMD3<Float> {
            let s = b.max - b.min
            return s.x <= s.y && s.x <= s.z ? SIMD3<Float>(1, 0, 0) : (s.y <= s.z ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1))
        }

        var forward: SIMD3<Float>
        var up: SIMD3<Float>
        var grip: SIMD3<Float>
        var scale: Float
        switch kind {
        case .pistol:
            guard let slide = box(["cima"]) ?? box(["glock"]), let mag = box(["tambor", "borracha"]) else { return nil }
            let axis = longestAxis(slide)
            let toGrip = center(mag) - center(slide)
            let along = simd_dot(toGrip, axis)
            var down = toGrip - axis * along
            if simd_length(down) < 1e-5 { down = SIMD3<Float>(0, -1, 0) }
            down = simd_normalize(down)
            forward = along > 0 ? -axis : axis          // the grip is behind the muzzle
            up = -down
            let slideLength = simd_dot(slide.max - slide.min, axis)
            // Hand: below the rear of the slide, a third of the way down to the magazine centre.
            grip = center(slide) + axis * along * 0.6 + down * simd_length(toGrip - axis * along) * 0.45
            scale = 0.19 / max(slideLength, 1e-4)
        case .knife:
            guard let blade = box(["blade"]), let handle = box(["handle"]) else { return nil }
            content.enumerateHierarchy { node, _ in
                let names = ([node.name ?? ""] + (node.geometry?.materials.map { $0.name ?? "" } ?? [])).joined().lowercased()
                if names.contains("scabbard") || names.contains("sheath") { node.isHidden = true }
            }
            forward = simd_normalize(center(blade) - center(handle))
            var side = shortestAxis(blade)
            side = simd_normalize(side - forward * simd_dot(side, forward))
            up = simd_normalize(simd_cross(forward, side))
            grip = center(handle)
            scale = 0.15 / max(simd_distance(center(blade), center(handle)), 1e-4)
        }
        // Rotation taking the model's (right, up, forward) onto (+X, +Y, +Z).
        let right = simd_normalize(simd_cross(up, forward))
        up = simd_normalize(simd_cross(forward, right))
        let basis = simd_float3x3(right, up, forward)          // columns: model axes
        let rotation = simd_quatf(basis.transpose)             // model → canonical
        pivot.simdOrientation = rotation
        pivot.simdScale = SIMD3<Float>(repeating: scale)
        pivot.simdPosition = -(rotation.act(grip) * scale)
        holder.enumerateHierarchy { node, _ in node.castsShadow = true }
        return holder
    }

    /// Positions `prop` (prepared above, a child of the character-space node) in
    /// the right hand. `hand` / `elbow` are character-space joint positions.
    static func place(_ prop: SCNNode, kind: Kind, hand: SIMD3<Float>, elbow: SIMD3<Float>) {
        let forearm = simd_normalize(hand - elbow + SIMD3<Float>(0, 0, 1e-5))
        var forward: SIMD3<Float>
        switch kind {
        case .pistol: forward = forearm
        case .knife: forward = simd_normalize(forearm + SIMD3<Float>(0, 0.9, 0))
        }
        var up = SIMD3<Float>(0, 1, 0) - forward * simd_dot(SIMD3<Float>(0, 1, 0), forward)
        if simd_length(up) < 1e-3 { up = SIMD3<Float>(0, 0, -1) }
        up = simd_normalize(up)
        let right = simd_normalize(simd_cross(up, forward))
        let orientation = simd_quatf(simd_float3x3(right, simd_cross(forward, right), forward))
        prop.simdOrientation = orientation
        // The palm is ~7 cm past the wrist joint, a little below the forearm line.
        prop.simdPosition = hand + forearm * 0.07 - up * 0.015
    }
}
