import Foundation
import ImageIO
import Metal
import SceneKit
import UIKit

/// Measures frames per second over half-second windows.
struct FrameRateCounter {
    private var frames = 0
    private var windowStart: TimeInterval?
    private(set) var fps = 0

    mutating func tick(time: TimeInterval) {
        guard let start = windowStart else {
            windowStart = time
            return
        }
        frames += 1
        let elapsed = time - start
        if elapsed >= 0.5 {
            fps = Int((Double(frames) / elapsed).rounded())
            frames = 0
            windowStart = time
        }
    }
}

/// Process memory as the system accounts it (the same "footprint" Xcode's
/// memory gauge and jetsam use).
enum MemoryUsage {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), reboundPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / 1_048_576)
    }
}


/// Where the memory goes: geometry payload and texture estimates per top-level
/// node family (tour log only; one walk over the scene).
enum SceneCensus {
    struct Row { var geometry = 0; var textures = 0; var triangles = 0; var nodes = 0 }

    static func report(_ scene: SCNScene) -> [String] {
        var seenGeometry = Set<ObjectIdentifier>()
        var seenTexture = Set<String>()
        var rows: [String: Row] = [:]
        var imageCache: [String: Int] = [:]

        func family(of node: SCNNode) -> String {
            var top = node
            while let parent = top.parent, parent.parent != nil { top = parent }
            let name = top.name ?? "unnamed"
            return String(name.split(separator: ".").first ?? Substring(name)).prefix(24).description
        }
        func geometryBytes(_ g: SCNGeometry) -> (Int, Int) {
            var bytes = 0, tris = 0
            for s in g.sources { bytes += s.vectorCount * s.componentsPerVector * s.bytesPerComponent }
            for e in g.elements {
                bytes += e.data.count
                if e.primitiveType == .triangles { tris += e.primitiveCount }
            }
            return (bytes, tris)
        }
        func textureBytes(_ contents: Any?) -> (String, Int)? {
            guard let contents else { return nil }
            if let texture = contents as? MTLTexture {
                return ("mtl:\(ObjectIdentifier(texture as AnyObject).hashValue)", texture.allocatedSize)
            }
            if let image = contents as? UIImage, let cg = image.cgImage {
                return ("img:\(ObjectIdentifier(image).hashValue)", cg.width * cg.height * 16 / 3)
            }
            if CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                let cg = contents as! CGImage
                return ("cg:\(ObjectIdentifier(cg).hashValue)", cg.width * cg.height * 16 / 3)
            }
            var url: URL?
            if let u = contents as? URL { url = u } else if let s = contents as? String { url = URL(string: s) ?? URL(fileURLWithPath: s) }
            guard let url else { return nil }
            let key = url.absoluteString
            if let cached = imageCache[key] { return (key, cached) }
            var data: Data?
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let off = items.first(where: { $0.name == "offset" })?.value.flatMap(Int.init),
               let size = items.first(where: { $0.name == "size" })?.value.flatMap(Int.init),
               let handle = FileHandle(forReadingAtPath: url.path) {
                try? handle.seek(toOffset: UInt64(off))
                data = handle.readData(ofLength: min(size, 1 << 20))
                try? handle.close()
            } else {
                data = try? Data(contentsOf: url)
            }
            var bytes = 0
            if let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
                bytes = w * h * 16 / 3
            }
            imageCache[key] = bytes
            return (key, bytes)
        }

        scene.rootNode.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            let fam = family(of: node)
            var row = rows[fam] ?? Row()
            row.nodes += 1
            var all = [geometry]
            all += geometry.levelsOfDetail?.compactMap { $0.geometry } ?? []
            for g in all where seenGeometry.insert(ObjectIdentifier(g)).inserted {
                let (bytes, tris) = geometryBytes(g)
                row.geometry += bytes
                row.triangles += tris
                for material in g.materials {
                    for property in [material.diffuse, material.normal, material.roughness, material.metalness,
                                     material.emission, material.ambientOcclusion, material.specular,
                                     material.transparent, material.selfIllumination, material.multiply,
                                     material.clearCoat, material.clearCoatRoughness, material.clearCoatNormal,
                                     material.displacement, material.reflective] {
                        if let (key, bytes) = textureBytes(property.contents), seenTexture.insert(key).inserted {
                            row.textures += bytes
                        }
                    }
                }
            }
            rows[fam] = row
        }
        let mb = { (b: Int) in String(format: "%.1f", Double(b) / 1_048_576) }
        let total = rows.values.reduce(Row()) { Row(geometry: $0.geometry + $1.geometry, textures: $0.textures + $1.textures,
                                                     triangles: $0.triangles + $1.triangles, nodes: $0.nodes + $1.nodes) }
        var lines = ["census total: geometry \(mb(total.geometry)) MB, textures \(mb(total.textures)) MB, "
                     + "\(total.triangles / 1000)k tris, \(total.nodes) nodes, GPU allocated "
                     + "\(mb(MTLCreateSystemDefaultDevice()?.currentAllocatedSize ?? 0)) MB"]
        for (name, row) in rows.sorted(by: { $0.value.geometry + $0.value.textures > $1.value.geometry + $1.value.textures }).prefix(14) {
            lines.append("census \(name): geometry \(mb(row.geometry)) MB, textures \(mb(row.textures)) MB, "
                         + "\(row.triangles / 1000)k tris, \(row.nodes) nodes")
        }
        return lines
    }
}
