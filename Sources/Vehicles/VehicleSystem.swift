import Foundation
import simd

/// Owns every live vehicle and ticks it each frame.
final class VehicleSystem {
    private(set) var vehicles: [any Drivable] = []

    /// Registers a vehicle for updates. The caller adds it to the scene
    /// (see `GameWorld.spawnVehicle`).
    func register(_ vehicle: any Drivable) {
        vehicles.append(vehicle)
    }

    /// Called on SceneKit's render thread once per frame.
    func update(deltaTime: TimeInterval) {
        // Pooled cars taken out of the scene (see GameWorld.stash) have no physics
        // vehicle in the world: driving their wheels would touch freed physics state.
        for vehicle in vehicles where vehicle.node.parent != nil {
            vehicle.update(deltaTime: deltaTime)
        }
    }

    /// The unoccupied, (nearly) stationary vehicle with a door closest to `point`,
    /// measured horizontally, if one is within `radius`.
    func nearestEnterableVehicle(to point: SIMD3<Float>, within radius: Float,
                                 maxSpeedKmh: Float) -> (any Drivable)? {
        var best: (any Drivable)?
        var bestDistance = radius

        for vehicle in vehicles where !vehicle.isOccupied && abs(vehicle.speedKmh) <= maxSpeedKmh
            && vehicle.node.parent != nil {
            for door in vehicle.doorWorldPositions() {
                let dx = door.x - point.x
                let dz = door.z - point.z
                let distance = (dx * dx + dz * dz).squareRoot()
                if distance <= bestDistance && abs(door.y - point.y) < 2 {
                    bestDistance = distance
                    best = vehicle
                }
            }
        }
        return best
    }
}
