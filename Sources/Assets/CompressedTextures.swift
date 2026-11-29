import Foundation
import Metal
import MetalKit
import simd

/// GPU-compressed texture loading.
///
/// Every PBR map in Resources/Textures ships as `<name>.ktx` next to its JPG:
/// ETC2 RGB8 (4 bits per pixel) with a full, pre-filtered mip chain, made by
/// tools/compress_textures.py. Loaded straight into private GPU memory with
/// `MTKTextureLoader`, so there's no decoded CPU-side copy and each 1024² map
/// costs ~0.7 MB instead of ~5.6 MB (all 34 maps: ~24 MB instead of ~190 MB).
/// If a .ktx is missing or fails to load, the caller falls back to the JPG.
///
/// Each folder's compressed.json records every map's average colour, which far
/// LOD vertex colours use (the GPU-only texture can't be read back cheaply).
enum CompressedTextures {
    private static let lock = NSLock()
    private static var averages: [ObjectIdentifier: SIMD3<Float>] = [:]
    private static var manifests: [String: [String: Any]] = [:]
    private static var bytesLoaded = 0

    private static let loader: MTKTextureLoader? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return MTKTextureLoader(device: device)
    }()

    /// GPU memory used by compressed textures so far (MB).
    static var loadedMegabytes: Int { lock.withLock { bytesLoaded / 1_048_576 } }

    /// The compressed version of `sourceFile` in `folder`, or nil.
    static func load(folder: URL, sourceFile: String, srgb: Bool) -> MTLTexture? {
        guard let loader else { return nil }
        let name = (sourceFile as NSString).deletingPathExtension + ".ktx"
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        let options: [MTKTextureLoader.Option: Any] = [
            .SRGB: NSNumber(value: srgb),
            .generateMipmaps: NSNumber(value: false),
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue)
        ]
        guard let texture = try? loader.newTexture(URL: url, options: options) else { return nil }
        texture.label = name

        let entry = manifest(for: folder)[name] as? [String: Any]
        let average = (entry?["average"] as? [NSNumber]).map {
            SIMD3<Float>($0.count > 0 ? $0[0].floatValue : 0.5,
                         $0.count > 1 ? $0[1].floatValue : 0.5,
                         $0.count > 2 ? $0[2].floatValue : 0.5)
        }
        lock.withLock {
            if let average { averages[ObjectIdentifier(texture as AnyObject)] = average }
            bytesLoaded += (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        }
        return texture
    }

    /// The full-quality map: the source JPG/PNG decoded straight to an RGBA8 GPU
    /// texture with a GPU-built mip chain (no CPU copy kept). ~8× the memory of
    /// the ETC2 version, but no block artefacts: used for albedo and normal maps
    /// when `RenderSettings.fullQualitySurfaceMaps` is on. Shares the ETC2 file's
    /// average colour for far LODs.
    static func loadFullQuality(folder: URL, sourceFile: String, srgb: Bool) -> MTLTexture? {
        guard let loader else { return nil }
        let url = folder.appendingPathComponent(sourceFile)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let options: [MTKTextureLoader.Option: Any] = [
            .SRGB: NSNumber(value: srgb),
            .generateMipmaps: NSNumber(value: true),
            .allocateMipmaps: NSNumber(value: true),
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue)
        ]
        guard let texture = try? loader.newTexture(URL: url, options: options) else { return nil }
        texture.label = sourceFile
        let compressedName = (sourceFile as NSString).deletingPathExtension + ".ktx"
        let entry = manifest(for: folder)[compressedName] as? [String: Any]
        let average = (entry?["average"] as? [NSNumber]).map {
            SIMD3<Float>($0.count > 0 ? $0[0].floatValue : 0.5,
                         $0.count > 1 ? $0[1].floatValue : 0.5,
                         $0.count > 2 ? $0[2].floatValue : 0.5)
        }
        lock.withLock {
            if let average { averages[ObjectIdentifier(texture as AnyObject)] = average }
            bytesLoaded += texture.width * texture.height * 4 * 4 / 3
        }
        return texture
    }

    /// Average sRGB colour (0...1) of a texture loaded by `load`, if known.
    static func average(of texture: MTLTexture) -> SIMD3<Float>? {
        lock.withLock { averages[ObjectIdentifier(texture as AnyObject)] }
    }

    private static func manifest(for folder: URL) -> [String: Any] {
        let key = folder.path
        if let cached = lock.withLock({ manifests[key] }) { return cached }
        let url = folder.appendingPathComponent("compressed.json")
        let parsed = (try? Data(contentsOf: url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        lock.withLock { manifests[key] = parsed }
        return parsed
    }
}
