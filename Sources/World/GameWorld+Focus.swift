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
        // Officers on foot: chest and legs, like anyone else.
        for cop in police?.focusOfficers(near: origin, radius: 34, limit: 4) ?? [] {
            let key = 1000 + cop.index
            if refresh || focusVisibility[key] == nil {
                focusVisibility[key] = scene.physicsWorld.rayTestWithSegment(
                    from: SCNVector3(eye), to: SCNVector3(cop.chest),
                    options: [.collisionBitMask: PhysicsCategory.world,
                              .searchMode: SCNPhysicsWorld.TestSearchMode.any.rawValue]).isEmpty
            }
            guard focusVisibility[key] == true else { continue }
            let distance = simd_distance(origin, cop.chest)
            if let s = project(cop.chest) {
                focusMarkers.append(FocusMarker(kind: .lethal, point: cop.chest, pedestrian: nil, vehicle: nil,
                                                screen: s, distance: distance, officer: cop.index))
            }
            if let s = project(cop.legs) {
                focusMarkers.append(FocusMarker(kind: .nonLethal, point: cop.legs, pedestrian: nil, vehicle: nil,
                                                screen: s, distance: distance, officer: cop.index))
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

    /// GTA 6's off-screen threat glow: armed police out of view light up the
    /// screen edge on their side, brighter while they're shooting.
    func updateThreatIndicators(camera: SCNNode, viewport: CGSize) {
        guard let overlay else { return }
        // 15 Hz is plenty for an edge glow.
        threatFrame &+= 1
        if threatFrame % 2 != 0 { return }
        guard let police, let lens = camera.camera, viewport.width > 1, viewport.height > 1 else {
            overlay.writeThreats([])
            return
        }
        let sources = police.threats()
        guard !sources.isEmpty else {
            overlay.writeThreats([])
            return
        }
        let projection = simd_float4x4(lens.projectionTransform(withViewportSize: viewport))
        let world = camera.simdWorldTransform
        let view = simd_inverse(world)
        let viewProjection = projection * view
        let eye = camera.simdWorldPosition
        var list: [OverlayFeed.Threat] = []
        for source in sources {
            let distance = simd_distance(source.position, eye)
            guard distance < 75 else { continue }
            let clip = viewProjection * SIMD4<Float>(source.position, 1)
            if clip.w > 0.1 {
                let ndc = SIMD2<Float>(clip.x, clip.y) / clip.w
                if abs(ndc.x) < 0.92, abs(ndc.y) < 0.92 { continue }        // in view: no glow
            }
            let local = view * SIMD4<Float>(source.position, 1)
            var direction = SIMD2<Float>(local.x, local.y)
            if simd_length(direction) < 0.01 { direction = SIMD2<Float>(0, -1) }
            if local.z > 0, abs(local.x) < 0.5 { direction = SIMD2<Float>(local.x, -1) }   // right behind: bottom edge
            let angle = atan2(-direction.y, direction.x)
            let firing: Float = source.sinceShot < 0.8 ? 1 : 0.45
            let near = min(max(1.15 - distance / 70, 0.3), 1)
            list.append(OverlayFeed.Threat(angle: angle, strength: firing * near))
            if list.count == 8 { break }
        }
        overlay.writeThreats(list)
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
