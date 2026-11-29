import Foundation
import ModelIO
import SceneKit
import SceneKit.ModelIO
import UIKit
import simd

/// Loads everything in `AssetManifest` off the main thread and prepares it for the game:
///
/// - imports USD/USDZ/SCN directly and OBJ/PLY/STL through Model I/O
/// - normalises scale, orientation and pivot (feet / wheels on the ground, facing +Z),
///   including Z-up car files
/// - upgrades every material to PBR; builds the shared `MaterialPalette` from the
///   texture sets in Resources/Textures
/// - character: attaches idle / walk / sprint clips
/// - cars: splits each model into chassis + four wheels (by node name, or geometrically
///   when the wheels are merged into the body, as in most downloaded models)
/// - city: cuts the kit files into individual buildings and builds the batched,
///   zoned city with vegetation, beach and roads (`CityGridBuilder`)
///
/// Missing or unreadable files never fail the load: that part stays a placeholder
/// and a message is added to `GameAssets.warnings`.
final class AssetLoader: @unchecked Sendable {
    typealias ProgressHandler = @Sendable (_ fraction: Double, _ message: String) -> Void

    static let supportedModelExtensions: Set<String> = ["usdz", "usd", "usda", "usdc", "scn", "obj", "ply", "stl"]
    static let needsConversionExtensions: Set<String> = ["glb", "gltf", "fbx", "blend", "dae"]
    static let textureExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    let manifest: AssetManifest

    /// Only touched from the single background task that runs `loadAllSynchronously`.
    private var textureCache: [String: LoadedTextureSet] = [:]
    private var missingTextureFolders: Set<String> = []

    init(manifest: AssetManifest = .current) {
        self.manifest = manifest
    }

    // MARK: - Entry points

    /// Loads all assets on a background task. `progress` is called from that task.
    func loadAll(progress: @escaping ProgressHandler) async -> GameAssets {
        await Task.detached(priority: .userInitiated) { [self] in
            self.loadAllSynchronously(progress: progress)
        }.value
    }

    func loadAllSynchronously(progress: ProgressHandler) -> GameAssets {
        let assets = GameAssets()

        let render = RenderSettings.current
        let lodMaterials = LODMaterials()
        let lod = LODLibrary(materials: lodMaterials)
        assets.lod = lod

        progress(0.06, "Loading surfaces…")
        let palette = MaterialPalette(surfaces: manifest.surfaces) { folder in
            self.loadTextureSet(TextureSetSpec(folder: folder), into: assets)
        }

        progress(0.12, "Loading character…")
        if let spec = manifest.character {
            assets.character = loadCharacter(spec, into: assets)
        }
        if let file = manifest.weapons.pistolFile, let content = importModel(file, into: assets) {
            assets.pistol = HeldProps.prepare(content, kind: .pistol)
            if assets.pistol == nil { assets.warnings.append("\(file): couldn't find the slide / magazine parts.") }
        }
        if let file = manifest.weapons.knifeFile, let content = importModel(file, into: assets) {
            assets.knife = HeldProps.prepare(content, kind: .knife)
            if assets.knife == nil { assets.warnings.append("\(file): couldn't find the blade / handle parts.") }
        }

        progress(0.16, "Loading pedestrians…")
        for file in manifest.pedestrians {
            if let url = resourceURL(directory: "Models", path: file), let model = PedModel.load(url: url) {
                assets.peds.append(model)
            } else {
                assets.warnings.append("Pedestrian not loaded: Models/\(file)")
            }
        }
        print("[Assets] pedestrians: \(assets.peds.map { "\($0.name) \($0.triangleCount)" }.joined(separator: ", "))"
              + (assets.peds.count < manifest.pedestrians.count ? " (missing \(manifest.pedestrians.count - assets.peds.count))" : ""))

        let vehicleCount = max(manifest.vehicles.count, 1)
        for (index, spec) in manifest.vehicles.enumerated() {
            progress(0.18 + 0.22 * Double(index) / Double(vehicleCount), "Loading \(spec.displayName)…")
            if let vehicle = loadVehicle(spec, into: assets) {
                // Mid ≈ 0.6 % and far ≈ 3 % of each part's size per cluster
                // (≈ 3 cm / 15 cm on a 5 m car body).
                lod.register(model: vehicle.model.body, midCellFraction: 0.006, farCellFraction: 0.03,
                             hideWhenFar: false)
                for wheel in vehicle.model.wheels {
                    lod.register(model: wheel.mesh, midCellFraction: 0.02, farCellFraction: 0.08, hideWhenFar: false)
                }
                // Head / tail lamp lenses (after LOD registration: they're never simplified).
                VehicleLamps.install(on: vehicle.model.body, extents: vehicle.model.bodyExtents)
                assets.vehicles.append(vehicle)
            }
        }

        if let spec = manifest.city {
            assets.city = loadCity(spec, palette: palette, into: assets,
                                   lod: render.lodFarDistance > 0 ? lod : nil, progress: progress)
        }

        progress(1, "Ready")
        for warning in assets.warnings {
            print("[Assets] \(warning)")
        }
        return assets
    }

    // MARK: - Character

    private func loadCharacter(_ spec: CharacterAssetSpec, into assets: GameAssets) -> CharacterAsset? {
        guard let content = importModel(spec.modelFile, into: assets) else { return nil }
        PBRMaterialFactory.applyCharacterSheen(in: content)

        if !spec.hiddenMaterialKeywords.isEmpty {
            content.enumerateHierarchy { node, _ in
                let names = (node.geometry?.materials ?? []).map { ($0.name ?? "").lowercased() }
                if names.contains(where: { name in spec.hiddenMaterialKeywords.contains { name.contains($0) } }) {
                    node.isHidden = true
                }
            }
        }

        // Skinned model without locomotion clips: animate the skeleton procedurally.
        let hasClipFiles = spec.walkAnimationFile != nil || spec.jogAnimationFile != nil || spec.sprintAnimationFile != nil
        var skinned = false
        content.enumerateHierarchy { node, stop in
            if node.skinner != nil { skinned = true; stop.pointee = true }
        }
        if skinned && !hasClipFiles, let asset = loadProceduralCharacter(content, spec: spec, into: assets) {
            return asset
        }

        var clips: [LocomotionClip: [SCNAnimationPlayer]] = [:]
        if let idleFile = spec.idleAnimationFile {
            content.enumerateHierarchy { node, _ in node.removeAllAnimations() }
            clips[.idle] = attachClip(.idle, file: idleFile, to: content, assets: assets)
        } else {
            clips[.idle] = embeddedPlayers(in: content)
        }
        if let walkFile = spec.walkAnimationFile {
            clips[.walk] = attachClip(.walk, file: walkFile, to: content, assets: assets)
        }
        if let jogFile = spec.jogAnimationFile {
            clips[.jog] = attachClip(.jog, file: jogFile, to: content, assets: assets)
        }
        if let sprintFile = spec.sprintAnimationFile {
            clips[.sprint] = attachClip(.sprint, file: sprintFile, to: content, assets: assets)
        }
        if clips.values.allSatisfy({ $0.isEmpty }) {
            assets.warnings.append("Character has no animations; it will move in its bind pose.")
        } else if (clips[.walk] ?? []).isEmpty {
            assets.warnings.append("Character has no walk/run clips; using idle plus a procedural walk bob.")
        }

        let normalized = AssetLoader.normalize(content, yawDegrees: spec.yawOffsetDegrees, groundAligned: true) { bounds in
            spec.height / max(bounds.size.y, 0.01)
        }
        normalized.node.name = "CharacterModel"
        return CharacterAsset(node: normalized.node, clips: clips, walkClipSpeed: spec.walkClipSpeed,
                              jogClipSpeed: spec.jogClipSpeed, sprintClipSpeed: spec.sprintClipSpeed)
    }

    /// Sizes the model from its skinned (drawn) vertices, finds the skeleton's
    /// joints and returns it with a `CharacterRig`. Node bounding boxes of skinned
    /// meshes are in bind space (Lucia's are ~9 units tall against a ~31-unit
    /// skeleton), so the normal `normalize` would scale her wrongly.
    private func loadProceduralCharacter(_ content: SCNNode, spec: CharacterAssetSpec,
                                         into assets: GameAssets) -> CharacterAsset? {
        content.enumerateHierarchy { node, _ in node.removeAllAnimations() }
        let wrapper = SCNNode()
        wrapper.name = "CharacterModel"
        wrapper.addChildNode(content)
        content.simdOrientation = simd_quatf(angle: spec.yawOffsetDegrees * Float.pi / 180, axis: SIMD3<Float>(0, 1, 0))

        func fit() -> Bool {
            guard let raw = SkinnedBounds.of(content, in: wrapper), raw.max.y - raw.min.y > 1e-4 else { return false }
            content.simdScale *= spec.height / (raw.max.y - raw.min.y)
            guard let b = SkinnedBounds.of(content, in: wrapper) else { return false }
            content.simdPosition += SIMD3<Float>(-(b.min.x + b.max.x) / 2, -b.min.y, -(b.min.z + b.max.z) / 2)
            return true
        }
        guard fit(), var rig = CharacterRig.discover(in: content, space: wrapper, height: spec.height) else {
            assets.warnings.append("\(spec.modelFile): skeleton not recognised; no procedural animation.")
            return nil
        }
        if rig.facesBackward {
            content.simdOrientation = simd_quatf(angle: .pi, axis: SIMD3<Float>(0, 1, 0)) * content.simdOrientation
            guard fit(), let turned = CharacterRig.discover(in: content, space: wrapper, height: spec.height) else { return nil }
            rig = turned
        }
        #if DEBUG
        print("[Assets] character rig: \(rig.report)")
        #endif
        rig.update(CharacterRig.Input())
        return CharacterAsset(node: wrapper, clips: [:], walkClipSpeed: spec.walkClipSpeed,
                              jogClipSpeed: spec.jogClipSpeed, sprintClipSpeed: spec.sprintClipSpeed, rig: rig)
    }

    private func embeddedPlayers(in root: SCNNode) -> [SCNAnimationPlayer] {
        var players: [SCNAnimationPlayer] = []
        root.enumerateHierarchy { node, _ in
            for key in node.animationKeys {
                if let player = node.animationPlayer(forKey: key) {
                    players.append(player)
                }
            }
        }
        return players
    }

    private func attachClip(_ clip: LocomotionClip, file: String, to character: SCNNode,
                            assets: GameAssets) -> [SCNAnimationPlayer] {
        guard let url = resolveModel(file, assets: assets) else { return [] }
        let scene: SCNScene
        do {
            scene = try loadScene(at: url)
        } catch {
            assets.warnings.append("Couldn't read \(clip.rawValue) animation \(file): \(error.localizedDescription)")
            return []
        }

        var players: [SCNAnimationPlayer] = []
        scene.rootNode.enumerateHierarchy { source, _ in
            for key in source.animationKeys {
                guard let sourcePlayer = source.animationPlayer(forKey: key) else { continue }
                var target = character
                if let name = source.name, let match = character.childNode(withName: name, recursively: true) {
                    target = match
                }
                let player = SCNAnimationPlayer(animation: sourcePlayer.animation)
                target.addAnimationPlayer(player, forKey: "gda.\(clip.rawValue).\(players.count)")
                player.stop()
                players.append(player)
            }
        }
        if players.isEmpty {
            assets.warnings.append("\(file) contains no animation for \(clip.rawValue).")
        }
        return players
    }

    // MARK: - Vehicles

    private func loadVehicle(_ spec: VehicleAssetSpec, into assets: GameAssets) -> LoadedVehicle? {
        guard let content = importModel(spec.modelFile, into: assets) else { return nil }

        // Z-up files: a car's smallest dimension is its height, so it should be Y.
        let raw = AxisBounds.of(content, in: content)
        var upright = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        if raw.size.z < raw.size.y * 0.8 && raw.size.z < raw.size.x {
            upright = simd_quatf(angle: -Float.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        }

        let normalized = AssetLoader.normalize(content, yawDegrees: spec.yawOffsetDegrees, upright: upright,
                                               groundAligned: false) { bounds in
            spec.length / max(bounds.size.z, 0.01)
        }
        let wrapper = normalized.node

        guard let model = splitVehicle(content: content, wrapper: wrapper, spec: spec, assets: assets) else {
            return nil
        }
        var handling = spec.handling
        handling.displayName = spec.displayName
        return LoadedVehicle(spec: handling, model: model, spawnPosition: spec.spawnPosition,
                             spawnYaw: spec.spawnYawDegrees * Float.pi / 180)
    }

    /// Chassis + four wheel meshes, every part re-centred so the physics box and
    /// raycast wheels line up with what's drawn.
    private func splitVehicle(content: SCNNode, wrapper: SCNNode, spec: VehicleAssetSpec,
                              assets: GameAssets) -> VehicleModelAsset? {
        struct WheelPart {
            let geometry: SCNGeometry?
            let center: SIMD3<Float>
            let radius: Float
        }
        var wheelParts: [WheelPart] = []

        // Named wheel nodes: gather each one, then remove it before gathering the body.
        if let names = spec.wheelNodeNames {
            let nodes = names.compactMap { content.childNode(withName: $0, recursively: true) }
            if nodes.count == 4 {
                for node in nodes {
                    let wheelSoup = TriangleSoup()
                    wheelSoup.collect(node, in: wrapper)
                    let bounds = wheelSoup.bounds()
                    let all = Array(0..<wheelSoup.triangleCount)
                    let tuned = VehicleMaterials.tune(wheelSoup.materials, areas: wheelSoup.materialAreas(of: all),
                                                      sourceNames: wheelSoup.materialSourceNames, wheel: true)
                    wheelParts.append(WheelPart(
                        geometry: wheelSoup.makeGeometry(transform: Transform3D.translation(-bounds.center),
                                                         materialMap: { tuned[ObjectIdentifier($0)] ?? $0 }),
                        center: bounds.center, radius: max(bounds.size.y, bounds.size.z) / 2))
                }
                nodes.forEach { $0.removeFromParentNode() }
            } else {
                assets.warnings.append("\(spec.modelFile): wheelNodeNames matched \(nodes.count) of 4 nodes.")
            }
        }

        let soup = TriangleSoup()
        soup.collect(content, in: wrapper)
        guard soup.triangleCount > 0 else {
            assets.warnings.append("\(spec.modelFile): no readable geometry.")
            return nil
        }

        var bodyTriangles = Array(0..<soup.triangleCount)
        if wheelParts.isEmpty {
            // Most downloaded cars merge all four tyres into the body meshes: split geometrically.
            if let split = MeshSplitter.findWheels(in: soup) {
                bodyTriangles = split.body
                let wheelTriangles = split.wheels.flatMap { $0.triangles }
                let tunedWheels = VehicleMaterials.tune(soup.materials, areas: soup.materialAreas(of: wheelTriangles),
                                                        sourceNames: soup.materialSourceNames, wheel: true)
                for wheel in split.wheels {
                    wheelParts.append(WheelPart(
                        geometry: soup.makeGeometry(triangles: wheel.triangles,
                                                    transform: Transform3D.translation(-wheel.center),
                                                    materialMap: { tunedWheels[ObjectIdentifier($0)] ?? $0 }),
                        center: wheel.center, radius: wheel.radius))
                }
            } else {
                assets.warnings.append("\(spec.modelFile): couldn't find four wheels; using placeholder wheels.")
            }
        }

        let bodyBounds = soup.bounds(of: bodyTriangles)
        guard !bodyBounds.isEmpty else { return nil }
        let recentre = Transform3D.translation(-bodyBounds.center)

        let body = SCNNode()
        body.name = "VehicleBody"
        // Clear-coated paint, Fresnel glass, chrome, rubber, trim and lamps (see VehicleMaterials).
        let tunedBody = VehicleMaterials.tune(soup.materials, areas: soup.materialAreas(of: bodyTriangles),
                                                  sourceNames: soup.materialSourceNames, wheel: false,
                                                  label: spec.modelFile)
        if let geometry = soup.makeGeometry(triangles: bodyTriangles, transform: recentre,
                                            materialMap: { tunedBody[ObjectIdentifier($0)] ?? $0 }) {
            let node = SCNNode(geometry: geometry)
            node.castsShadow = true
            body.addChildNode(node)
        }
        for leftover in soup.leftovers {
            leftover.simdTransform = recentre * leftover.simdTransform
            // Unreadable (skinned / morphed) parts keep their own geometry but
            // still get tuned, strictly opaque materials (only named glass is see-through).
            if let geometry = leftover.geometry {
                geometry.materials = geometry.materials.map { original in
                    if let tuned = tunedBody[ObjectIdentifier(original)] { return tuned }
                    let copy = (original.copy() as? SCNMaterial) ?? original
                    VehicleMaterials.makeOpaque(copy)
                    return copy
                }
            }
            body.addChildNode(leftover)
        }

        var wheels: [VehicleModelAsset.Wheel] = []
        for part in wheelParts {
            let holder = SCNNode()
            holder.name = "WheelMesh"
            if let geometry = part.geometry {
                let node = SCNNode(geometry: geometry)
                node.castsShadow = true
                holder.addChildNode(node)
            }
            wheels.append(VehicleModelAsset.Wheel(mesh: holder, center: part.center - bodyBounds.center))
        }
        if wheels.count != 4 { wheels = [] }

        let radius = wheelParts.isEmpty ? 0.36 : wheelParts.map { $0.radius }.reduce(0, +) / Float(wheelParts.count)
        return VehicleModelAsset(body: body, wheels: wheels, wheelRadius: radius, bodyExtents: bodyBounds.size)
    }

    // MARK: - City

    private func loadCity(_ spec: CityAssetSpec, palette: MaterialPalette, into assets: GameAssets,
                          lod: LODLibrary?, progress: ProgressHandler) -> CityAsset? {
        var landmarks: [KitPrototype] = []
        var buildings: [KitPrototype] = []

        for (index, kit) in spec.kits.enumerated() {
            progress(0.42 + 0.3 * Double(index) / Double(max(spec.kits.count, 1)),
                     "Cutting \((kit.file as NSString).lastPathComponent) into buildings…")
            let pieces = loadKit(kit, into: assets)
            switch kit.role {
            case .landmark: landmarks.append(contentsOf: pieces)
            case .building: buildings.append(contentsOf: pieces)
            }
        }

        var heroPalm: SCNNode?
        if let file = spec.heroPalmFile, let content = importModel(file, into: assets) {
            let normalized = AssetLoader.normalize(content, yawDegrees: 0, groundAligned: true) { bounds in
                1 / max(bounds.size.y, 0.01)     // unit height; placement scales to metres
            }
            normalized.node.enumerateHierarchy { node, _ in
                node.castsShadow = true
            }
            // Detailed palms: simplified at mid range, not drawn beyond the far
            // distance (the street palms are generated and batched).
            lod?.register(model: normalized.node, midCellFraction: 0.012, farCellFraction: 0.05, hideWhenFar: true)
            heroPalm = normalized.node
        }

        progress(0.74, "Loading props and vegetation…")
        let props = loadCityProps(spec.props, into: assets, lod: lod)

        progress(0.78, "Building the city…")
        let builder = CityGridBuilder(spec: spec, palette: palette, landmarks: landmarks,
                                      buildings: buildings, heroPalm: heroPalm, props: props,
                                      lodMaterials: lod?.materials)
        let city = builder.build()
        progress(0.9, "City: \(city.triangleCount / 1000)k triangles, ~\(city.drawCallEstimate) draw calls, "
                 + "\(city.chunkLODs.count) LOD chunks")
        return city
    }

    // MARK: - City props

    /// Loads the optional extra models (see `CityPropsSpec`). Sub-models are
    /// flattened out of their files by node name (keeping every ancestor's
    /// transform), then normalised; foliage gets `FoliageShader` (alpha cutout
    /// where the leaves are PNG cards, double-sided, wind sway).
    private func loadCityProps(_ spec: CityPropsSpec, into assets: GameAssets, lod: LODLibrary?) -> CityProps {
        var props = CityProps()

        /// Every geometry under `root` (or under its nodes matching `filter`), as one
        /// node in `container`'s space.
        func flatten(_ container: SCNNode, _ roots: [SCNNode]) -> SCNNode? {
            let soup = TriangleSoup()
            for root in roots { soup.collect(root, in: container) }
            guard soup.triangleCount > 0, let geometry = soup.makeGeometry() else { return nil }
            let node = SCNNode(geometry: geometry)
            for leftover in soup.leftovers { node.addChildNode(leftover) }
            return node
        }
        func nodes(in root: SCNNode, _ match: (String) -> Bool) -> [SCNNode] {
            var found: [SCNNode] = []
            root.enumerateHierarchy { node, _ in
                guard let name = node.name, match(name) else { return }
                var ancestor = node.parent
                while let a = ancestor {
                    if found.contains(where: { $0 === a }) { return }
                    ancestor = a.parent
                }
                found.append(node)
            }
            return found
        }
        func unitHeight(_ node: SCNNode) -> SCNNode {
            AssetLoader.normalize(node, yawDegrees: 0, groundAligned: true) { 1 / max($0.size.y, 0.001) }.node
        }
        func matches(_ name: String, _ pattern: String) -> Bool {
            name.range(of: pattern, options: .regularExpression) != nil
        }

        if let file = spec.tuftsFile, let content = importModel(file, into: assets) {
            for part in nodes(in: content, { matches($0, "(?i)^(medium|small|tall)_bush_[0-9]+$") }) {
                if let flat = flatten(content, [part]) { props.tufts.append(unitHeight(flat)) }
            }
        }
        if let file = spec.fernFile, let content = importModel(file, into: assets), let flat = flatten(content, [content]) {
            props.ferns.append(unitHeight(flat))
        }
        if let file = spec.treesAndBushesFile, let content = importModel(file, into: assets) {
            for part in nodes(in: content, { matches($0, "^Bush[23]_Baked$") }) {
                if let flat = flatten(content, [part]) { props.bushes.append(unitHeight(flat)) }
            }
            for part in nodes(in: content, { matches($0, "^Tree[0-9]_Baked$") }) {
                if let flat = flatten(content, [part]) { props.trees.append(unitHeight(flat)) }
            }
        }
        if let file = spec.tallPalmFile, let content = importModel(file, into: assets) {
            for part in nodes(in: content, { matches($0, "^M_Palm_P2_[0-9]+$") }).prefix(4) {
                if let flat = flatten(content, [part]) { props.palms.append(unitHeight(flat)) }
            }
        }
        for prototype in props.tufts + props.ferns + props.bushes + props.trees + props.palms {
            FoliageShader.applyAll(in: prototype)
            prototype.enumerateHierarchy { node, _ in node.castsShadow = true }
        }
        // Trees and tall palms are drawn as instances: simplified at mid range, gone past the far distance.
        for prototype in props.trees + props.palms {
            lod?.register(model: prototype, midCellFraction: 0.015, farCellFraction: 0.05, hideWhenFar: true)
        }

        if let file = spec.rocksFile, let content = importModel(file, into: assets), let flat = flatten(content, [content]) {
            flat.geometry?.materials.forEach { material in
                material.roughness.contents = NSNumber(value: 0.82)
                material.metalness.contents = NSNumber(value: 0)
            }
            props.rocks = AssetLoader.normalize(flat, yawDegrees: 0, groundAligned: true) {
                1 / max($0.size.x, $0.size.z, 0.001)
            }.node
        }

        if let file = spec.manholesFile, let content = importModel(file, into: assets) {
            for part in nodes(in: content, { matches($0, "^Plane_04[234]_[0-9]+$") }) {
                guard let flat = flatten(content, [part]) else { continue }
                props.manholeCovers.append(AssetLoader.normalize(flat, yawDegrees: 0, groundAligned: true) {
                    0.8 / max($0.size.x, $0.size.z, 0.001)      // 80 cm covers
                }.node)
            }
            if let grate = nodes(in: content, { matches($0, "^Plane_013_[0-9]+$") }).first,
               let flat = flatten(content, [grate]) {
                props.drainGrate = AssetLoader.normalize(flat, yawDegrees: 0, groundAligned: true) {
                    0.75 / max($0.size.x, $0.size.z, 0.001)
                }.node
            }
            for prop in props.manholeCovers + [props.drainGrate].compactMap({ $0 }) {
                prop.enumerateHierarchy { node, _ in node.castsShadow = false }
            }
        }

        if let file = spec.houseFile, let content = importModel(file, into: assets) {
            // The file includes a big flat lot: drop near-ground, upward-facing triangles.
            let soup = TriangleSoup()
            soup.collect(content, in: content)
            let bounds = soup.bounds()
            let floorLimit = bounds.min.y + bounds.size.y * 0.03
            var keep: [Int] = []
            for t in 0..<soup.triangleCount {
                let a = soup.positions[Int(soup.indices[t * 3])], b = soup.positions[Int(soup.indices[t * 3 + 1])]
                let c = soup.positions[Int(soup.indices[t * 3 + 2])]
                let n = simd_cross(b - a, c - a)
                let flatGround = max(a.y, b.y, c.y) < floorLimit && simd_length(n) > 0 && abs(simd_normalize(n).y) > 0.9
                if !flatGround { keep.append(t) }
            }
            if let geometry = soup.makeGeometry(triangles: keep, transform: matrix_identity_float4x4) {
                props.house = AssetLoader.normalize(SCNNode(geometry: geometry), yawDegrees: 0, groundAligned: true) {
                    8.5 / max($0.size.y, 0.001)                  // stilts to roof ridge
                }.node
            }
        }

        if let file = spec.towerFile, let content = importModel(file, into: assets) {
            nodes(in: content, { $0.hasPrefix("Plane") }).forEach { $0.removeFromParentNode() }   // its ground plane
            if let flat = flatten(content, [content]) {
                props.tower = AssetLoader.normalize(flat, yawDegrees: 0, groundAligned: true) {
                    12 / max($0.size.y, 0.001)
                }.node
            }
        }
        for prop in [props.house, props.tower, props.rocks].compactMap({ $0 }) {
            prop.enumerateHierarchy { node, _ in node.castsShadow = true }
        }
        #if DEBUG
        print("[Assets] props: tufts \(props.tufts.count), ferns \(props.ferns.count), bushes \(props.bushes.count), "
              + "trees \(props.trees.count), palms \(props.palms.count), rocks \(props.rocks != nil), "
              + "manholes \(props.manholeCovers.count), house \(props.house != nil), tower \(props.tower != nil)")
        #endif
        return props
    }

    /// Cuts one kit file into building prototypes (base at 0, centred, footprint-aligned).
    private func loadKit(_ kit: CityKitSpec, into assets: GameAssets) -> [KitPrototype] {
        guard let content = importModel(kit.file, into: assets) else { return [] }
        let wrapper = AssetLoader.normalize(content, yawDegrees: 0, groundAligned: true) { _ in 1 }.node
        let soup = TriangleSoup()
        soup.collect(content, in: wrapper)

        let pieces = MeshSplitter.pieces(of: soup, clusterGapFraction: kit.clusterFragments ? 0.002 : nil,
                                         minHeightFraction: kit.minHeightFraction)
        var prototypes: [KitPrototype] = []
        for piece in pieces.prefix(kit.maxPieces) {
            let bounds = soup.bounds(of: piece)
            let yaw = kit.alignFootprints ? MeshSplitter.footprintAngle(of: piece, in: soup) : 0
            let toOrigin = Transform3D.translation(SIMD3<Float>(-bounds.center.x, -bounds.min.y, -bounds.center.z))
            let transform = Transform3D.rotationY(yaw) * toOrigin
            guard let geometry = soup.makeGeometry(triangles: piece, transform: transform) else { continue }
            geometry.name = TriangleSoup.boxUVTag
            let size = soup.bounds(of: piece, transform: transform).size
            prototypes.append(KitPrototype(geometry: geometry, size: size))
        }
        if prototypes.isEmpty {
            assets.warnings.append("\(kit.file): no building pieces found.")
        }
        return prototypes
    }

    // MARK: - Textures

    func loadTextureSet(_ spec: TextureSetSpec, into assets: GameAssets) -> LoadedTextureSet? {
        if var cached = textureCache[spec.folder] {
            cached.tilesPerMeter = spec.tilesPerMeter
            return cached
        }
        if missingTextureFolders.contains(spec.folder) { return nil }
        guard let folderURL = resourceURL(directory: "Textures", path: spec.folder) else {
            missingTextureFolders.insert(spec.folder)
            assets.warnings.append("Texture folder not found: Textures/\(spec.folder)")
            return nil
        }

        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? [])
            .filter { AssetLoader.textureExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
        var roles: [TextureRole: String] = [:]
        for file in files {
            if let role = TextureRole.classify(file), roles[role] == nil {
                roles[role] = file
            }
        }

        func image(_ explicit: String?, _ role: TextureRole, fallback: TextureRole? = nil) -> Any? {
            guard let file = explicit ?? roles[role] ?? fallback.flatMap({ roles[$0] }) else { return nil }
            // Colour and normal maps at full quality where memory allows (ETC2's
            // blocks show on close-up walls and roads, and wreck normal maps).
            if RenderSettings.current.fullQualitySurfaceMaps, role == .albedo || role == .normalGL || role == .normalDX,
               let full = CompressedTextures.loadFullQuality(folder: folderURL, sourceFile: file, srgb: role == .albedo) {
                return full
            }
            // Otherwise the GPU-compressed ETC2 .ktx (no CPU copy, 1/8 the memory).
            if let compressed = CompressedTextures.load(folder: folderURL, sourceFile: file, srgb: role == .albedo) {
                return compressed
            }
            let path = folderURL.appendingPathComponent(file).path
            guard let image = UIImage(contentsOfFile: path) else {
                assets.warnings.append("Couldn't decode Textures/\(spec.folder)/\(file)")
                return nil
            }
            return image.preparingForDisplay() ?? image
        }

        let set = LoadedTextureSet(
            albedo: image(spec.albedo, .albedo),
            normal: image(spec.normal, .normalGL, fallback: .normalDX),
            roughness: image(spec.roughness, .roughness),
            metalness: image(spec.metalness, .metalness),
            ambientOcclusion: image(spec.ambientOcclusion, .ambientOcclusion),
            packedARM: image(nil, .arm),
            tilesPerMeter: spec.tilesPerMeter
        )
        guard set.albedo != nil || set.normal != nil || set.roughness != nil || set.packedARM != nil else {
            missingTextureFolders.insert(spec.folder)
            assets.warnings.append("No usable images in Textures/\(spec.folder)")
            return nil
        }
        if spec.normal == nil, roles[.normalGL] == nil, roles[.normalDX] != nil {
            assets.warnings.append("Textures/\(spec.folder) only has a DirectX normal map; "
                + "SceneKit expects OpenGL-style (Y+) normals. Use the _nor_gl file.")
        }
        textureCache[spec.folder] = set
        return set
    }

    private func applyMaterialOverrides(in root: SCNNode, assets: GameAssets) {
        guard !manifest.materialOverrides.isEmpty else { return }
        root.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? [] {
                guard let name = material.name,
                      let spec = self.manifest.materialOverrides[name],
                      let set = self.loadTextureSet(spec, into: assets) else { continue }
                PBRMaterialFactory.apply(set, to: material, surfaceSize: nil)
            }
        }
    }

    // MARK: - Files & import

    func loadScene(at url: URL) throws -> SCNScene {
        switch url.pathExtension.lowercased() {
        case "obj", "ply", "stl":
            let asset = MDLAsset(url: url)
            asset.loadTextures()
            return SCNScene(mdlAsset: asset)
        default:
            return try SCNScene(url: url, options: [.convertToYUp: true])
        }
    }

    /// Imports a model into a fresh container node: lights and cameras removed,
    /// materials upgraded to PBR, overrides applied.
    private func importModel(_ path: String, into assets: GameAssets) -> SCNNode? {
        guard let url = resolveModel(path, assets: assets) else { return nil }
        do {
            let scene = try loadScene(at: url)
            let container = SCNNode()
            container.name = (path as NSString).lastPathComponent
            for child in scene.rootNode.childNodes {
                container.addChildNode(child)
            }
            container.enumerateHierarchy { node, _ in
                node.light = nil
                node.camera = nil
            }
            guard AssetLoader.hasGeometry(container) else {
                assets.warnings.append("\(path) contains no geometry.")
                return nil
            }
            PBRMaterialFactory.upgradeMaterials(in: container)
            applyMaterialOverrides(in: container, assets: assets)
            return container
        } catch {
            assets.warnings.append("Couldn't load Models/\(path): \(error.localizedDescription)")
            return nil
        }
    }

    private func resolveModel(_ path: String, assets: GameAssets) -> URL? {
        let ext = (path as NSString).pathExtension.lowercased()
        if AssetLoader.needsConversionExtensions.contains(ext) {
            assets.warnings.append("\(path): .\(ext) can't be loaded by SceneKit at runtime. Convert it to .usdz (or .obj for static meshes).")
            return nil
        }
        guard let url = resourceURL(directory: "Models", path: path) else {
            assets.warnings.append("Model not found: Models/\(path)")
            return nil
        }
        return url
    }

    private func resourceURL(directory: String, path: String) -> URL? {
        guard let base = Bundle.main.resourceURL else { return nil }
        let url = base.appendingPathComponent(directory, isDirectory: true).appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Node helpers

    /// Wraps `content`, orients it (`upright`, then `yawDegrees` about Y), scales it
    /// uniformly by `scaleFor(bounds)` and moves it so it's centred on x/z with its
    /// bottom at y = 0 (`groundAligned`) or its centre at y = 0.
    static func normalize(_ content: SCNNode, yawDegrees: Float,
                          upright: simd_quatf = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0)),
                          groundAligned: Bool,
                          scale scaleFor: (AxisBounds) -> Float) -> (node: SCNNode, bounds: AxisBounds) {
        let wrapper = SCNNode()
        wrapper.addChildNode(content)
        content.simdOrientation = simd_quatf(angle: yawDegrees * Float.pi / 180, axis: SIMD3<Float>(0, 1, 0)) * upright

        let raw = AxisBounds.of(content, in: wrapper)
        let scale = scaleFor(raw)
        content.simdScale = SIMD3<Float>(repeating: scale.isFinite && scale > 0 ? scale : 1)

        let scaled = AxisBounds.of(content, in: wrapper)
        content.simdPosition += SIMD3<Float>(-scaled.center.x,
                                             groundAligned ? -scaled.min.y : -scaled.center.y,
                                             -scaled.center.z)
        return (wrapper, AxisBounds.of(content, in: wrapper))
    }

    static func hasGeometry(_ node: SCNNode) -> Bool {
        var found = false
        node.enumerateHierarchy { child, stop in
            if child.geometry != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }
}

// MARK: - Supporting types

/// Which PBR map a texture file is, guessed from its name.
enum TextureRole: Hashable {
    case albedo, normalGL, normalDX, roughness, metalness, ambientOcclusion, arm

    /// Uses the last name token before an optional resolution suffix, so
    /// `rusty_metal_04_diff_1k` is albedo and `metal_plate_metal_1k` is metalness.
    static func classify(_ filename: String) -> TextureRole? {
        let name = (filename as NSString).deletingPathExtension.lowercased()
        var tokens = name.split(separator: "_").map(String.init)
        if let last = tokens.last, last.hasSuffix("k"), Int(last.dropLast()) != nil {
            tokens.removeLast()
        }
        let last = tokens.last ?? name
        let previous = tokens.count >= 2 ? tokens[tokens.count - 2] : ""

        if last == "arm" { return .arm }
        if (last == "dx" && previous.hasPrefix("nor")) || last.contains("normaldx") { return .normalDX }
        if (last == "gl" && previous.hasPrefix("nor")) || last.hasPrefix("nor") || last.contains("normal") {
            return .normalGL
        }
        if last.hasPrefix("rough") { return .roughness }
        if last.hasPrefix("metal") { return .metalness }
        if last == "ao" || last.contains("occlusion") { return .ambientOcclusion }
        let ignored = ["disp", "height", "bump", "spec", "mask", "opacity", "emiss"]
        if ignored.contains(where: { last.hasPrefix($0) }) { return nil }
        return .albedo   // diff / albedo / basecolor / color / colormap
    }
}
