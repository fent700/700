import Foundation
import simd

/// Per-frame screen-space overlay from the game loop to SwiftUI: Focus target
/// markers (projected each frame) and the last hit, for the hit marker. Like
/// `MinimapFeed`, a lock-protected hand-off with fixed storage; the overlay
/// view redraws on its own display-linked timeline only while it's shown.
final class OverlayFeed: @unchecked Sendable {
    enum MarkerKind: UInt8 {
        /// Red: the chest, a lethal shot.
        case lethal
        /// Yellow: the legs, drops them (incapacitates).
        case nonLethal
        /// Yellow: a vehicle weak point (a tyre).
        case weakPoint
    }

    struct Marker {
        /// 0 … 1 across the screen, y down.
        var x: Float = 0
        var y: Float = 0
        var kind: MarkerKind = .lethal
        /// Distance in metres (markers shrink with it).
        var distance: Float = 10
        /// Nearest the reticle: the one a shot will take.
        var selected = false
    }

    /// An armed threat off screen: which way (screen angle, 0 = right, y down)
    /// and how urgent (0 … 1, 1 = shooting now).
    struct Threat {
        var angle: Float = 0
        var strength: Float = 0
    }

    struct Snapshot {
        var markers: [Marker] = []
        var threats: [Threat] = []
        /// Seconds since the player's last hit, and whether it was lethal.
        var sinceHit: Float = 9
        var hitLethal = true
    }

    static let capacity = 12

    private let lock = NSLock()
    private var markers = ContiguousArray<Marker>(repeating: Marker(), count: OverlayFeed.capacity)
    private var count = 0
    private var sinceHit: Float = 9
    private var hitLethal = true
    private var threats = ContiguousArray<Threat>(repeating: Threat(), count: 8)
    private var threatCount = 0

    // MARK: Writer (game loop)

    func writeThreats(_ newThreats: [Threat]) {
        lock.lock()
        threatCount = min(newThreats.count, threats.count)
        for i in 0..<threatCount { threats[i] = newThreats[i] }
        lock.unlock()
    }

    func write(_ newMarkers: [Marker], sinceHit: Float, hitLethal: Bool) {
        lock.lock()
        count = min(newMarkers.count, OverlayFeed.capacity)
        for i in 0..<count { markers[i] = newMarkers[i] }
        self.sinceHit = sinceHit
        self.hitLethal = hitLethal
        lock.unlock()
    }

    // MARK: Reader (main thread)

    func read(into snapshot: inout Snapshot) {
        lock.lock()
        snapshot.markers.removeAll(keepingCapacity: true)
        for i in 0..<count { snapshot.markers.append(markers[i]) }
        snapshot.sinceHit = sinceHit
        snapshot.hitLethal = hitLethal
        snapshot.threats.removeAll(keepingCapacity: true)
        for i in 0..<threatCount { snapshot.threats.append(threats[i]) }
        lock.unlock()
    }
}
