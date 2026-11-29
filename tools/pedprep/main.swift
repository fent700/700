// Offline pedestrian prep (macOS; compile with Sources/Assets/PedModel.swift).
// Pipeline as run on CI: export -> decimate.py (pymeshlab) -> rig.
//
//   pedprep export <in.usdz> <out.obj> <atlas.png> [--node NAME] [--emission]
//       flattens the model (skinned meshes at their bound pose), bakes every
//       material's colour texture into one atlas (tile area by surface area,
//       head boosted), normalises to height 1 (feet at 0) and writes an OBJ with
//       wedge UVs for decimation (pymeshlab, decimate.py).
//
//   pedprep rig <in.obj> <atlas.png> <out dir> <name> <height m> <atlas px> [key=value ...]
//       turns the decimated mesh to face +Z, estimates a 16-joint skeleton,
//       computes skin weights (geodesic distance over the mesh from unambiguous
//       seed vertices, so a hand hanging by the hip doesn't drag the hip),
//       writes <name>.gdaped + <name>.jpg and prints a posed preview.
//       Overrides: shoulderX=0.1 tipMinX=0.17 ...
import AppKit
import Foundation
import ImageIO
import SceneKit
import simd
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count >= 2 else { print("usage"); exit(2) }

// MARK: - Shared helpers

func readComponents(_ source: SCNGeometrySource) -> [Float] {
    let count = source.vectorCount, components = source.componentsPerVector
    let bytes = source.bytesPerComponent, stride = source.dataStride, offset = source.dataOffset
    var out = [Float](repeating: 0, count: count * components)
    source.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let base = raw.baseAddress else { return }
        for v in 0..<count {
            for c in 0..<components {
                let at = offset + v * stride + c * bytes
                guard at + bytes <= raw.count else { continue }
                let p = base + at
                if source.usesFloatComponents {
                    out[v * components + c] = bytes == 8 ? Float(p.loadUnaligned(as: Double.self)) : p.loadUnaligned(as: Float.self)
                } else {
                    switch bytes {
                    case 1: out[v * components + c] = Float(p.load(as: UInt8.self))
                    case 2: out[v * components + c] = Float(p.loadUnaligned(as: UInt16.self))
                    case 4: out[v * components + c] = Float(p.loadUnaligned(as: UInt32.self))
                    default: out[v * components + c] = Float(p.loadUnaligned(as: UInt64.self))
                    }
                }
            }
        }
    }
    return out
}

func readIndices(_ element: SCNGeometryElement) -> [UInt32] {
    guard element.primitiveType == .triangles else { return [] }
    let count = element.primitiveCount * 3
    let bytes = element.bytesPerIndex
    var out = [UInt32](repeating: 0, count: count)
    element.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let base = raw.baseAddress else { return }
        for i in 0..<count where (i + 1) * bytes <= raw.count {
            switch bytes {
            case 1: out[i] = UInt32((base + i).load(as: UInt8.self))
            case 2: out[i] = UInt32((base + i * 2).loadUnaligned(as: UInt16.self))
            default: out[i] = (base + i * 4).loadUnaligned(as: UInt32.self)
            }
        }
    }
    return out
}

func cgImage(from contents: Any?) -> CGImage? {
    guard let contents else { return nil }
    if CFGetTypeID(contents as CFTypeRef) == CGImage.typeID { return (contents as! CGImage) }
    if let image = contents as? NSImage { return image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
    var url: URL?
    if let u = contents as? URL { url = u } else if let s = contents as? String {
        url = s.hasPrefix("file:") ? URL(string: s) : URL(fileURLWithPath: s)
    }
    guard let url else { return nil }
    // USD importer: file:///path/model.usdz?offset=N&size=M (an image inside the zip).
    let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let items = parts?.queryItems ?? []
    if let off = items.first(where: { $0.name == "offset" })?.value.flatMap(Int.init),
       let size = items.first(where: { $0.name == "size" })?.value.flatMap(Int.init),
       let handle = FileHandle(forReadingAtPath: url.path) {
        try? handle.seek(toOffset: UInt64(off))
        let data = handle.readData(ofLength: size)
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        return nil
    }
    if let source = CGImageSourceCreateWithURL(url as CFURL, nil) { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
    return nil
}

func solidColor(_ contents: Any?) -> SIMD3<Float>? {
    if let c = contents as? NSColor, let rgb = c.usingColorSpace(.deviceRGB) {
        return SIMD3<Float>(Float(rgb.redComponent), Float(rgb.greenComponent), Float(rgb.blueComponent))
    }
    if let contents, CFGetTypeID(contents as CFTypeRef) == CGColor.typeID {
        let c = contents as! CGColor
        let comps = c.components ?? [0.6, 0.6, 0.6]
        return comps.count >= 3 ? SIMD3<Float>(Float(comps[0]), Float(comps[1]), Float(comps[2]))
            : SIMD3<Float>(repeating: Float(comps[0]))
    }
    return nil
}

func writeImage(_ image: CGImage, to url: URL, jpeg: Bool, quality: Double = 0.88) {
    let type = (jpeg ? UTType.jpeg : UTType.png).identifier as CFString
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

func makeContext(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func resized(_ image: CGImage, _ size: Int) -> CGImage {
    let ctx = makeContext(size, size)
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()!
}

// MARK: - export

func export() {
    let input = URL(fileURLWithPath: args[2])
    let objURL = URL(fileURLWithPath: args[3])
    let atlasURL = URL(fileURLWithPath: args[4])
    var nodeName: String?
    var useEmission = false
    var i = 5
    while i < args.count {
        if args[i] == "--node", i + 1 < args.count { nodeName = args[i + 1]; i += 2; continue }
        if args[i] == "--emission" { useEmission = true }
        i += 1
    }
    guard let scene = try? SCNScene(url: input, options: [.checkConsistency: false]) else { print("ERROR: load"); exit(1) }
    var root = scene.rootNode
    if let nodeName {
        guard let n = scene.rootNode.childNode(withName: nodeName, recursively: true) else { print("ERROR: node \(nodeName)"); exit(1) }
        root = n
    }

    var positions: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var tris: [(UInt32, UInt32, UInt32, Int)] = [] // a, b, c, material slot
    var materials: [SCNMaterial] = []
    var slots: [ObjectIdentifier: Int] = [:]

    root.enumerateHierarchy { node, _ in
        guard let geometry = node.geometry, !node.isHidden, let vs = geometry.sources(for: .vertex).first else { return }
        let raw = readComponents(vs)
        let count = vs.vectorCount
        var local: [SIMD3<Float>] = (0..<count).map { SIMD3<Float>(raw[$0 * 3], raw[$0 * 3 + 1], raw[$0 * 3 + 2]) }
        if let skinner = node.skinner {
            let w = readComponents(skinner.boneWeights), idx = readComponents(skinner.boneIndices)
            let k = skinner.boneWeights.componentsPerVector
            let inv = (skinner.boneInverseBindTransforms ?? []).map { simd_float4x4($0.scnMatrix4Value) }
            let bones = skinner.bones.map { $0.simdWorldTransform }
            let bind = simd_float4x4(skinner.baseGeometryBindTransform)
            for v in 0..<count {
                let p = bind * SIMD4<Float>(local[v], 1)
                var acc = SIMD4<Float>(repeating: 0)
                var total: Float = 0
                for j in 0..<k {
                    let weight = w[v * k + j], b = Int(idx[v * k + j])
                    guard weight > 0, b >= 0, b < bones.count, b < inv.count else { continue }
                    acc += weight * (bones[b] * inv[b] * p)
                    total += weight
                }
                local[v] = total > 0 ? SIMD3<Float>(acc.x, acc.y, acc.z) / total : SIMD3<Float>(p.x, p.y, p.z)
            }
        } else {
            let m = node.simdWorldTransform
            for v in 0..<count {
                let p = m * SIMD4<Float>(local[v], 1)
                local[v] = SIMD3<Float>(p.x, p.y, p.z)
            }
        }
        var uv = [SIMD2<Float>](repeating: SIMD2<Float>(0.5, 0.5), count: count)
        if let ts = geometry.sources(for: .texcoord).first, ts.vectorCount == count {
            let t = readComponents(ts)
            for v in 0..<count { uv[v] = SIMD2<Float>(t[v * 2], t[v * 2 + 1]) }
        }
        let base = UInt32(positions.count)
        positions += local
        uvs += uv
        for (e, element) in geometry.elements.enumerated() {
            let material = geometry.materials.isEmpty ? SCNMaterial() : geometry.materials[e % geometry.materials.count]
            let key = ObjectIdentifier(material)
            let slot = slots[key] ?? { let s = materials.count; materials.append(material); slots[key] = s; return s }()
            let list = readIndices(element)
            var t = 0
            while t + 2 < list.count {
                tris.append((base + list[t], base + list[t + 1], base + list[t + 2], slot))
                t += 3
            }
        }
    }
    guard !tris.isEmpty else { print("ERROR: no triangles"); exit(1) }

    // Normalise: feet at 0, height 1, centred on x / z.
    var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
    for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
    let height = hi.y - lo.y
    let center = SIMD3<Float>((lo.x + hi.x) / 2, lo.y, (lo.z + hi.z) / 2)
    positions = positions.map { ($0 - center) / height }
    print("export: \(tris.count) tris, \(materials.count) materials, raw height \(height)")

    // Per-material surface area and mean height (head / face materials get more atlas).
    var area = [Float](repeating: 0, count: materials.count)
    var heightSum = [Float](repeating: 0, count: materials.count)
    var uvMin = [SIMD2<Float>](repeating: SIMD2<Float>(repeating: 1e9), count: materials.count)
    var uvMax = [SIMD2<Float>](repeating: SIMD2<Float>(repeating: -1e9), count: materials.count)
    for t in tris {
        let a = positions[Int(t.0)], b = positions[Int(t.1)], c = positions[Int(t.2)]
        let s = simd_length(simd_cross(b - a, c - a)) / 2
        area[t.3] += s
        heightSum[t.3] += s * (a.y + b.y + c.y) / 3
        for v in [t.0, t.1, t.2] { uvMin[t.3] = simd_min(uvMin[t.3], uvs[Int(v)]); uvMax[t.3] = simd_max(uvMax[t.3], uvs[Int(v)]) }
    }
    var images: [CGImage?] = []
    var colors: [SIMD3<Float>] = []
    for (m, material) in materials.enumerated() {
        var image = cgImage(from: useEmission ? material.emission.contents : material.diffuse.contents)
        if image == nil { image = cgImage(from: material.emission.contents) }
        images.append(image)
        colors.append(solidColor(material.diffuse.contents) ?? SIMD3<Float>(0.6, 0.6, 0.6))
        let meanY = area[m] > 0 ? heightSum[m] / area[m] : 0
        print(String(format: "  mat %@ area %.4f meanY %.2f uv (%.2f,%.2f)-(%.2f,%.2f) image %@", material.name ?? "?",
                     area[m], meanY, uvMin[m].x, uvMin[m].y, uvMax[m].x, uvMax[m].y,
                     image.map { "\($0.width)x\($0.height)" } ?? "none"))
    }

    // Tile sizes: side ∝ sqrt(weighted area), rounded down to powers of two,
    // packed with a buddy allocator (always fits when sorted descending).
    let atlasSize = 2048
    var weight = (0..<materials.count).map { m -> Float in
        let meanY = area[m] > 0 ? heightSum[m] / area[m] : 0
        let headBoost: Float = meanY > 0.86 ? 4 : 1
        return images[m] == nil ? 0.0002 : max(area[m] * headBoost, 1e-6)
    }
    let totalWeight = weight.reduce(0, +)
    weight = weight.map { $0 / totalWeight }
    var sizes = weight.map { w -> Int in
        let ideal = Float(atlasSize) * sqrt(w)
        var s = 16
        while s * 2 <= Int(ideal) && s * 2 <= atlasSize { s *= 2 }
        return s
    }
    // Grow tiles while space remains (largest-weight first).
    func usedArea() -> Int { sizes.reduce(0) { $0 + $1 * $1 } }
    var grew = true
    while grew {
        grew = false
        for m in weight.indices.sorted(by: { weight[$0] > weight[$1] }) where sizes[m] < atlasSize {
            let extra = 3 * sizes[m] * sizes[m]
            if usedArea() + extra <= atlasSize * atlasSize, images[m] != nil {
                sizes[m] *= 2
                grew = true
            }
        }
    }
    var free: [Int: [SIMD2<Int>]] = [atlasSize: [SIMD2<Int>(0, 0)]]
    var origin = [SIMD2<Int>](repeating: .zero, count: materials.count)
    for m in sizes.indices.sorted(by: { sizes[$0] > sizes[$1] }) {
        let want = sizes[m]
        var s = want
        while (free[s] ?? []).isEmpty && s < atlasSize { s *= 2 }
        guard let block = free[s]?.popLast() else { print("ERROR: atlas full"); exit(1) }
        // Keep the top-left quadrant, free the other three, until the size fits.
        while s > want {
            s /= 2
            free[s, default: []].append(block &+ SIMD2<Int>(s, 0))
            free[s, default: []].append(block &+ SIMD2<Int>(0, s))
            free[s, default: []].append(block &+ SIMD2<Int>(s, s))
        }
        origin[m] = block
    }

    let ctx = makeContext(atlasSize, atlasSize)
    ctx.interpolationQuality = .high
    ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: atlasSize, height: atlasSize))
    for m in materials.indices {
        let o = origin[m], s = sizes[m]
        // CG's origin is bottom-left; atlas rows count from the top (SceneKit v down).
        let rect = CGRect(x: o.x, y: atlasSize - o.y - s, width: s, height: s)
        if let image = images[m] {
            // Cut-out textures (hair cards, lashes): fill the clear texels with the
            // mean visible colour; the ped renders opaque, so no grey halos.
            let mean = makeContext(4, 4)
            mean.interpolationQuality = .medium
            mean.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 4))
            if let px = mean.data?.assumingMemoryBound(to: UInt8.self) {
                var rgb = SIMD3<Float>(repeating: 0), alpha: Float = 0
                for k in 0..<16 {
                    rgb += SIMD3<Float>(Float(px[k * 4]), Float(px[k * 4 + 1]), Float(px[k * 4 + 2]))
                    alpha += Float(px[k * 4 + 3])
                }
                if alpha > 1 {
                    rgb /= alpha
                    ctx.setFillColor(CGColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1))
                    ctx.fill(rect)
                }
            }
            ctx.draw(image, in: rect)
        } else {
            let c = colors[m]
            ctx.setFillColor(CGColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1))
            ctx.fill(rect)
        }
    }
    writeImage(ctx.makeImage()!, to: atlasURL, jpeg: false)

    // OBJ: welded positions, wedge UVs remapped into each material's tile.
    var weld: [SIMD3<Int32>: Int] = [:]
    var welded: [SIMD3<Float>] = []
    var remap = [Int](repeating: 0, count: positions.count)
    for (i, p) in positions.enumerated() {
        let key = SIMD3<Int32>(Int32((p.x * 200000).rounded()), Int32((p.y * 200000).rounded()), Int32((p.z * 200000).rounded()))
        if let w = weld[key] { remap[i] = w } else { weld[key] = welded.count; remap[i] = welded.count; welded.append(p) }
    }
    let mtlName = objURL.deletingPathExtension().lastPathComponent + ".mtl"
    var out = "# pedprep export\nmtllib \(mtlName)\n"
    out.reserveCapacity(tris.count * 80)
    for p in welded { out += String(format: "v %.6f %.6f %.6f\n", p.x, p.y, p.z) }
    var vtIndex = 0
    var faces = ""
    for t in tris {
        let m = t.3
        let o = SIMD2<Float>(Float(origin[m].x), Float(origin[m].y)), s = Float(sizes[m])
        var corner = [SIMD2<Float>]()
        for v in [t.0, t.1, t.2] { corner.append(uvs[Int(v)]) }
        // Tiling UVs: shift the triangle into [0, 1] by whole tiles, then clamp.
        let shift = SIMD2<Float>(floor(min(corner[0].x, corner[1].x, corner[2].x)),
                                 floor(min(corner[0].y, corner[1].y, corner[2].y)))
        var ids: [Int] = []
        for uv in corner {
            let u = simd_clamp(uv - shift, SIMD2<Float>(repeating: 0), SIMD2<Float>(repeating: 1))
            // Half-texel inset keeps bilinear taps inside the tile.
            let px = o + SIMD2<Float>(1, 1) + u * (s - 2)
            // OBJ / MeshLab texture space is v-up; SceneKit's is v-down (flipped back in `rig`).
            out += String(format: "vt %.6f %.6f\n", px.x / Float(atlasSize), 1 - px.y / Float(atlasSize))
            vtIndex += 1
            ids.append(vtIndex)
        }
        faces += "f \(remap[Int(t.0)] + 1)/\(ids[0]) \(remap[Int(t.1)] + 1)/\(ids[1]) \(remap[Int(t.2)] + 1)/\(ids[2])\n"
    }
    out += "usemtl atlas\n" + faces
    try? out.write(to: objURL, atomically: true, encoding: .utf8)
    try? "newmtl atlas\nKd 1 1 1\nmap_Kd \(atlasURL.lastPathComponent)\n".write(
        to: objURL.deletingLastPathComponent().appendingPathComponent(mtlName), atomically: true, encoding: .utf8)
    print("export: \(welded.count) welded vertices -> \(objURL.lastPathComponent)")
}

// MARK: - rig

struct Mesh {
    var p: [SIMD3<Float>] = []      // welded positions
    var t: [SIMD2<Float>] = []      // texcoords
    var faces: [(SIMD3<Int32>, SIMD3<Int32>)] = [] // position idx, texcoord idx
}

func readOBJ(_ url: URL) -> Mesh {
    var mesh = Mesh()
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return mesh }
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let head = f.first else { continue }
        if head == "v", f.count >= 4 {
            mesh.p.append(SIMD3<Float>(Float(f[1])!, Float(f[2])!, Float(f[3])!))
        } else if head == "vt", f.count >= 3 {
            mesh.t.append(SIMD2<Float>(Float(f[1])!, 1 - Float(f[2])!))
        } else if head == "f", f.count >= 4 {
            func parse(_ s: Substring) -> (Int32, Int32) {
                let parts = s.split(separator: "/", omittingEmptySubsequences: false)
                let v = Int32(parts[0])! - 1
                let t = parts.count > 1 && !parts[1].isEmpty ? Int32(parts[1])! - 1 : 0
                return (v, t)
            }
            let corners = f.dropFirst().map(parse)
            for k in 1..<(corners.count - 1) {
                mesh.faces.append((SIMD3<Int32>(corners[0].0, corners[k].0, corners[k + 1].0),
                                   SIMD3<Int32>(corners[0].1, corners[k].1, corners[k + 1].1)))
            }
        }
    }
    return mesh
}

func segmentDistance(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    let ab = b - a
    let t = simd_clamp(simd_dot(p - a, ab) / max(simd_dot(ab, ab), 1e-9), 0, 1)
    return simd_distance(p, a + t * ab)
}

struct Heap {
    var items: [(Float, Int32)] = []
    mutating func push(_ d: Float, _ v: Int32) {
        items.append((d, v))
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if items[parent].0 <= items[i].0 { break }
            items.swapAt(parent, i); i = parent
        }
    }
    mutating func pop() -> (Float, Int32)? {
        guard !items.isEmpty else { return nil }
        let top = items[0]
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < items.count && items[l].0 < items[m].0 { m = l }
                if r < items.count && items[r].0 < items[m].0 { m = r }
                if m == i { break }
                items.swapAt(i, m); i = m
            }
        }
        return top
    }
}

func rig() {
    let objURL = URL(fileURLWithPath: args[2])
    let atlasURL = URL(fileURLWithPath: args[3])
    let outDir = URL(fileURLWithPath: args[4])
    let name = args[5]
    let targetHeight = Float(args[6]) ?? 1.75
    let atlasPx = Int(args[7]) ?? 1024
    var opt: [String: Float] = [:]
    for a in args.dropFirst(8) {
        let kv = a.split(separator: "=")
        if kv.count == 2, let v = Float(kv[1]) { opt[String(kv[0])] = v }
    }
    func o(_ key: String, _ fallback: Float) -> Float { opt[key] ?? fallback }
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    var mesh = readOBJ(objURL)
    guard !mesh.faces.isEmpty else { print("ERROR: empty obj"); exit(1) }
    // Re-normalise (decimation moves the extremes a little).
    var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
    for p in mesh.p { lo = simd_min(lo, p); hi = simd_max(hi, p) }
    let h0 = hi.y - lo.y
    mesh.p = mesh.p.map { SIMD3<Float>($0.x - (lo.x + hi.x) / 2, $0.y - lo.y, $0.z - (lo.z + hi.z) / 2) / h0 }

    func band(_ y0: Float, _ y1: Float, _ keep: (SIMD3<Float>) -> Bool = { _ in true }) -> [SIMD3<Float>] {
        mesh.p.filter { $0.y >= y0 && $0.y <= y1 && keep($0) }
    }
    func centroid(_ pts: [SIMD3<Float>]) -> SIMD3<Float>? {
        pts.isEmpty ? nil : pts.reduce(SIMD3<Float>(repeating: 0), +) / Float(pts.count)
    }
    func rotateY(_ angle: Float) {
        let c = cos(angle), s = sin(angle)
        mesh.p = mesh.p.map { SIMD3<Float>(c * $0.x + s * $0.z, $0.y, -s * $0.x + c * $0.z) }
    }

    // Facing: shoulders spread along X; toes point +Z.
    let shoulders = band(0.74, 0.86)
    let ex = shoulders.map { abs($0.x) }.max() ?? 0, ez = shoulders.map { abs($0.z) }.max() ?? 0
    if ez > ex * 1.25 { rotateY(.pi / 2); print("rig: turned 90° (lateral axis was Z)") }
    if let toes = centroid(band(0, 0.035)), let shins = centroid(band(0.1, 0.2)), toes.z < shins.z {
        rotateY(.pi); print("rig: turned 180° (toes pointed -Z)")
    }
    if let yaw = opt["yaw"] { rotateY(yaw * .pi / 180) }
    // Centre on the pelvis.
    if let pelvis = centroid(band(0.47, 0.55) { abs($0.x) < 0.14 }) {
        mesh.p = mesh.p.map { $0 - SIMD3<Float>(pelvis.x, 0, pelvis.z) }
    }

    func zAt(_ y: Float) -> Float { centroid(band(y - 0.02, y + 0.02) { abs($0.x) < 0.1 })?.z ?? 0 }
    var rest = [SIMD3<Float>](repeating: .zero, count: 16)
    rest[0] = SIMD3<Float>(0, o("pelvisY", 0.53), zAt(0.52))
    rest[1] = SIMD3<Float>(0, 0.62, zAt(0.62))
    rest[2] = SIMD3<Float>(0, 0.72, zAt(0.72))
    rest[3] = SIMD3<Float>(0, 0.835, zAt(0.83))
    let headTop = SIMD3<Float>(0, 0.98, zAt(0.92))
    var tips = [SIMD3<Float>](repeating: .zero, count: 2)
    var toes = [SIMD3<Float>](repeating: .zero, count: 2)
    for (k, side) in [Float(1), -1].enumerated() {
        let legKeep: (SIMD3<Float>) -> Bool = { side * $0.x > 0.004 && abs($0.x) < o("legMaxX", 0.19) }
        let thighPts = band(0.41, 0.46, legKeep)
        let kneePts = band(0.26, 0.30, legKeep)
        let anklePts = band(0.05, 0.09, legKeep)
        let hipX = centroid(thighPts)?.x ?? side * 0.08
        let knee = centroid(kneePts) ?? SIMD3<Float>(side * 0.08, 0.28, 0)
        let ankle = centroid(anklePts) ?? SIMD3<Float>(side * 0.08, 0.06, 0)
        let base = k == 0 ? 10 : 13
        rest[base] = SIMD3<Float>(hipX, 0.5, rest[0].z)
        rest[base + 1] = SIMD3<Float>(knee.x, 0.28, knee.z)
        rest[base + 2] = SIMD3<Float>(ankle.x, 0.055, ankle.z - 0.005)
        let foot = mesh.p.filter { $0.y < 0.04 && side * $0.x > 0.004 && abs($0.x) < 0.2 }
        let toeZ = foot.map(\.z).max() ?? (ankle.z + 0.08)
        toes[k] = SIMD3<Float>(ankle.x, 0.02, toeZ - 0.015)

        // Arm: farthest point from the shoulder among outlying vertices.
        let shoulder = SIMD3<Float>(side * o("shoulderX", 0.1), o("shoulderY", 0.81), zAt(0.8))
        let candidates = mesh.p.filter { side * $0.x > o("tipMinX", 0.17) && $0.y > 0.3 && $0.y < 0.95 }
        var tip = shoulder + SIMD3<Float>(side * 0.08, -0.42, 0.02)
        if let far = candidates.max(by: { simd_distance($0, shoulder) < simd_distance($1, shoulder) }),
           simd_distance(far, shoulder) > 0.3 {
            tip = far
        }
        func snap(_ q: SIMD3<Float>, radius: Float) -> SIMD3<Float> {
            let near = mesh.p.filter { simd_distance($0, q) < radius && side * $0.x > 0.06 }
            return near.count >= 6 ? centroid(near)! : q
        }
        let elbow = snap(shoulder + o("elbowT", 0.42) * (tip - shoulder), radius: 0.035)
        let wrist = snap(shoulder + o("wristT", 0.76) * (tip - shoulder), radius: 0.03)
        let a = k == 0 ? 4 : 7
        rest[a] = shoulder
        rest[a + 1] = elbow
        rest[a + 2] = wrist
        tips[k] = tip
    }
    for (j, r) in rest.enumerated() { print(String(format: "  joint %-11@ (%.3f, %.3f, %.3f)", PedModel.jointNames[j], r.x, r.y, r.z)) }

    // Bone segments for weighting; each maps to the joint whose rotation moves it.
    var segs: [(SIMD3<Float>, SIMD3<Float>, Int)] = [
        (SIMD3<Float>(0, 0.46, rest[0].z), rest[1], 0), (rest[1], rest[2], 1), (rest[2], rest[3], 2),
        (rest[3], headTop, 3), (rest[2], rest[4], 2), (rest[2], rest[7], 2),
    ]
    for k in 0..<2 {
        let a = k == 0 ? 4 : 7, l = k == 0 ? 10 : 13
        segs.append((rest[a], rest[a + 1], a))
        segs.append((rest[a + 1], rest[a + 2], a + 1))
        segs.append((rest[a + 2], tips[k], a + 2))
        segs.append((rest[l], rest[l + 1], l))
        segs.append((rest[l + 1], rest[l + 2], l + 1))
        segs.append((rest[l + 2], toes[k], l + 2))
        segs.append((rest[l + 2], SIMD3<Float>(rest[l + 2].x, 0.01, rest[l + 2].z - 0.03), l + 2))
    }
    let V = mesh.p.count
    // Euclidean distance per joint (min over that joint's segments).
    var euclid = [[Float]](repeating: [Float](repeating: .infinity, count: 16), count: V)
    for v in 0..<V {
        for s in segs { euclid[v][s.2] = min(euclid[v][s.2], segmentDistance(mesh.p[v], s.0, s.1)) }
        // Anatomical limits: no arm bones low down, no leg bones in the chest.
        let y = mesh.p[v].y
        if y < 0.28 { for j in 4...9 { euclid[v][j] = .infinity } }
        if y > 0.62 { for j in 10...15 { euclid[v][j] = .infinity } }
        if y < 0.4 { for j in 1...3 { euclid[v][j] = .infinity } }
        // Sides: left joints never take clearly-right vertices and vice versa.
        let x = mesh.p[v].x
        if x < -0.025 { for j in [4, 5, 6, 10, 11, 12] { euclid[v][j] = .infinity } }
        if x > 0.025 { for j in [7, 8, 9, 13, 14, 15] { euclid[v][j] = .infinity } }
        // Feet and lower shins only follow their own knee / ankle.
        if y < 0.12 { for j in 0..<16 where ![11, 12, 14, 15].contains(j) { euclid[v][j] = .infinity } }
    }
    // Adjacency.
    var adj = [[(Int32, Float)]](repeating: [], count: V)
    for f in mesh.faces {
        let ids = [f.0.x, f.0.y, f.0.z]
        for (a, b) in [(0, 1), (1, 2), (2, 0)] {
            let i = Int(ids[a]), j = Int(ids[b])
            let d = simd_distance(mesh.p[i], mesh.p[j])
            adj[i].append((Int32(j), d)); adj[j].append((Int32(i), d))
        }
    }
    // Seeds: vertices clearly closest to one joint; geodesic spread from them.
    var geo = [[Float]](repeating: [Float](repeating: .infinity, count: 16), count: V)
    for j in 0..<16 {
        var heap = Heap()
        for v in 0..<V {
            let d = euclid[v][j]
            guard d.isFinite, d < 0.12 else { continue }
            var second: Float = .infinity
            for k in 0..<16 where k != j { second = min(second, euclid[v][k]) }
            if d < 0.6 * second {
                geo[v][j] = d
                heap.push(d, Int32(v))
            }
        }
        while let (d, v) = heap.pop() {
            let vi = Int(v)
            if d > geo[vi][j] { continue }
            for (n, len) in adj[vi] {
                let ni = Int(n)
                guard euclid[ni][j].isFinite else { continue }
                let nd = d + len
                if nd < geo[ni][j] { geo[ni][j] = nd; heap.push(nd, n) }
            }
        }
    }
    // Weights.
    var weights = [[Float]](repeating: [Float](repeating: 0, count: 16), count: V)
    var fallbacks = 0
    for v in 0..<V {
        var dist = geo[v]
        if !dist.contains(where: { $0.isFinite }) { dist = euclid[v]; fallbacks += 1 }
        let best = dist.min() ?? 1
        var row = [Float](repeating: 0, count: 16)
        for j in 0..<16 where dist[j].isFinite && dist[j] < best * 2.2 + 0.01 {
            row[j] = pow((best + 0.004) / (dist[j] + 0.004), 4)
        }
        let total = row.reduce(0, +)
        weights[v] = total > 0 ? row.map { $0 / total } : { var r = row; r[0] = 1; return r }()
    }
    // Rigid long props (spears, staffs): whole component follows the joint nearest its centre.
    var comp = [Int](repeating: -1, count: V)
    var comps = 0
    for s in 0..<V where comp[s] < 0 {
        var stack = [s]; comp[s] = comps
        var members: [Int] = []
        while let v = stack.popLast() {
            members.append(v)
            for (n, _) in adj[v] where comp[Int(n)] < 0 { comp[Int(n)] = comps; stack.append(Int(n)) }
        }
        let ys = members.map { mesh.p[$0].y }
        if opt["rigid"] == 1, members.count < V / 12, (ys.max()! - ys.min()!) > 0.45, let c = centroid(members.map { mesh.p[$0] }) {
            var bestJ = 0, bestD = Float.infinity
            for sgm in segs { let d = segmentDistance(c, sgm.0, sgm.1); if d < bestD { bestD = d; bestJ = sgm.2 } }
            for v in members { var r = [Float](repeating: 0, count: 16); r[bestJ] = 1; weights[v] = r }
            print("rig: rigid component \(members.count) verts -> \(PedModel.jointNames[bestJ])")
        }
        comps += 1
    }
    // Smooth across the surface.
    for _ in 0..<2 {
        var next = weights
        for v in 0..<V where !adj[v].isEmpty {
            var acc = [Float](repeating: 0, count: 16)
            for (n, _) in adj[v] { for j in 0..<16 { acc[j] += weights[Int(n)][j] } }
            let inv = 1 / Float(adj[v].count)
            for j in 0..<16 { next[v][j] = 0.5 * weights[v][j] + 0.5 * acc[j] * inv }
        }
        weights = next
    }
    print("rig: \(V) vertices, \(mesh.faces.count) triangles, \(comps) components, \(fallbacks) euclidean fallbacks")

    // GPU vertices: unique (position, texcoord) pairs.
    var normals = [SIMD3<Float>](repeating: .zero, count: V)
    for f in mesh.faces {
        let a = mesh.p[Int(f.0.x)], b = mesh.p[Int(f.0.y)], c = mesh.p[Int(f.0.z)]
        let n = simd_cross(b - a, c - a)
        for i in [f.0.x, f.0.y, f.0.z] { normals[Int(i)] += n }
    }
    normals = normals.map { simd_length($0) > 1e-12 ? simd_normalize($0) : SIMD3<Float>(0, 1, 0) }
    var key: [SIMD2<Int32>: UInt16] = [:]
    var vdata = Data()
    var indices: [UInt16] = []
    var count = 0
    let scale = targetHeight
    for f in mesh.faces {
        for c in 0..<3 {
            let pi = f.0[c], ti = f.1[c]
            let k = SIMD2<Int32>(pi, ti)
            if let existing = key[k] { indices.append(existing); continue }
            guard count < 65535 else { print("ERROR: too many vertices"); exit(1) }
            key[k] = UInt16(count)
            indices.append(UInt16(count))
            count += 1
            let p = mesh.p[Int(pi)] * scale, n = normals[Int(pi)]
            let uv = Int(ti) < mesh.t.count ? mesh.t[Int(ti)] : SIMD2<Float>(0.5, 0.5)
            for value in [p.x, p.y, p.z, n.x, n.y, n.z, uv.x, uv.y] { withUnsafeBytes(of: value) { vdata.append(contentsOf: $0) } }
            let row = weights[Int(pi)]
            let top = (0..<16).sorted { row[$0] > row[$1] }.prefix(4)
            let total = top.reduce(Float(0)) { $0 + row[$1] }
            var js = [UInt8](), ws = [UInt8]()
            for j in top { js.append(UInt8(j)); ws.append(UInt8(max(0, min(255, (row[j] / max(total, 1e-6) * 255).rounded())))) }
            vdata.append(contentsOf: js); vdata.append(contentsOf: ws)
        }
    }
    var file = Data()
    func put<T>(_ v: T) { withUnsafeBytes(of: v) { file.append(contentsOf: $0) } }
    put(PedModel.magic); put(PedModel.version); put(UInt32(count)); put(UInt32(indices.count)); put(UInt32(16)); put(targetHeight)
    for j in 0..<16 { put(Int32(PedModel.parents[j])); let r = rest[j] * scale; put(r.x); put(r.y); put(r.z) }
    file.append(vdata)
    for i in indices { put(i) }
    let pedURL = outDir.appendingPathComponent("\(name).gdaped")
    try? file.write(to: pedURL)
    if let src = CGImageSourceCreateWithURL(atlasURL as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) {
        writeImage(resized(image, atlasPx), to: outDir.appendingPathComponent("\(name).jpg"), jpeg: true, quality: 0.86)
    }
    print("rig: wrote \(name).gdaped (\(count) vertices, \(indices.count / 3) triangles, \(file.count / 1024) KB)")
    preview(pedURL, name: name)
}

// MARK: - preview (runtime loader + walk cycle)

func preview(_ url: URL, name: String) {
    guard let model = PedModel.load(url: url) else { print("ERROR: PedModel.load failed"); return }
    let scene = SCNScene()
    scene.background.contents = NSColor(white: 0.62, alpha: 1)
    let key = SCNNode(); key.light = SCNLight(); key.light!.type = .directional; key.light!.intensity = 900
    key.simdEulerAngles = SIMD3<Float>(-0.7, 0.5, 0); scene.rootNode.addChildNode(key)
    let fill = SCNNode(); fill.light = SCNLight(); fill.light!.type = .ambient; fill.light!.intensity = 550
    scene.rootNode.addChildNode(fill)
    let h = model.height
    // Row 1 (front): rest with joints, then walk phases; row 2: side view of the same.
    let phases: [(Float, Float)] = [(0, -1), (0, 1), (.pi / 2, 1), (.pi, 1), (1.5 * .pi, 1), (0.4, 1.6)]
    for row in 0..<2 {
        for (i, ph) in phases.enumerated() {
            let inst = model.makeInstance()
            if ph.1 >= 0 { inst.pose(phase: ph.0, amount: ph.1, time: 0) }
            inst.node.simdPosition = SIMD3<Float>((Float(i) - 2.5) * h * 0.62, row == 0 ? h * 1.08 : 0, 0)
            if row == 1 { inst.node.simdEulerAngles = SIMD3<Float>(0, .pi / 2, 0) }
            if ph.1 < 0 {
                for j in inst.joints {
                    let dot = SCNNode(geometry: SCNSphere(radius: CGFloat(h * 0.018)))
                    dot.geometry?.firstMaterial?.diffuse.contents = NSColor.red
                    dot.geometry?.firstMaterial?.readsFromDepthBuffer = false
                    dot.renderingOrder = 10
                    j.addChildNode(dot)
                }
                inst.mesh.opacity = 0.55
            }
            scene.rootNode.addChildNode(inst.node)
        }
    }
    let camera = SCNNode(); camera.camera = SCNCamera()
    camera.camera!.usesOrthographicProjection = true
    camera.camera!.orthographicScale = Double(h * 1.12)
    camera.simdPosition = SIMD3<Float>(0, h * 1.05, 10)
    scene.rootNode.addChildNode(camera)
    let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
    renderer.scene = scene
    renderer.pointOfView = camera
    renderer.autoenablesDefaultLighting = false
    let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1400, height: 840), antialiasingMode: .multisampling4X)
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    let previewURL = url.deletingLastPathComponent().appendingPathComponent("\(name)_preview.jpg")
    writeImage(cg, to: previewURL, jpeg: true, quality: 0.7)
    if let data = try? Data(contentsOf: previewURL) {
        print("BEGIN-PREVIEW \(name)")
        let b64 = data.base64EncodedString()
        var i = b64.startIndex
        while i < b64.endIndex { let j = b64.index(i, offsetBy: 120, limitedBy: b64.endIndex) ?? b64.endIndex; print(b64[i..<j]); i = j }
        print("END-PREVIEW \(name)")
    }
}

switch args[1] {
case "export": export()
case "rig": rig()
default: print("unknown command"); exit(2)
}
