import Foundation
import SceneKit
import simd

/// The playable world: the scene graph plus world-level systems.
final class GameWorld {
    let scene: SCNScene
    let vehicles = VehicleSystem()
    /// Time of day, sun / moon, sky dome, haze and image-based lighting.
    let environment: EnvironmentController
    /// Distance-based mesh / material switching for city chunks, cars and hero palms.
    let lod: LODSystem
    /// Estimated draw calls for the batched city at full detail (0 without a city).
    let cityDrawCalls: Int

    /// Pooled AI traffic and pedestrians (nil without a city).
    let cityLife: CityLifeSystem?
    /// Road graph (also drawn by the minimap).
    let roads: RoadNetwork?

    var sun: SCNNode { environment.sun }
    private let lodLibrary: LODLibrary?

    /// Wanted level and the player's attacks (see `WantedSystem`, `CombatSystem`).
    let wanted: WantedSystem
    let combat: CombatSystem
    /// VCPD cruisers chasing a wanted player (nil without a police model or roads).
    private(set) var police: PoliceDispatch?
    /// Spec and model for each loaded car, in the order traffic cycles through them
    /// (traffic car i uses entry i % count), so a jacked car becomes the same car.
    private let vehicleCatalog: [(spec: VehicleSpec, model: VehicleModelAsset?)]
    /// Drivable copies made from jacked traffic, reused per model.
    private var jackedVehicles: [Int: [VehicleController]] = [:]

    /// Focus targets on screen this frame (see `GameWorld+Focus`).
    struct FocusMarker {
        var kind: OverlayFeed.MarkerKind
        var point: SIMD3<Float>
        var pedestrian: Int?
        var vehicle: VehicleController?
        /// 0 … 1, y down.
        var screen: SIMD2<Float>
        var distance: Float
        /// Index into `PoliceDispatch.officers`.
        var officer: Int? = nil
    }
    var focusMarkers: [FocusMarker] = []
    var focusAspect: Float = 2
    var focusFrame = 0
    var threatFrame = 0
    /// Line-of-sight cache for Focus (pedestrian index → clear, refreshed every few frames).
    var focusVisibility: [Int: Bool] = [:]
    /// Written for the HUD overlay (markers, hit marker).
    var overlay: OverlayFeed?
    /// Focus rim-glow materials (installed at load) and the current glow, 0 … 1.
    var focusGlowPeople: [SCNMaterial] = []
    var focusGlowPolice: [SCNMaterial] = []
    var focusGlow: Float = 0
    /// Vignette, edge blur and low-health vision (composite pass).
    var vision = PlayerVision()
    /// Daytime pollen / dust motes and falling leaves near plants.
    private var ambientParticles: AmbientParticles?
    /// Light pools under every street lamp at night (one draw call).
    private var lampPools: LampPools?
    private var lampHalos: LampHalos?

    // Minimap heading, smoothed so the arrow turns instead of snapping.
    private var minimapHeadingAngle: Float = 0
    private var minimapHeadingReady = false

    /// Entities hidden by culling this frame (chunks, dynamic LOD entities, pedestrians), for the HUD.
    var culledCount: Int { lod.counts.culled + (cityLife?.culledPedestrians ?? 0) }
    /// Draw calls submitted for visible city chunks and LOD entities this frame.
    var visibleDrawCalls: Int { lod.counts.drawCalls }

    // Last frame's view, used by the traffic update that runs before physics.
    private var lastFocus = SIMD3<Float>(0, 0, 9)
    /// Street-lamp heads and the reusable buffers that pick the nearest few for road reflections.
    private var lampHeads: [SIMD3<Float>] = []
    /// Static cover (crates, barriers, dumpsters, containers) for police on foot.
    private(set) var coverPoints: [CoverPoint] = []
    /// Headlights and the street lamps nearest the player, after dark.
    private var nightLights: NightLightRig?
    private var lampBest: [SIMD4<Float>] = []
    private var lampSelection: [SIMD4<Float>] = []
    private var lampFrame = 0
    private var ambientOcclusion: Float = 0.9
    private var appliedAmbientOcclusion: Float = -1
    private var lightShaftScale: Float = 1
    private var lastCameraForward = SIMD3<Float>(0, 0, -1)
    private var lastOnFootPlayer: SIMD3<Float>?
    private var lastDeltaTime: Float = 0
    private static let groundRayOptions: [SCNPhysicsWorld.TestOption: Any] = [
        .collisionBitMask: NSNumber(value: PhysicsCategory.walkable)
    ]

    /// Where the player starts (capsule centre), on the plaza south of the fountain.
    let playerSpawnPoint = SIMD3<Float>(0, 1.2, 9)

    /// Spin rate for the test block (radians per second).
    private let water: SCNMaterial?
    private var waterTime: Float = 0

    /// Builds the world. Anything missing from `assets` falls back to a placeholder
    /// (flat grey ground, no city, box car).
    init(assets: GameAssets) {
        let render = RenderSettings.current
        let scene = SCNScene()
        let timeOfDay = TimeOfDay(startHour: GameConfig.timeOfDayStartHour,
                                  dayLengthMinutes: GameConfig.dayLengthMinutes,
                                  cycles: GameConfig.timeOfDayCycles)
        let environment = EnvironmentController(scene: scene, settings: render, timeOfDay: timeOfDay)
        let lod = LODSystem(settings: render)

        let size = CGFloat(GameConfig.worldSize)
        let groundCollider = WorldBuilder.makeGroundCollider(size: size)
        let walls = WorldBuilder.makeBoundaryWalls(size: size)

        for node in [groundCollider, walls] {
            scene.rootNode.addChildNode(node)
        }

        if let city = assets.city {
            lampHeads = city.lampHeads
            coverPoints = city.coverPoints
            if !city.vegetationPoints.isEmpty {
                ambientParticles = AmbientParticles(scene: scene, vegetation: city.vegetationPoints)
            }
            lampPools = LampPools(scene: scene, lampHeads: city.lampHeads)
            lampHalos = LampHalos(scene: scene, lampHeads: city.lampHeads)
            // The city brings its own paved ground, beach and ocean.
            for node in city.chunks + city.colliders + city.heroNodes {
                scene.rootNode.addChildNode(node)
            }
            if let ocean = city.ocean {
                scene.rootNode.addChildNode(ocean)
            }
            city.chunkLODs.forEach(lod.registerStatic)
            if let library = assets.lod {
                for palm in city.heroNodes {
                    lod.registerDynamic(palm, library: library, radius: 3)
                }
            }
        } else {
            scene.rootNode.addChildNode(WorldBuilder.makeGround(size: size))
        }

        var cityLife: CityLifeSystem?
        if let roads = assets.city?.roads {
            let life = CityLifeSystem(scene: scene, roads: roads, vehicleModels: assets.vehicles.map { $0.model },
                                      pedModels: assets.peds)
            if let library = assets.lod {
                // AI cars never use the full-detail meshes: mid detail is plenty for traffic.
                for node in life.trafficNodes {
                    lod.registerDynamic(node, library: library, radius: 2.5, minimumLevel: .mid)
                }
            }
            cityLife = life
        }

        self.scene = scene
        self.cityLife = cityLife
        self.roads = assets.city?.roads
        self.environment = environment
        self.lod = lod
        self.lodLibrary = assets.lod
        self.cityDrawCalls = assets.city?.drawCallEstimate ?? 0
        self.water = assets.city?.water
        self.vehicleCatalog = assets.vehicles.map { ($0.spec, $0.model) }
        let wanted = WantedSystem()
        self.wanted = wanted
        self.combat = CombatSystem(scene: scene, cityLife: cityLife, wanted: wanted)

        if assets.vehicles.isEmpty {
            spawnVehicle(spec: .testCompact, model: nil, at: SIMD3<Float>(16.1, 0, 0), yaw: Float.pi)
        } else {
            for vehicle in assets.vehicles {
                spawnVehicle(spec: vehicle.spec, model: vehicle.model, at: vehicle.spawnPosition, yaw: vehicle.spawnYaw)
            }
        }
        if roads != nil, let cop = assets.vehicles.first(where: GameWorld.isPoliceCar) {
            let dispatch = PoliceDispatch(world: self, spec: cop.spec, model: cop.model)
            police = dispatch
            dispatch.configureOfficers(models: assets.peds, covers: coverPoints)
            dispatch.prewarm()
            let model = cop.model
            focusGlowPolice = FocusHighlight.materials(under: [model.body] + model.wheels.map(\.mesh), library: assets.lod)
                .filter { FocusHighlight.install(on: $0, tint: FocusHighlight.police) }
                + dispatch.officerMaterials
        }
        focusGlowPeople = assets.peds.flatMap { $0.geometry.materials }
            .filter { FocusHighlight.install(on: $0, tint: FocusHighlight.people) }
        combat.police = police
        combat.vehicleForNode = { [weak self] node in
            guard let self else { return nil }
            var current: SCNNode? = node
            while let n = current {
                for case let car as VehicleController in self.vehicles.vehicles where car.node === n { return car }
                current = n.parent
            }
            return nil
        }
        combat.isPoliceNode = { [weak self] node in
            guard let self else { return false }
            var current: SCNNode? = node
            while let n = current {
                if self.vehicles.vehicles.contains(where: { ($0 as? VehicleController)?.isPolice == true && $0.node === n }) {
                    return true
                }
                current = n.parent
            }
            return false
        }
    }

    private static func isPoliceCar(_ vehicle: LoadedVehicle) -> Bool {
        let name = (vehicle.spec.displayName + " " + (vehicle.spec.modelFileName ?? "")).lowercased()
        return name.contains("police") || name.contains("vcpd")
    }

    // MARK: - Carjacking, police pool

    /// Swaps AI car `index` for a drivable copy at the same spot (the traffic car
    /// is parked out of the scene first so the two never overlap).
    func claimTrafficCar(_ index: Int) -> VehicleController? {
        guard let life = cityLife else { return nil }
        let pose = life.carPose(index)
        life.releaseJackedCar(index)
        guard !vehicleCatalog.isEmpty else { return nil }
        let model = pose.model % vehicleCatalog.count
        let entry = vehicleCatalog[model]
        var pool = jackedVehicles[model] ?? []
        let car: VehicleController
        // Reuse a copy the player left behind if it's out of the way, else make one (≤ 2 per model).
        if let idle = pool.first(where: { !$0.isOccupied && simd_distance($0.worldPosition, pose.position) > 30 }),
           pool.count >= 2 {
            car = idle
            unstash(car, at: pose.position, yaw: pose.yaw)
        } else {
            car = spawnVehicle(spec: entry.spec, model: entry.model, at: pose.position, yaw: pose.yaw)
            pool.append(car)
            jackedVehicles[model] = pool
        }
        car.isLocked = false
        print("[Jack] car \(index) -> drivable \(entry.spec.displayName)")
        return car
    }

    /// Wanted level, police and attack effects (render thread, after the player's update).
    func updateCrime(deltaTime: TimeInterval, player: PlayerController) {
        let dt = Float(deltaTime)
        combat.update(deltaTime: dt)
        let driven = player.drivenVehicle
        if let police {
            let state = PoliceDispatch.PlayerState(position: player.focusPosition, forward: player.focusForward,
                                                   velocity: player.focusVelocity, vehicle: driven,
                                                   onFoot: player.controlMode == .onFoot,
                                                   standingStill: player.isStandingStill && !player.isIncapacitated,
                                                   night: environment.darkness)
            police.update(deltaTime: dt, wanted: wanted, player: state, cameraForward: lastCameraForward,
                          onShot: { [weak player] damage, _ in
                              guard let player, !player.debugIgnorePolice else { return }
                              player.takeDamage(damage)
                          },
                          onBusted: { [weak player] in
                              self.wanted.busted()
                              self.police?.standDownAll()
                              player?.busted()
                          })
            player.arrestProgress = police.arrestProgress
        }
        wanted.update(deltaTime: dt, player: player.focusPosition, vehicle: driven.map { ObjectIdentifier($0) },
                      armed: player.weapon != 0 && player.controlMode == .onFoot,
                      policeSeePlayer: (police?.seesPlayer ?? false) && !player.isDead, cityLife: cityLife)
    }

    /// Takes a car out of the scene and the physics world (pooled police cars).
    /// Pooled things that aren't drawn yet (police pool), to warm up at load.
    var warmupNodes: [SCNNode] { police?.warmupNodes ?? [] }
    func finishWarmup() { police?.finishWarmup() }

    func stash(_ vehicle: VehicleController) {
        guard vehicle.node.parent != nil else { return }
        scene.physicsWorld.removeBehavior(vehicle.physicsVehicle)
        vehicle.node.removeFromParentNode()
        vehicle.isOccupied = true          // not enterable while away
    }

    /// Puts a stashed (or any) car back at `position`, at rest.
    func unstash(_ vehicle: VehicleController, at position: SIMD3<Float>, yaw: Float) {
        vehicle.node.simdPosition = SIMD3<Float>(position.x, max(position.y, 0) + vehicle.spawnHeight, position.z)
        vehicle.node.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        vehicle.node.physicsBody?.velocity = SCNVector3Zero
        vehicle.node.physicsBody?.angularVelocity = SCNVector4Zero
        vehicle.clearFlip()
        vehicle.repairTyres()
        vehicle.input = .neutral
        if vehicle.node.parent == nil {
            scene.rootNode.addChildNode(vehicle.node)
            scene.physicsWorld.addBehavior(vehicle.physicsVehicle)
        }
        vehicle.node.physicsBody?.resetTransform()
        vehicle.isOccupied = vehicle.isPolice
    }

    // MARK: - Vehicles

    /// Adds a drivable car to the scene and physics world. `position.y` is raised
    /// so the wheels start just above the ground.
    @discardableResult
    /// `minimumLevel`: most detailed LOD allowed (police cruisers use mid
    /// detail: no clear coat, a fraction of the triangles; there can be six).
    func spawnVehicle(spec: VehicleSpec, model: VehicleModelAsset?, at position: SIMD3<Float>,
                      yaw: Float, minimumLevel: LODGeometrySet.Level = .high) -> VehicleController {
        let vehicle = VehicleController(spec: spec, model: model)
        vehicle.node.simdPosition = SIMD3<Float>(position.x, max(position.y, vehicle.spawnHeight), position.z)
        vehicle.node.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        // The chassis must be in the scene before its physics behaviour is added.
        scene.rootNode.addChildNode(vehicle.node)
        scene.physicsWorld.addBehavior(vehicle.physicsVehicle)
        vehicles.register(vehicle)
        if let lodLibrary {
            lod.registerDynamic(vehicle.node, library: lodLibrary, radius: 2.5, minimumLevel: minimumLevel)
        }
        return vehicle
    }

    // MARK: - Queries

    /// True if a walkable surface lies within `distance` straight below `point`.
    func hasGround(below point: SIMD3<Float>, within distance: Float) -> Bool {
        let from = SCNVector3(x: point.x, y: point.y, z: point.z)
        let to = SCNVector3(x: point.x, y: point.y - distance, z: point.z)
        return !scene.physicsWorld.rayTestWithSegment(from: from, to: to, options: GameWorld.groundRayOptions).isEmpty
    }

    // MARK: - Update

    /// Called on SceneKit's render thread once per frame, before physics.
    func update(deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        lastDeltaTime = dt
        environment.update(deltaTime: dt)

        // Drift the ocean ripples (UVs are in metres; ripples tile every 8 m).
        if let water {
            waterTime = (waterTime + dt).truncatingRemainder(dividingBy: 800)
            let scroll = SCNMatrix4MakeTranslation(waterTime * 0.05, waterTime * 0.03, 0)
            water.normal.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeScale(1 / 8, 1 / 8, 1), scroll)
        }

        vehicles.update(deltaTime: deltaTime)
        cityLife?.updateTraffic(deltaTime: dt, focus: lastFocus, cameraForward: lastCameraForward,
                                onFootPlayer: lastOnFootPlayer, vehicles: vehicles,
                                physicsWorld: scene.physicsWorld)
    }

    /// Called on SceneKit's render thread after physics, once the camera has
    /// moved: sky dome follows the camera, exposure tracks the time of day,
    /// every LOD entity re-checks its distance, pedestrians walk and the
    /// minimap gets this frame's positions.
    func updateView(camera: SCNNode, renderer: (any SCNSceneRenderer)?, player: PlayerController?,
                    minimap: MinimapFeed?) {
        environment.updateView(camera: camera)
        let cameraPosition = camera.simdWorldPosition
        let viewport = renderer?.currentViewport.size ?? .zero
        updateLightShafts(camera: camera, viewport: viewport)
        if let technique = (renderer as? SCNTechniqueSupport)?.technique {
            var lighting = AtmosphereTechnique.Lighting()
            lighting.toSun = environment.toSun
            lighting.sunVisibility = environment.sunVisibility
            let sun = environment.sunColor
            lighting.sunColor = SIMD3<Float>(pow(sun.x, 2.2), pow(sun.y, 2.2), pow(sun.z, 2.2))
            lighting.sunGlow = environment.sunGlow
            lighting.hazeColor = environment.hazeColor
            lighting.hazeDensity = environment.hazeDensity
            lighting.reflections = reflectionsEnabled
            var look = AtmosphereTechnique.Vision()
            if let player {
                look = vision.update(deltaTime: lastDeltaTime, health: player.vitals.health,
                                     sinceDamage: player.vitals.sinceDamage, dead: player.isDead,
                                     speedKmh: player.vehicleSpeedKmh, driving: player.controlMode == .driving,
                                     aiming: player.isAiming, focusing: player.vitals.isFocusing,
                                     fade: player.screenFade, wheelOpen: player.weaponWheelOpen)
            }
            AtmosphereTechnique.update(technique, camera: camera, viewport: viewport, lighting: lighting, vision: look)
        }
        if let lens = camera.camera, abs(ambientOcclusion - appliedAmbientOcclusion) > 0.001 {
            appliedAmbientOcclusion = ambientOcclusion
            lens.screenSpaceAmbientOcclusionIntensity = CGFloat(ambientOcclusion)
        }
        lampFrame &+= 1
        if lampFrame % 4 == 0 { updateLampReflections(camera: cameraPosition, forward: camera.simdWorldFront) }
        let frustum = ViewFrustum(camera: camera, viewport: viewport)
        lod.update(cameraPosition: cameraPosition, frustum: frustum, lightTravel: environment.lightTravel)

        let front = camera.simdWorldFront
        let flat = SIMD3<Float>(front.x, 0, front.z)
        if simd_length_squared(flat) > 1e-6 { lastCameraForward = simd_normalize(flat) }
        let focus = player?.focusPosition ?? cameraPosition
        lastFocus = focus
        if nightLights == nil { nightLights = NightLightRig(scene: scene) }
        nightLights?.update(darkness: environment.darkness, focus: focus, camera: cameraPosition, frustum: frustum,
                            lampHeads: lampHeads, car: player?.drivenVehicle, time: CACurrentMediaTime(),
                            deltaTime: lastDeltaTime)
        environment.localLight = nightLights?.localLight ?? 0
        lampPools?.update(darkness: environment.darkness)
        lampHalos?.update(darkness: environment.darkness)
        police?.cameraPosition = cameraPosition
        // Wind (trees, palms, shrubs and the falling leaves) follows the cloud cover.
        let wind = FoliageShader.strength(forCoverage: environment.cloudCoverage)
        FoliageShader.setStrength(wind)
        ambientParticles?.update(focus: focus, cameraForward: lastCameraForward,
                                 daylight: environment.sunVisibility, wind: wind, deltaTime: lastDeltaTime)
        lastOnFootPlayer = player?.controlMode == .onFoot ? focus : nil
        cityLife?.playerOnFoot = player?.isIncapacitated == false ? lastOnFootPlayer : nil
        if let player, let life = cityLife, life.onPunchPlayer == nil {
            life.onPunchPlayer = { [weak player] from in player?.takePunch(from: from) }
        }

        cityLife?.updatePedestrians(deltaTime: lastDeltaTime, focus: focus, cameraForward: lastCameraForward,
                                    vehicles: vehicles, frustum: frustum)
        updateThreatIndicators(camera: camera, viewport: viewport)
        updateFocusMarkers(camera: camera, viewport: viewport, player: player)
        // Focus rim glow on people and cruisers: fades in / out over ~0.25 s
        // (a step per frame, so the slowed-down clock doesn't drag it out).
        let glowTarget: Float = (player?.vitals.isFocusing == true && player?.controlMode == .onFoot) ? 1 : 0
        if focusGlow != glowTarget {
            focusGlow = glowTarget > focusGlow ? min(focusGlow + 0.13, 1) : max(focusGlow - 0.13, 0)
            FocusHighlight.set(focusGlow * 1.1, on: focusGlowPeople)
            FocusHighlight.set(focusGlow, on: focusGlowPolice)
        }

        if let minimap, let player {
            let heading = smoothedMinimapHeading(player: player)
            minimap.begin(player: focus, heading: heading, cameraForward: lastCameraForward,
                          speedKmh: abs(player.vehicleSpeedKmh))
            let focusing = player.vitals.isFocusing
            let status = wanted.status
            let style: MinimapFeed.ZoneStyle = status == .reported ? .reported
                : (status == .searching || status == .cooling ? .search : .none)
            minimap.setWanted(zone: wanted.lastKnown, radius: wanted.zoneRadius, style: style,
                              manhunt: status == .seen, focus: focusing)
            // Police first (the feed is capacity-limited), and only in Focus.
            if focusing, let police {
                for blip in police.blips() {
                    minimap.add(blip.position, heading: blip.forward, kind: blip.air ? .policeHelicopter : .police)
                }
            }
            cityLife?.writeBlips(to: minimap)
            let driven = player.drivenVehicle
            for vehicle in vehicles.vehicles where vehicle !== driven && vehicle.node.parent != nil
                && (vehicle as? VehicleController)?.isPolice != true {
                minimap.add(vehicle.worldPosition, heading: vehicle.forwardDirection, kind: .parkedCar)
            }
        }
    }

    /// The player arrow follows the direction of travel (the car's velocity when
    /// rolling forward, the walking direction on foot), eased so it rotates smoothly.
    private func smoothedMinimapHeading(player: PlayerController) -> SIMD3<Float> {
        var direction = player.focusForward
        let velocity = player.focusVelocity
        let flat = SIMD3<Float>(velocity.x, 0, velocity.z)
        let speed = simd_length(flat)
        let moving: Float = player.controlMode == .driving ? 1.5 : 0.6
        if speed > moving, simd_dot(flat / speed, direction) > -0.2 || player.controlMode == .onFoot {
            direction = flat / speed
        }
        let target = atan2(direction.x, direction.z)
        if !minimapHeadingReady {
            minimapHeadingAngle = target
            minimapHeadingReady = true
        } else {
            minimapHeadingAngle += shortestAngle(from: minimapHeadingAngle, to: target)
                * smoothingFactor(9, max(lastDeltaTime, 1.0 / 60))
            minimapHeadingAngle = shortestAngle(from: 0, to: minimapHeadingAngle)
        }
        return SIMD3<Float>(sin(minimapHeadingAngle), 0, cos(minimapHeadingAngle))
    }

    /// Sun position on screen and shaft strength for `DisplayGradePass`: strongest
    /// with a low sun in view, gone when the sun is behind the camera or set.
    private func updateLightShafts(camera: SCNNode, viewport: CGSize) {
        var state = LightShaftSource.State()
        if let lens = camera.camera, viewport.width > 1, viewport.height > 1, lightShaftScale > 0 {
            let projection = simd_float4x4(lens.projectionTransform(withViewportSize: viewport))
            let view = simd_inverse(camera.simdWorldTransform)
            let toSun = environment.toSun
            let clip = projection * view * SIMD4<Float>(toSun, 0)
            if clip.w > 1e-4 {
                let ndc = SIMD2<Float>(clip.x, clip.y) / clip.w
                state.sun = SIMD2<Float>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5)
                let onScreen = 1 - TimeOfDay.smoothstep(0.9, 1.7, max(abs(ndc.x), abs(ndc.y)))
                let low = 1 - TimeOfDay.smoothstep(0.3, 0.8, toSun.y)
                let strength = onScreen * environment.sunVisibility * (1 - environment.darkness)
                    * (0.4 + 0.6 * low) * lightShaftScale * (1 - environment.cloudOcclusion)
                state.color = environment.sunColor * strength
            }
        }
        LightShaftSource.shared.set(state)
    }

    /// The (up to) six nearest street lamps ahead of the camera, for the wet-road
    /// streaks; lit only after dark. Fixed buffers, so no allocation per frame.
    private func updateLampReflections(camera: SIMD3<Float>, forward: SIMD3<Float>) {
        let count = AsphaltSurfaceShader.lampCount
        if lampBest.count != count { lampBest = [SIMD4<Float>](repeating: SIMD4<Float>(0, 0, 0, .infinity), count: count) }
        let level = (environment.darkness * 20).rounded() / 20
        lampSelection.removeAll(keepingCapacity: true)
        guard level > 0.02, !lampHeads.isEmpty else {
            AsphaltSurfaceShader.setLamps(lampSelection)
            return
        }
        for i in 0..<count { lampBest[i] = SIMD4<Float>(0, 0, 0, .infinity) }
        let flat = SIMD2<Float>(forward.x, forward.z)
        for head in lampHeads {
            let d = head - camera
            let distanceSquared = d.x * d.x + d.z * d.z
            guard distanceSquared < 4900, d.x * flat.x + d.z * flat.y > -0.3 * distanceSquared.squareRoot() else { continue }
            guard distanceSquared < lampBest[count - 1].w else { continue }
            var slot = count - 1
            while slot > 0, lampBest[slot - 1].w > distanceSquared {
                lampBest[slot] = lampBest[slot - 1]
                slot -= 1
            }
            lampBest[slot] = SIMD4<Float>(head, distanceSquared)
        }
        for best in lampBest where best.w.isFinite {
            lampSelection.append(SIMD4<Float>(best.x, best.y, best.z, level * 1.2))
        }
        AsphaltSurfaceShader.setLamps(lampSelection)
    }

    /// Screen-space puddle reflections (dropped in the minimal tier; haze stays).
    private var reflectionsEnabled = true

    /// Applies a thermal / memory budget from `PerformanceGovernor`.
    func apply(_ budget: PerformanceGovernor.Budget) {
        ambientOcclusion = budget.ambientOcclusion
        lightShaftScale = budget.lightShafts
        reflectionsEnabled = budget.reflections
        environment.applyShadowBudget(distance: budget.shadowDistance, samples: budget.shadowSamples,
                                      mapSize: budget.shadowMapSize)
        environment.applyReflectionBudget(resolution: budget.reflectionResolution, cloudOctaves: budget.cloudOctaves)
        lod.setShadowDistance(budget.shadowDistance)
        cityLife?.setBudget(CityLifeSystem.Budget(traffic: budget.traffic, pedestrians: budget.pedestrians))
        lod.setDistanceScale(budget.lodScale)
    }
}
