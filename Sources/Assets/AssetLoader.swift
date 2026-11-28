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
                                                      wheel: true)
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
                                                        wheel: true)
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
        let tunedBody = VehicleMaterials.tune(soup.materials, areas: soup.materialAreas(of: bodyTriangles), wheel: false)
        if let geometry = soup.makeGeometry(triangles: bodyTriangles, transform: recentre,
                                            materialMap: { tunedBody[ObjectIdentifier($0)] ?? $0 }) {
            let node = SCNNode(geometry: geometry)
            node.castsShadow = true
            body.addChildNode(node)
        }
        for leftover in soup.leftovers {
            leftover.simdTransform = recentre * leftover.simdTransform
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

        progress(0.78, "Building the city…")
        let builder = CityGridBuilder(spec: spec, palette: palette, landmarks: landmarks,
                                      buildings: buildings, heroPalm: heroPalm, lodMaterials: lod?.materials)
        let city = builder.build()
        progress(0.9, "City: \(city.triangleCount / 1000)k triangles, ~\(city.drawCallEstimate) draw calls, "
                 + "\(city.chunkLODs.count) LOD chunks")
        return city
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
            // Prefer the GPU-compressed ETC2 .ktx (no CPU copy, 1/8 the memory).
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
