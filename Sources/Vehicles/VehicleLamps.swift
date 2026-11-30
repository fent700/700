import Foundation
import SceneKit
import UIKit
import simd

/// Head and tail lamp lenses for the imported car models, which mostly ship
/// without usable lamp materials (at night every car was a black silhouette).
///
/// Once per model at load: rays are cast at the nose and the tail from in
/// front / behind, at lamp height and a little in from each side, and a thin
/// lens is placed on the bodywork where each ray lands, facing out along the
/// surface. The lenses are part of the model, so every clone (the drivable
/// cars, police and traffic) has them. They glow through `NightLights`: a
/// faint lens by day, bright (and blooming) after dark.
enum VehicleLamps {
    static let head: SCNMaterial = lens(color: UIColor(red: 1.0, green: 0.95, blue: 0.86, alpha: 1), day: 0.12, night: 3.2)
    static let tail: SCNMaterial = lens(color: UIColor(red: 0.95, green: 0.05, blue: 0.04, alpha: 1), day: 0.25, night: 2.4)

    private static func lens(color: UIColor, day: Float, night: Float) -> SCNMaterial {
        let material = SCNMaterial()
        material.name = "vehicleLamp"
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor(white: 0.08, alpha: 1)
        material.metalness.contents = 0.0
        material.roughness.contents = 0.12
        material.emission.contents = color
        NightLights.shared.register(material, day: day, night: night)
        return material
    }

    /// Adds the four lenses to `body` (centred on its bounding box, facing +Z).
    static func install(on body: SCNNode, extents: SIMD3<Float>) {
        let half = extents / 2
        let height = -half.y + extents.y * 0.42
        let inset = max(half.x - 0.32, half.x * 0.55)
        for side: Float in [-1, 1] {
            place(on: body, x: side * inset, y: height, front: true, half: half, size: SIMD2<Float>(0.3, 0.09))
            place(on: body, x: side * (inset + 0.04), y: height + extents.y * 0.06, front: false, half: half,
                  size: SIMD2<Float>(0.28, 0.08))
        }
    }

    private static func place(on body: SCNNode, x: Float, y: Float, front: Bool, half: SIMD3<Float>, size: SIMD2<Float>) {
        let direction: Float = front ? 1 : -1
        let from = SIMD3<Float>(x, y, direction * (half.z + 1.5))
        let to = SIMD3<Float>(x, y, 0)
        let hits = body.hitTestWithSegment(from: SCNVector3(from), to: SCNVector3(to), options: [
            SCNHitTestOption.backFaceCulling.rawValue: false,
            SCNHitTestOption.ignoreHiddenNodes.rawValue: true,
            SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.closest.rawValue
        ])
        var point = SIMD3<Float>(x, y, direction * (half.z - 0.02))
        var normal = SIMD3<Float>(0, 0, direction)
        if let hit = hits.first {
            point = body.simdConvertPosition(SIMD3<Float>(hit.localCoordinates), from: hit.node)
            let n = body.simdConvertVector(SIMD3<Float>(hit.localNormal), from: hit.node)
            // Keep the lens facing out of the nose / tail even on a steep or odd surface.
            if simd_length(n) > 0.01 {
                normal = simd_normalize(simd_mix(simd_normalize(n), SIMD3<Float>(0, 0, direction),
                                                 SIMD3<Float>(repeating: 0.35)))
            }
        }
        let lens = SCNNode(geometry: SCNBox(width: CGFloat(size.x), height: CGFloat(size.y), length: 0.02,
                                            chamferRadius: CGFloat(size.y * 0.45)))
        lens.name = front ? "headLamp" : "tailLamp"
        lens.geometry?.firstMaterial = front ? head : tail
        lens.castsShadow = false
        lens.simdPosition = point + normal * 0.006
        lens.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 0, 1), to: normal)
        body.addChildNode(lens)
    }
}

/// Lighting categories (`SCNNode.categoryBitMask`, `SCNLight.categoryBitMask`).
enum LightCategory {
    /// Lit by the night rig (street lamps, headlights): the ground, cars and
    /// people. Buildings aren't, so their (heavy) shaders don't carry the extra
    /// lights. Default nodes are category 1; this bit is added on top.
    static let nightLit = 1 << 3

    /// Adds `nightLit` to every node under `root`.
    static func markNightLit(_ root: SCNNode) {
        root.enumerateHierarchy { node, _ in node.categoryBitMask |= nightLit }
    }
}

/// Real light after dark, without the cost of a light per lamp: one spot light
/// for the headlights of the car the player drives, and three warm omni lights
/// that sit in the street lamps nearest the player (moved, never switched on or
/// off: changing the light set makes SceneKit recompile every lit material).
/// By day their intensity is zero.
final class NightLightRig {
    let headlight = SCNNode()
    private var lamps: [SCNNode] = []
    private var lampTargets: [Int] = []
    private var lampFade: [Float] = []
    private var choice: [Int] = []
    private var lastPick: TimeInterval = -1
    static let lampLights = 4
    /// 0 … 1: street light falling on the player / her car right now
    /// (headlights and exposure tone down under bright lamps).
    private(set) var localLight: Float = 0
    private var headlightLevel: Float = 1

    init(scene: SCNScene) {
        let spot = SCNLight()
        spot.type = .spot
        spot.color = UIColor(red: 1.0, green: 0.93, blue: 0.82, alpha: 1)
        spot.intensity = 0
        spot.spotInnerAngle = 22
        spot.spotOuterAngle = 68
        spot.attenuationStartDistance = 1
        spot.attenuationEndDistance = 42
        spot.attenuationFalloffExponent = 1.6
        spot.castsShadow = false
        spot.categoryBitMask = LightCategory.nightLit
        headlight.name = "Headlights"
        headlight.light = spot
        scene.rootNode.addChildNode(headlight)

        for k in 0..<NightLightRig.lampLights {
            let light = SCNLight()
            light.type = .omni
            light.color = UIColor(red: 1.0, green: 0.8, blue: 0.58, alpha: 1)
            light.intensity = 0
            light.attenuationStartDistance = 0.5
            light.attenuationEndDistance = 17
            light.attenuationFalloffExponent = 1.5
            light.castsShadow = false
            light.categoryBitMask = LightCategory.nightLit
            let node = SCNNode()
            node.name = "StreetLight\(k)"
            node.light = light
            node.simdPosition = SIMD3<Float>(0, -50, 0)
            scene.rootNode.addChildNode(node)
            lamps.append(node)
            lampTargets.append(-1)
            lampFade.append(0)
        }
    }

    /// After the camera moved. `car`: the car the player drives (headlights on).
    func update(darkness: Float, focus: SIMD3<Float>, lampHeads: [SIMD3<Float>], car: (any Drivable)?,
                time: TimeInterval, deltaTime: Float) {
        let night = min(max((darkness - 0.25) / 0.6, 0), 1)

        // How lit is it here? Lamp heads within ~16 m of the player / car, nearer counting more.
        var lit: Float = 0
        if night > 0 {
            for head in lampHeads {
                let dx = head.x - focus.x, dz = head.z - focus.z
                let d2 = dx * dx + dz * dz
                guard d2 < 18 * 18 else { continue }
                let d = d2.squareRoot()
                let reach: Float = head.y > 9 ? 26 : 16
                lit += max(0, 1 - d / reach) * (head.y > 9 ? 1.2 : 1)
            }
        }
        localLight = min(lit, 1) * night

        // Headlights: from the nose, aimed a little down the road; dipped under
        // bright street lights (they'd only wash out what's already lit).
        if let car, night > 0 {
            let forward = car.forwardDirection
            let position = car.worldPosition + forward * 2.1 + SIMD3<Float>(0, 0.75, 0)
            headlight.simdPosition = position
            headlight.simdLook(at: position + forward * 10 - SIMD3<Float>(0, 1.1, 0), up: SIMD3<Float>(0, 1, 0),
                               localFront: SIMD3<Float>(0, 0, -1))
            let target = 1 - 0.62 * min(lit, 1)
            headlightLevel += (target - headlightLevel) * min(deltaTime * 2.5, 1)
            headlight.light?.intensity = CGFloat(1150 * night * headlightLevel)
        } else if headlight.light?.intensity != 0 {
            headlight.light?.intensity = 0
        }

        // Street lamps nearest the player (re-picked a few times a second).
        guard night > 0, !lampHeads.isEmpty else {
            for (k, node) in lamps.enumerated() where lampFade[k] > 0 || node.light?.intensity != 0 {
                lampFade[k] = 0
                node.light?.intensity = 0
            }
            return
        }
        if time - lastPick > 0.15 || lastPick < 0 {
            lastPick = time
            choice = nearest(lampHeads, to: focus, count: lamps.count)
        }
        for k in lamps.indices {
            let wanted = k < choice.count ? choice[k] : -1
            if wanted != lampTargets[k] {
                // Fade out (quickly), then jump to the new lamp and fade in.
                lampFade[k] = max(lampFade[k] - deltaTime * 9, 0)
                if lampFade[k] == 0 {
                    lampTargets[k] = wanted
                    if wanted >= 0 {
                        let head = lampHeads[wanted]
                        lamps[k].simdPosition = head - SIMD3<Float>(0, 0.4, 0)
                        // Yard floodlight masts (13 m) throw further than street lamps (6 m).
                        lamps[k].light?.attenuationEndDistance = head.y > 9 ? 34 : 17
                    }
                }
            } else if wanted >= 0 {
                lampFade[k] = min(lampFade[k] + deltaTime * 6, 1)
            }
            let mast = lampTargets[k] >= 0 && lampHeads[lampTargets[k]].y > 9
            lamps[k].light?.intensity = CGFloat((mast ? 1000 : 620) * night * lampFade[k])
        }
    }

    private func nearest(_ heads: [SIMD3<Float>], to p: SIMD3<Float>, count: Int) -> [Int] {
        var best: [(Int, Float)] = []
        for (i, head) in heads.enumerated() {
            let d = (head.x - p.x) * (head.x - p.x) + (head.z - p.z) * (head.z - p.z)
            guard d < 3600 else { continue }                 // within 60 m
            if best.count < count {
                best.append((i, d))
                best.sort { $0.1 < $1.1 }
            } else if d < best[count - 1].1 {
                best[count - 1] = (i, d)
                best.sort { $0.1 < $1.1 }
            }
        }
        // Keep lights on the lamps they already serve (no needless swaps).
        var result = best.map(\.0)
        for (k, target) in lampTargets.enumerated() where k < result.count {
            if let at = result.firstIndex(of: target), at != k { result.swapAt(at, k) }
        }
        return result
    }
}

/// The warm pool of light every street lamp throws on the road, drawn as soft
/// additive discs under all of them in one mesh (one draw call), so a lit
/// street reads from far away. The few real lights (`NightLightRig`) only
/// cover the lamps nearest the player, which used to make lit stretches of
/// road appear as you got close. Pools sit just above the asphalt (sidewalk
/// slabs hide the part over the kerb), fade in with the dark and out by day.
final class LampPools {
    let node = SCNNode()
    private let material = SCNMaterial()
    private var applied: Float = -1

    init?(scene: SCNScene, lampHeads: [SIMD3<Float>]) {
        guard !lampHeads.isEmpty else { return nil }
        var positions: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        for head in lampHeads {
            let mast = head.y > 9
            let radius: Float = mast ? 15 : 7
            let center = SIMD3<Float>(head.x, 0.025, head.z)
            let base = UInt32(positions.count)
            for (dx, dz) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                positions.append(center + SIMD3<Float>(dx * radius, 0, dz * radius))
                uvs.append(SIMD2<Float>((dx + 1) / 2, (dz + 1) / 2))
            }
            indices += [base, base + 2, base + 1, base, base + 3, base + 2]
        }
        let vertexSource = SCNGeometrySource(vertices: positions.map { SCNVector3($0) })
        let uvSource = SCNGeometrySource(textureCoordinates: uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) })
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertexSource, uvSource], elements: [element])

        material.lightingModel = .constant
        material.diffuse.contents = LampPools.pool()
        material.blendMode = .add
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = true
        material.isDoubleSided = true
        material.diffuse.intensity = 0
        geometry.firstMaterial = material
        node.geometry = geometry
        node.name = "LampPools"
        node.castsShadow = false
        node.renderingOrder = 4
        scene.rootNode.addChildNode(node)
    }

    /// `darkness` as `EnvironmentController.darkness`.
    func update(darkness: Float) {
        let night = min(max((darkness - 0.25) / 0.6, 0), 1)
        let level = 0.42 * night
        guard abs(level - applied) > 0.005 else { return }
        applied = level
        material.diffuse.intensity = CGFloat(level)
        node.isHidden = level < 0.005
    }

    /// Warm, soft-edged disc (sodium-ish centre, falling off smoothly).
    private static func pool() -> UIImage {
        let size = 128
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let colors = [UIColor(red: 1, green: 0.78, blue: 0.5, alpha: 1).cgColor,
                          UIColor(red: 0.55, green: 0.38, blue: 0.22, alpha: 1).cgColor,
                          UIColor(red: 0.12, green: 0.08, blue: 0.04, alpha: 1).cgColor,
                          UIColor.black.cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                            locations: [0, 0.3, 0.7, 1]) else { return }
            let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
            context.cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                                 endRadius: CGFloat(size) / 2, options: [])
        }
    }
}
