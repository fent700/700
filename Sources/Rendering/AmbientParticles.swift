import SceneKit
import UIKit
import simd

/// Daytime air life: now and then a leaf twirling down near trees, palms and
/// shrubs (the city's vegetation points, bucketed in 8 m cells), fading out
/// at dusk. (The pollen motes are gone; leaves only.)
///
/// One small particle system on a node that follows the player a little ahead
/// of the camera. It's never removed (adding one later compiles its pipeline
/// mid-game); at night or away from plants its birth rate just drops to
/// almost nothing. Render thread.
final class AmbientParticles {
    private let node = SCNNode()
    private let canopy = SCNNode()
    private let leaves: SCNParticleSystem
    private var cells: [Int64: Float] = [:]
    private var refresh: Float = 0
    private var leafRate: Float = 0
    private var leafWind: Float = 0
    private static let cell: Float = 8

    init(scene: SCNScene, vegetation: [SIMD4<Float>]) {
        for point in vegetation {
            cells[AmbientParticles.key(point.x, point.z), default: 0] += point.w
        }

        leaves = SCNParticleSystem()
        leaves.particleImage = AmbientParticles.leaf()
        leaves.birthRate = 0.01
        leaves.birthLocation = .volume
        leaves.emitterShape = SCNBox(width: 12, height: 2.5, length: 10, chamferRadius: 0)
        leaves.particleLifeSpan = 7
        leaves.particleLifeSpanVariation = 2
        leaves.particleSize = 0.11
        leaves.particleSizeVariation = 0.03
        leaves.particleVelocity = 0.5
        leaves.particleVelocityVariation = 0.3
        leaves.emittingDirection = SCNVector3(0.3, -1, 0.15)
        leaves.spreadingAngle = 35
        leaves.particleAngularVelocity = 140
        leaves.particleAngularVelocityVariation = 120
        leaves.particleAngleVariation = 180
        leaves.orientationMode = .free
        leaves.blendMode = .alpha
        leaves.isLightingEnabled = true
        leaves.isAffectedByGravity = false
        leaves.acceleration = SCNVector3(0.08, -0.12, 0.04)
        leaves.particleColor = UIColor(red: 0.55, green: 0.62, blue: 0.24, alpha: 1)
        leaves.particleColorVariation = SCNVector4(0.06, 0.1, 0.2, 0)
        let fade = CAKeyframeAnimation()
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.1, 0.85, 1]
        leaves.propertyControllers = [.opacity: SCNParticlePropertyController(animation: fade)]

        node.name = "AmbientParticles"
        canopy.simdPosition = SIMD3<Float>(0, 4.5, 0)
        canopy.addParticleSystem(leaves)
        node.addChildNode(canopy)
        scene.rootNode.addChildNode(node)
    }

    /// `daylight` 0 (night) … 1 (sun up and visible).
    /// `wind` ~0.7 (calm) … 1.35 (gusty): leaves drift downwind, the same way the trees bend.
    func update(focus: SIMD3<Float>, cameraForward: SIMD3<Float>, daylight: Float, wind: Float, deltaTime dt: Float) {
        // In front of the camera, where they can be seen (not all round her).
        node.simdPosition = focus + cameraForward * 6 + SIMD3<Float>(0, 1.4, 0)
        refresh -= dt
        guard refresh <= 0 else { return }
        refresh = 0.5
        if abs(wind - leafWind) > 0.02 {
            leafWind = wind
            let d = FoliageShader.direction
            leaves.acceleration = SCNVector3(d.x * 0.3 * wind, -0.12, d.y * 0.3 * wind)
            leaves.emittingDirection = SCNVector3(d.x * 0.45 * wind, -1, d.y * 0.45 * wind)
        }
        // Plants within ~16 m, nearer cells counting more.
        var plants: Float = 0
        let cx = Int((focus.x / AmbientParticles.cell).rounded(.down))
        let cz = Int((focus.z / AmbientParticles.cell).rounded(.down))
        for dx in -2...2 {
            for dz in -2...2 {
                guard let weight = cells[AmbientParticles.key(cell: cx + dx, cz + dz)] else { continue }
                plants += weight * (abs(dx) + abs(dz) <= 1 ? 1 : 0.5)
            }
        }
        let day = min(max(daylight, 0), 1)
        let targetLeaves = 2.4 * min(plants / 3, 1) * day * day
        leafRate += (targetLeaves - leafRate) * 0.5
        leaves.birthRate = CGFloat(max(leafRate, 0.01))
    }

    private static func key(_ x: Float, _ z: Float) -> Int64 {
        key(cell: Int((x / cell).rounded(.down)), Int((z / cell).rounded(.down)))
    }

    private static func key(cell x: Int, _ z: Int) -> Int64 { (Int64(x) << 32) | Int64(UInt32(bitPattern: Int32(z))) }

    /// A small pointed leaf with a midrib (tinted by `particleColor`).
    private static func leaf() -> UIImage {
        let size = CGSize(width: 64, height: 64)
        return UIGraphicsImageRenderer(size: size).image { context in
            let g = context.cgContext
            g.translateBy(x: 32, y: 32)
            g.rotate(by: .pi / 4)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 0, y: -27))
            path.addQuadCurve(to: CGPoint(x: 0, y: 27), controlPoint: CGPoint(x: 21, y: 0))
            path.addQuadCurve(to: CGPoint(x: 0, y: -27), controlPoint: CGPoint(x: -21, y: 0))
            UIColor(white: 0.92, alpha: 1).setFill()
            path.fill()
            let rib = UIBezierPath()
            rib.move(to: CGPoint(x: 0, y: -24))
            rib.addLine(to: CGPoint(x: 0, y: 30))
            rib.lineWidth = 2
            UIColor(white: 0.6, alpha: 1).setStroke()
            rib.stroke()
        }
    }
}
