import Foundation
import SceneKit
import simd

/// GTA 6 Focus targets: while Focus is on (on foot), each of the nearest few
/// people in view gets a red marker on the chest (lethal) and a yellow one on
/// the legs (non-lethal: drops them), and nearby police cruisers a yellow
/// weak-point marker on a tyre. Projected to the screen every frame for the
/// HUD; aiming takes the marker nearest the reticle.
extension GameWorld {
    func updateFocusMarkers(camera: SCNNode, viewport: CGSize, player: PlayerController?) {
        focusMarkers.removeAll(keepingCapacity: true)
        defer { publishOverlay() }
        guard let player, player.vitals.isFocusing, player.controlMode == .onFoot, !player.isIncapacitated,
              let lens = camera.camera, viewport.width > 1, viewport.height > 1, let life = cityLife else {
            focusVisibility.removeAll(keepingCapacity: true)
            return
        }
        focusFrame &+= 1
        focusAspect = Float(viewport.width / viewport.height)
        let projection = simd_float4x4(lens.projectionTransform(withViewportSize: viewport))
        let viewProjection = projection * simd_inverse(camera.simdWorldTransform)
        let eye = camera.simdWorldPosition
        let refresh = focusFrame % 6 == 0

        func project(_ p: SIMD3<Float>) -> SIMD2<Float>? {
            let clip = viewProjection * SIMD4<Float>(p, 1)
            guard clip.w > 0.1 else { return nil }
            let ndc = SIMD2<Float>(clip.x, clip.y) / clip.w
            guard abs(ndc.x) < 1.05, abs(ndc.y) < 1.05 else { return nil }
            return SIMD2<Float>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5)
        }

        let origin = player.focusPosition
        for target in life.focusCandidates(near: origin, radius: 32, limit: 5) {
            let chest = target.position + SIMD3<Float>(0, 1.28, 0)
            let legs = target.position + SIMD3<Float>(0, 0.55, 0)
            if refresh || focusVisibility[target.index] == nil {
                focusVisibility[target.index] = scene.physicsWorld.rayTestWithSegment(
                    from: SCNVector3(eye), to: SCNVector3(chest),
                    options: [.collisionBitMask: PhysicsCategory.world,
                              .searchMode: SCNPhysicsWorld.TestSearchMode.any.rawValue]).isEmpty
            }
            guard focusVisibility[target.index] == true else { continue }
            let distance = simd_distance(origin, target.position)
            if let s = project(chest) {
                focusMarkers.append(FocusMarker(kind: .lethal, point: chest, pedestrian: target.index, vehicle: nil,
                                                screen: s, distance: distance))
            }
            if let s = project(legs) {
                focusMarkers.append(FocusMarker(kind: .nonLethal, point: legs, pedestrian: target.index, vehicle: nil,
                                                screen: s, distance: distance))
            }
        }
        // Weak points: a front tyre on each police cruiser within 30 m.
        for case let car as VehicleController in vehicles.vehicles where car.isPolice && car.node.parent != nil && !car.isPunctured {
            let distance = simd_distance(car.worldPosition, origin)
            guard distance < 30 else { continue }
            let wheels = car.physicsVehicle.wheels.prefix(2).map { $0.node.presentation.simdWorldPosition }
            guard let wheel = wheels.min(by: { simd_distance($0, eye) < simd_distance($1, eye) }),
                  let s = project(wheel) else { continue }
            focusMarkers.append(FocusMarker(kind: .weakPoint, point: wheel, pedestrian: nil, vehicle: car,
                                            screen: s, distance: distance))
        }
    }

    /// Where an aim ray first meets a building or car (or its far end).
    func aimRayEnd(from origin: SIMD3<Float>, direction: SIMD3<Float>, reach: Float) -> SIMD3<Float> {
        let end = origin + direction * reach
        let hits = scene.physicsWorld.rayTestWithSegment(
            from: SCNVector3(origin), to: SCNVector3(end),
            options: [.collisionBitMask: PhysicsCategory.world | PhysicsCategory.vehicle,
                      .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue])
        return hits.first.map { SIMD3<Float>($0.worldCoordinates) } ?? end
    }

    /// The marker nearest the screen centre (the reticle), within ~9% of the height.
    func focusMarkerNearestReticle(maxDistance: Float = 0.09) -> FocusMarker? {
        var best: FocusMarker?
        var bestDistance = maxDistance
        for marker in focusMarkers {
            let d = simd_length(SIMD2<Float>((marker.screen.x - 0.5) * focusAspect, marker.screen.y - 0.5))
            if d < bestDistance { bestDistance = d; best = marker }
        }
        return best
    }

    private func publishOverlay() {
        guard let overlay else { return }
        let selected = focusMarkerNearestReticle()
        let markers = focusMarkers.map { marker in
            OverlayFeed.Marker(x: marker.screen.x, y: marker.screen.y, kind: marker.kind, distance: marker.distance,
                               selected: selected.map { $0.point == marker.point } ?? false)
        }
        overlay.write(markers, sinceHit: combat.hitMarkerTime, hitLethal: combat.hitMarkerLethal)
    }
}
