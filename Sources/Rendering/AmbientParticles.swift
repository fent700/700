import SceneKit
import UIKit
import simd

/// Daytime air life, as in GTA 6's streets: a sparse drift of sunlit pollen /
/// dust motes in the air around you, and now and then a leaf twirling down,
/// both only near trees, palms and shrubs (the city's vegetation points,
/// bucketed in 8 m cells) and fading out at dusk.
///
/// Two small particle systems on a node that follows the player a little
/// ahead of the camera. They're never removed (adding one later compiles its
/// pipeline mid-game); at night or away from plants their birth rate just
/// drops to almost nothing. Render thread.
final class AmbientParticles {
    private let node = SCNNode()
    private let canopy = SCNNode()
    private let motes: SCNParticleSystem
    private let leaves: SCNParticleSystem
    private var cells: [Int64: Float] = [:]
    private var refresh: Float = 0
    private var moteRate: Float = 0
    private var leafRate: Float = 0
    private static let cell: Float = 8

    init(scene: SCNScene, vegetation: [SIMD4<Float>]) {
        for point in vegetation {
            cells[AmbientParticles.key(point.x, point.z), default: 0] += point.w
        }

        motes = SCNParticleSystem()
        motes.particleImage = AmbientParticles.dot()
        motes.birthRate = 0.05
        motes.birthLocation = .volume
        motes.emitterShape = SCNBox(width: 13, height: 3.5, length: 9, chamferRadius: 0)
        motes.particleLifeSpan = 6
        motes.particleLifeSpanVariation = 2
        motes.particleSize = 0.05
        motes.particleSizeVariation = 0.025
        motes.particleVelocity = 0.12
        motes.particleVelocityVariation = 0.1
        motes.spreadingAngle = 180
        motes.acceleration = SCNVector3(0.02, 0.015, 0)
        motes.blendMode = .additive
        motes.isLightingEnabled = false
        motes.particleColor = UIColor(red: 1, green: 0.93, blue: 0.75, alpha: 1)
        motes.isAffectedByGravity = false
        motes.sortingMode = .none
        let twinkle = CAKeyframeAnimation()
        twinkle.values = [0, 1, 0.6, 1, 0]
        twinkle.keyTimes = [0, 0.2, 0.5, 0.8, 1]
        motes.propertyControllers = [.opacity: SCNParticlePropertyController(animation: twinkle)]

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
        node.addParticleSystem(motes)
        canopy.simdPosition = SIMD3<Float>(0, 4.5, 0)
        canopy.addParticleSystem(leaves)
        node.addChildNode(canopy)
        scene.rootNode.addChildNode(node)
    }

    /// `daylight` 0 (night) … 1 (sun up and visible).
    func update(focus: SIMD3<Float>, cameraForward: SIMD3<Float>, daylight: Float, deltaTime dt: Float) {
        // In front of the camera, where they can be seen (not all round her).
        node.simdPosition = focus + cameraForward * 6 + SIMD3<Float>(0, 1.4, 0)
        refresh -= dt
        guard refresh <= 0 else { return }
        refresh = 0.5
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
        let density = min(plants / 6, 1)
        let day = min(max(daylight, 0), 1)
        let targetMotes = (4 + 26 * density) * day
        let targetLeaves = 2.4 * min(plants / 3, 1) * day * day
        moteRate += (targetMotes - moteRate) * 0.5
        leafRate += (targetLeaves - leafRate) * 0.5
        motes.birthRate = CGFloat(max(moteRate, 0.05))
        leaves.birthRate = CGFloat(max(leafRate, 0.01))
        // Warmer glints in the low sun; nothing visible at night.
        let glow = CGFloat(0.3 + 0.7 * day)
        motes.particleColor = UIColor(red: 1 * glow, green: 0.93 * glow, blue: 0.75 * glow, alpha: glow)
    }

    private static func key(_ x: Float, _ z: Float) -> Int64 {
        key(cell: Int((x / cell).rounded(.down)), Int((z / cell).rounded(.down)))
    }

    private static func key(cell x: Int, _ z: Int) -> Int64 { (Int64(x) << 32) | Int64(UInt32(bitPattern: Int32(z))) }

    /// Soft round mote.
    private static func dot() -> UIImage {
        let size = 32
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { context in
            let colors = [UIColor.white.cgColor, UIColor(white: 1, alpha: 0.35).cgColor, UIColor(white: 1, alpha: 0).cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                            locations: [0, 0.35, 1]) else { return }
            let centre = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
            context.cgContext.drawRadialGradient(gradient, startCenter: centre, startRadius: 0, endCenter: centre,
                                                 endRadius: CGFloat(size) / 2, options: [])
        }
    }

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
