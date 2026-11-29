import Foundation
import simd

/// Hand-off between the game loop (writer, every frame) and the SwiftUI
/// minimap (reader, 30 Hz on the main thread). Deliberately not an
/// ObservableObject: `MinimapTicker` polls `generation` from a display link and
/// bumps one observable counter only when a new frame was written, so the map
/// redraws exactly when the world moved. Fixed-capacity storage on both sides:
/// neither the writer nor `read(into:)` allocates.
final class MinimapFeed: @unchecked Sendable {
    enum BlipKind: UInt8 {
        case traffic
        case parkedCar
        case pedestrian
        /// Police, shown only during Focus (GTA 6 keeps cops off the radar).
        case police
        case policeHelicopter
    }

    /// The wanted area on the radar.
    enum ZoneStyle: UInt8 {
        case none
        /// A report came in: a faint white area round the scene.
        case reported
        /// The red search area (stars flashing).
        case search
    }

    struct Blip {
        var x: Float = 0
        var z: Float = 0
        /// Unit heading (world x, z); drawn as the blip's orientation.
        var hx: Float = 0
        var hz: Float = 1
        var kind: BlipKind = .traffic
    }

    struct Snapshot {
        var isLive = false
        var player = SIMD2<Float>(0, 0)
        /// Unit vector the player / car faces (world x, z).
        var heading = SIMD2<Float>(0, 1)
        /// Unit vector the camera looks along (world x, z); the map rotates so this points up.
        var cameraForward = SIMD2<Float>(0, -1)
        var speedKmh: Float = 0
        var blips: [Blip] = []
        var zoneCenter = SIMD2<Float>(0, 0)
        var zoneRadius: Float = 0
        var zoneStyle = ZoneStyle.none
        /// Seen by police: the whole radar tints red-pink (the manhunt look).
        var manhunt = false
        /// Focus is on: police blips show, the radar tints purple.
        var focus = false
    }

    static let capacity = 48

    private let lock = NSLock()
    private var live = false
    private var player = SIMD2<Float>(0, 0)
    private var heading = SIMD2<Float>(0, 1)
    private var cameraForward = SIMD2<Float>(0, -1)
    private var speedKmh: Float = 0
    private var blips = ContiguousArray<Blip>(repeating: Blip(), count: MinimapFeed.capacity)
    private var blipCount = 0
    private var zoneCenter = SIMD2<Float>(0, 0)
    private var zoneRadius: Float = 0
    private var zoneStyle = ZoneStyle.none
    private var manhunt = false
    private var focus = false
    private var staticRoads: RoadNetwork?
    private var frameGeneration: UInt64 = 0

    /// Bumped by every `begin`; the ticker compares it to decide whether to redraw.
    var generation: UInt64 { lock.withLock { frameGeneration } }

    /// Static map content, set once when the world is built.
    var roads: RoadNetwork? {
        get { lock.withLock { staticRoads } }
        set { lock.withLock { staticRoads = newValue } }
    }

    // MARK: Writer (game loop)

    /// Starts a frame: player state, and clears the blips.
    func begin(player: SIMD3<Float>, heading: SIMD3<Float>, cameraForward: SIMD3<Float>, speedKmh: Float) {
        lock.lock()
        live = true
        self.player = SIMD2<Float>(player.x, player.z)
        self.heading = MinimapFeed.flat(heading, fallback: self.heading)
        self.cameraForward = MinimapFeed.flat(cameraForward, fallback: self.cameraForward)
        self.speedKmh = speedKmh
        blipCount = 0
        frameGeneration &+= 1
        lock.unlock()
    }

    /// Wanted state for this frame (call after `begin`).
    func setWanted(zone center: SIMD3<Float>, radius: Float, style: ZoneStyle, manhunt: Bool, focus: Bool) {
        lock.lock()
        zoneCenter = SIMD2<Float>(center.x, center.z)
        zoneRadius = radius
        zoneStyle = style
        self.manhunt = manhunt
        self.focus = focus
        lock.unlock()
    }

    func add(_ position: SIMD3<Float>, heading: SIMD3<Float> = SIMD3<Float>(0, 0, 1), kind: BlipKind) {
        let h = MinimapFeed.flat(heading, fallback: SIMD2<Float>(0, 1))
        lock.lock()
        if blipCount < MinimapFeed.capacity {
            blips[blipCount] = Blip(x: position.x, z: position.z, hx: h.x, hz: h.y, kind: kind)
            blipCount += 1
        }
        lock.unlock()
    }

    // MARK: Reader (main thread)

    /// Copies the latest frame into `snapshot` without allocating (its blip
    /// array keeps its capacity between calls).
    func read(into snapshot: inout Snapshot) {
        lock.lock()
        snapshot.isLive = live
        snapshot.player = player
        snapshot.heading = heading
        snapshot.cameraForward = cameraForward
        snapshot.speedKmh = speedKmh
        snapshot.zoneCenter = zoneCenter
        snapshot.zoneRadius = zoneRadius
        snapshot.zoneStyle = zoneStyle
        snapshot.manhunt = manhunt
        snapshot.focus = focus
        snapshot.blips.removeAll(keepingCapacity: true)
        for i in 0..<blipCount { snapshot.blips.append(blips[i]) }
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(isLive: live, player: player, heading: heading, cameraForward: cameraForward,
                     speedKmh: speedKmh, blips: Array(blips[0..<blipCount]), zoneCenter: zoneCenter,
                     zoneRadius: zoneRadius, zoneStyle: zoneStyle, manhunt: manhunt, focus: focus)
        }
    }

    private static func flat(_ v: SIMD3<Float>, fallback: SIMD2<Float>) -> SIMD2<Float> {
        let f = SIMD2<Float>(v.x, v.z)
        let length = simd_length(f)
        return length > 1e-4 ? f / length : fallback
    }
}
