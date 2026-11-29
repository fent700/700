import Foundation
import SceneKit
import simd

/// Triangles gathered from a node subtree into one coordinate space, with
/// per-triangle materials. The common currency for static batching, splitting
/// car wheels off a body, and cutting city kits into individual buildings.
///
/// Reads 32-bit float vertex data and triangle / triangle-strip / polygon
/// elements. Anything else (skinned or morphed meshes, lines, points, packed
/// formats) is kept untouched in `leftovers`.
final class TriangleSoup {
    /// Geometries with this name get box-projected UVs in metres when rebuilt,
    /// so tiling textures line up across every building in a batch.
    static let boxUVTag = "gda.boxUV"
    private static let fallbackMaterial = PBRMaterialFactory.solid(.gray, roughness: 0.8)

    private(set) var positions: [SIMD3<Float>] = []
    private(set) var normals: [SIMD3<Float>] = []
    private(set) var uvs: [SIMD2<Float>] = []
    /// Three vertex indices per triangle.
    private(set) var indices: [UInt32] = []
    private(set) var triangleMaterial: [Int32] = []
    private(set) var triangleBoxUV: [Bool] = []
    private(set) var materials: [SCNMaterial] = []
    /// Geometry that couldn't be read, as nodes positioned in the soup's space.
    private(set) var leftovers: [SCNNode] = []
    private var materialSlots: [ObjectIdentifier: Int32] = [:]
    /// Names of the nodes / geometries that used each material (same order as
    /// `materials`), so classification can go by mesh names ("Windshield").
    private(set) var materialSourceNames: [[String]] = []

    var triangleCount: Int { triangleMaterial.count }

    // MARK: - Gathering

    /// Adds every geometry under `root`, expressed in `space`'s coordinates.
    func collect(_ root: SCNNode, in space: SCNNode) {
        root.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            let transform = node.simdConvertTransform(matrix_identity_float4x4, to: space)
            let deformed = node.skinner != nil || node.morpher != nil
            let names = [node.name, geometry.name].compactMap { $0 }.filter { !$0.isEmpty }
            if deformed || !self.append(geometry, transform: transform, sourceNames: names) {
                let copy = SCNNode(geometry: geometry)
                copy.simdTransform = transform
                copy.castsShadow = node.castsShadow
                self.leftovers.append(copy)
            }
        }
    }

    /// Appends one geometry. Returns false (and adds nothing) if it can't be read.
    @discardableResult
    func append(_ geometry: SCNGeometry, transform: simd_float4x4, sourceNames: [String] = []) -> Bool {
        guard let vertexSource = geometry.sources(for: .vertex).first,
              let rawPositions = TriangleSoup.readFloats(vertexSource, components: 3) else { return false }
        let count = vertexSource.vectorCount
        let elementIndices = geometry.elements.map { TriangleSoup.triangleIndices(of: $0) }
        guard count > 0, !elementIndices.isEmpty, !elementIndices.contains(where: { $0 == nil }) else { return false }

        var rawNormals: [Float]?
        if let source = geometry.sources(for: .normal).first, source.vectorCount == count {
            rawNormals = TriangleSoup.readFloats(source, components: 3)
        }
        var rawUVs: [Float]?
        if let source = geometry.sources(for: .texcoord).first, source.vectorCount == count {
            rawUVs = TriangleSoup.readFloats(source, components: 2)
        }

        let normalMatrix = TriangleSoup.normalMatrix(transform)
        let mirrored = simd_determinant(normalMatrix) < 0
        let base = UInt32(positions.count)
        let firstTriangle = triangleCount

        positions.reserveCapacity(positions.count + count)
        normals.reserveCapacity(normals.count + count)
        uvs.reserveCapacity(uvs.count + count)
        for v in 0..<count {
            let p = transform * SIMD4<Float>(rawPositions[v * 3], rawPositions[v * 3 + 1], rawPositions[v * 3 + 2], 1)
            positions.append(SIMD3<Float>(p.x, p.y, p.z))
            if let n = rawNormals {
                normals.append(TriangleSoup.safeNormalize(normalMatrix * SIMD3<Float>(n[v * 3], n[v * 3 + 1], n[v * 3 + 2])))
            } else {
                normals.append(SIMD3<Float>(0, 1, 0))
            }
            if let uv = rawUVs {
                uvs.append(SIMD2<Float>(uv[v * 2], uv[v * 2 + 1]))
            } else {
                uvs.append(.zero)
            }
        }

        let boxUV = geometry.name == TriangleSoup.boxUVTag
        for (elementIndex, list) in elementIndices.enumerated() {
            guard let list else { continue }
            let material = geometry.materials.isEmpty
                ? TriangleSoup.fallbackMaterial
                : geometry.materials[elementIndex % geometry.materials.count]
            let slot = materialSlot(for: material)
            for name in sourceNames where !materialSourceNames[Int(slot)].contains(name) {
                materialSourceNames[Int(slot)].append(name)
            }
            var t = 0
            while t + 2 < list.count {
                let a = list[t], b = list[t + 1], c = list[t + 2]
                t += 3
                guard Int(a) < count, Int(b) < count, Int(c) < count else { continue }
                indices.append(base + a)
                indices.append(base + (mirrored ? c : b))
                indices.append(base + (mirrored ? b : c))
                triangleMaterial.append(slot)
                triangleBoxUV.append(boxUV)
            }
        }

        if rawNormals == nil {
            recomputeNormals(vertices: Int(base)..<positions.count, triangles: firstTriangle..<triangleCount)
        }
        return true
    }

    private func materialSlot(for material: SCNMaterial) -> Int32 {
        let key = ObjectIdentifier(material)
        if let slot = materialSlots[key] { return slot }
        let slot = Int32(materials.count)
        materials.append(material)
        materialSourceNames.append([])
        materialSlots[key] = slot
        return slot
    }

    private func recomputeNormals(vertices: Range<Int>, triangles: Range<Int>) {
        for v in vertices { normals[v] = .zero }
        for t in triangles {
            let a = Int(indices[t * 3]), b = Int(indices[t * 3 + 1]), c = Int(indices[t * 3 + 2])
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            normals[a] += n
            normals[b] += n
            normals[c] += n
        }
        for v in vertices { normals[v] = TriangleSoup.safeNormalize(normals[v]) }
    }

    // MARK: - Queries

    func bounds(of triangles: [Int]? = nil, transform: simd_float4x4 = matrix_identity_float4x4) -> AxisBounds {
        var bounds = AxisBounds()
        let identity = transform == matrix_identity_float4x4
        func include(_ index: UInt32) {
            let p = positions[Int(index)]
            if identity {
                bounds.include(p)
            } else {
                let q = transform * SIMD4<Float>(p.x, p.y, p.z, 1)
                bounds.include(SIMD3<Float>(q.x, q.y, q.z))
            }
        }
        if let triangles {
            for t in triangles {
                include(indices[t * 3]); include(indices[t * 3 + 1]); include(indices[t * 3 + 2])
            }
        } else {
            for index in indices { include(index) }
        }
        return bounds
    }

    /// Distinct vertex indices used by `triangles`.
    /// Surface area (in the soup's units²) covered by each material slot within `triangles`.
    func materialAreas(of triangles: [Int]) -> [Float] {
        var areas = [Float](repeating: 0, count: materials.count)
        for t in triangles {
            let a = positions[Int(indices[t * 3])], b = positions[Int(indices[t * 3 + 1])]
            let c = positions[Int(indices[t * 3 + 2])]
            let slot = Int(triangleMaterial[t])
            if slot < areas.count { areas[slot] += simd_length(simd_cross(b - a, c - a)) * 0.5 }
        }
        return areas
    }

    func vertices(of triangles: [Int]) -> [Int] {
        var seen = Set<UInt32>()
        var result: [Int] = []
        for t in triangles {
            for k in 0..<3 where seen.insert(indices[t * 3 + k]).inserted {
                result.append(Int(indices[t * 3 + k]))
            }
        }
        return result
    }

    func position(_ vertex: Int) -> SIMD3<Float> { positions[vertex] }

    /// Groups triangles into connected pieces. Vertices closer than `weldTolerance`
    /// count as shared, so meshes split at UV seams or exported as loose STL
    /// triangles still connect.
    func connectedComponents(weldTolerance: Float) -> [[Int]] {
        guard triangleCount > 0 else { return [] }
        let inverse = 1 / max(weldTolerance, 1e-6)
        var keyToID: [SIMD3<Int32>: Int32] = [:]
        keyToID.reserveCapacity(positions.count)
        var vertexID = [Int32](repeating: -1, count: positions.count)

        func weld(_ vertex: Int) -> Int32 {
            if vertexID[vertex] >= 0 { return vertexID[vertex] }
            let p = positions[vertex] * inverse
            let key = SIMD3<Int32>(TriangleSoup.cell(p.x), TriangleSoup.cell(p.y), TriangleSoup.cell(p.z))
            if let existing = keyToID[key] {
                vertexID[vertex] = existing
                return existing
            }
            let id = Int32(keyToID.count)
            keyToID[key] = id
            vertexID[vertex] = id
            return id
        }

        var corners = [Int32](repeating: 0, count: indices.count)
        for i in 0..<indices.count { corners[i] = weld(Int(indices[i])) }

        var parent = [Int32](0..<Int32(keyToID.count))
        func find(_ x: Int32) -> Int32 {
            var root = x
            while parent[Int(root)] != root { root = parent[Int(root)] }
            var current = x
            while parent[Int(current)] != root {
                let next = parent[Int(current)]
                parent[Int(current)] = root
                current = next
            }
            return root
        }
        for t in 0..<triangleCount {
            let a = find(corners[t * 3])
            let b = find(corners[t * 3 + 1])
            if a != b { parent[Int(b)] = a }
            let c = find(corners[t * 3 + 2])
            let a2 = find(a)
            if a2 != c { parent[Int(c)] = a2 }
        }

        var groupOf: [Int32: Int] = [:]
        var groups: [[Int]] = []
        for t in 0..<triangleCount {
            let root = find(corners[t * 3])
            if let g = groupOf[root] {
                groups[g].append(t)
            } else {
                groupOf[root] = groups.count
                groups.append([t])
            }
        }
        return groups
    }

    // MARK: - Rebuilding geometry

    /// Builds one geometry (one element per material) from `triangles` (all if nil),
    /// with `transform` applied. Box-UV-tagged triangles get UVs in metres
    /// projected along their dominant axis.
    func makeGeometry(triangles: [Int]? = nil, transform: simd_float4x4 = matrix_identity_float4x4,
                      materialMap: ((SCNMaterial) -> SCNMaterial)? = nil) -> SCNGeometry? {
        let list = triangles ?? Array(0..<triangleCount)
        guard !list.isEmpty else { return nil }
        let normalMatrix = TriangleSoup.normalMatrix(transform)

        var outPositions: [Float] = []
        var outNormals: [Float] = []
        var outUVs: [Float] = []
        var remap: [Int64: UInt32] = [:]
        var elementIndices: [[UInt32]] = []
        var elementMaterials: [SCNMaterial] = []
        var elementForSlot: [Int32: Int] = [:]

        func transformed(_ vertex: Int) -> SIMD3<Float> {
            let p = positions[vertex]
            let q = transform * SIMD4<Float>(p.x, p.y, p.z, 1)
            return SIMD3<Float>(q.x, q.y, q.z)
        }

        for t in list {
            let slot = triangleMaterial[t]
            let element: Int
            if let existing = elementForSlot[slot] {
                element = existing
            } else {
                element = elementIndices.count
                elementForSlot[slot] = element
                elementIndices.append([])
                let original = materials[Int(slot)]
                elementMaterials.append(materialMap?(original) ?? original)
            }

            let corner = [Int(indices[t * 3]), Int(indices[t * 3 + 1]), Int(indices[t * 3 + 2])]
            var axis: Int64 = 0
            if triangleBoxUV[t] {
                let p0 = transformed(corner[0]), p1 = transformed(corner[1]), p2 = transformed(corner[2])
                let n = simd_abs(simd_cross(p1 - p0, p2 - p0))
                axis = n.y >= n.x && n.y >= n.z ? 2 : (n.x >= n.z ? 1 : 3)
            }

            for vertex in corner {
                let key = Int64(vertex) * 4 + axis
                if let existing = remap[key] {
                    elementIndices[element].append(existing)
                    continue
                }
                let p = transformed(vertex)
                let n = TriangleSoup.safeNormalize(normalMatrix * normals[vertex])
                var uv = uvs[vertex]
                switch axis {
                case 1: uv = SIMD2<Float>(p.z, -p.y)
                case 2: uv = SIMD2<Float>(p.x, p.z)
                case 3: uv = SIMD2<Float>(p.x, -p.y)
                default: break
                }
                let newIndex = UInt32(outPositions.count / 3)
                outPositions.append(contentsOf: [p.x, p.y, p.z])
                outNormals.append(contentsOf: [n.x, n.y, n.z])
                outUVs.append(contentsOf: [uv.x, uv.y])
                remap[key] = newIndex
                elementIndices[element].append(newIndex)
            }
        }

        let sources = [
            TriangleSoup.makeSource(outPositions, semantic: .vertex, components: 3),
            TriangleSoup.makeSource(outNormals, semantic: .normal, components: 3),
            TriangleSoup.makeSource(outUVs, semantic: .texcoord, components: 2)
        ]
        let elements = elementIndices.map { SCNGeometryElement(indices: $0, primitiveType: .triangles) }
        let geometry = SCNGeometry(sources: sources, elements: elements)
        geometry.materials = elementMaterials
        return geometry
    }

    // MARK: - Low-level helpers

    static func makeSource(_ values: [Float], semantic: SCNGeometrySource.Semantic, components: Int) -> SCNGeometrySource {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometrySource(data: data,
                                 semantic: semantic,
                                 vectorCount: values.count / components,
                                 usesFloatComponents: true,
                                 componentsPerVector: components,
                                 bytesPerComponent: MemoryLayout<Float>.size,
                                 dataOffset: 0,
                                 dataStride: MemoryLayout<Float>.size * components)
    }

    static func readFloats(_ source: SCNGeometrySource, components: Int) -> [Float]? {
        guard source.usesFloatComponents, source.bytesPerComponent == 4 else { return nil }
        let count = source.vectorCount
        let available = source.componentsPerVector
        let stride = source.dataStride > 0 ? source.dataStride : available * 4
        let offset = source.dataOffset
        var output: [Float] = []
        output.reserveCapacity(count * components)
        source.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for vector in 0..<count {
                let start = offset + vector * stride
                for component in 0..<components {
                    let byte = start + component * 4
                    if component < available, byte + 4 <= raw.count {
                        output.append(raw.loadUnaligned(fromByteOffset: byte, as: Float.self))
                    } else {
                        output.append(0)
                    }
                }
            }
        }
        return output
    }

    /// Triangle-list indices for an element, or nil if it can't be read.
    static func triangleIndices(of element: SCNGeometryElement) -> [UInt32]? {
        let data = element.data
        let width = element.bytesPerIndex
        guard !data.isEmpty, [1, 2, 4].contains(width) else { return nil }
        let available = data.count / width
        let all: [UInt32] = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [UInt32] in
            var values: [UInt32] = []
            values.reserveCapacity(available)
            for index in 0..<available {
                switch width {
                case 1: values.append(UInt32(raw.load(fromByteOffset: index, as: UInt8.self)))
                case 2: values.append(UInt32(raw.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self)))
                default: values.append(raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self))
                }
            }
            return values
        }

        switch element.primitiveType {
        case .triangles:
            let count = element.primitiveCount * 3
            guard count <= all.count else { return nil }
            return Array(all[0..<count])

        case .triangleStrip:
            let count = element.primitiveCount + 2
            guard count <= all.count, count >= 3 else { return nil }
            var output: [UInt32] = []
            output.reserveCapacity(element.primitiveCount * 3)
            for i in 0..<(count - 2) {
                let a = all[i], b = all[i + 1], c = all[i + 2]
                if a == b || b == c || a == c { continue }
                output.append(contentsOf: i % 2 == 0 ? [a, b, c] : [b, a, c])
            }
            return output

        case .polygon:
            // Layout: primitiveCount vertex counts, then the vertex indices. Fan-triangulate.
            let polygons = element.primitiveCount
            guard polygons <= all.count else { return nil }
            var cursor = polygons
            var output: [UInt32] = []
            for p in 0..<polygons {
                let n = Int(all[p])
                guard n >= 3, cursor + n <= all.count else {
                    cursor += max(n, 0)
                    continue
                }
                for k in 1..<(n - 1) {
                    output.append(contentsOf: [all[cursor], all[cursor + k], all[cursor + k + 1]])
                }
                cursor += n
            }
            return output

        default:
            return nil
        }
    }

    static func normalMatrix(_ matrix: simd_float4x4) -> simd_float3x3 {
        let upper = simd_float3x3(SIMD3<Float>(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z),
                                  SIMD3<Float>(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z),
                                  SIMD3<Float>(matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z))
        guard abs(simd_determinant(upper)) > 1e-12 else { return upper }
        return simd_transpose(simd_inverse(upper))
    }

    static func safeNormalize(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd_length(v)
        return length > 1e-8 && length.isFinite ? v / length : SIMD3<Float>(0, 1, 0)
    }

    private static func cell(_ value: Float) -> Int32 {
        Int32(max(min(value.rounded(.down), 2_000_000_000), -2_000_000_000))
    }
}

// MARK: - Level-of-detail simplification

extension TriangleSoup {
    /// How a material is drawn in a far, texture-free LOD.
    enum FarShading {
        /// Folded into the shared matte vertex-colour material.
        case matte(SIMD3<Float>)
        /// Folded into the shared glossy vertex-colour material (glass, paint, metal).
        case glossy(SIMD3<Float>)
        /// Kept as its own element with this material (emissive neon, lamps).
        case own(SCNMaterial)
        /// A `PaletteAtlas` material: folded into matte / glossy with each vertex's colour read from the atlas.
        case atlas(PaletteAtlas, glossy: Bool)
    }

    /// Vertex-clustering simplification: snaps every vertex to a grid of
    /// `cellSize` metres, averages the positions in each cell and drops
    /// triangles that collapse. Positions are shared across materials and
    /// normal directions, so the result stays watertight; normals and UVs are
    /// kept per (cell, material, normal bucket) so hard edges and material
    /// borders survive. Leftover (unreadable) geometry is not carried over.
    func simplified(cellSize: Float) -> TriangleSoup {
        let result = TriangleSoup()
        guard triangleCount > 0, cellSize > 0 else { return result }
        result.materials = materials
        result.materialSlots = materialSlots
        result.materialSourceNames = materialSourceNames

        let inverse = 1 / cellSize
        var cellID: [SIMD3<Int32>: Int32] = [:]
        var cellSum: [SIMD3<Float>] = []
        var cellCount: [Float] = []
        var cellOfVertex = [Int32](repeating: 0, count: positions.count)
        for (v, p) in positions.enumerated() {
            let q = p * inverse
            let key = SIMD3<Int32>(TriangleSoup.cell(q.x), TriangleSoup.cell(q.y), TriangleSoup.cell(q.z))
            let id: Int32
            if let existing = cellID[key] {
                id = existing
                cellSum[Int(id)] += p
                cellCount[Int(id)] += 1
            } else {
                id = Int32(cellSum.count)
                cellID[key] = id
                cellSum.append(p)
                cellCount.append(1)
            }
            cellOfVertex[v] = id
        }

        func bucket(_ n: SIMD3<Float>) -> Int32 {
            func axis(_ value: Float) -> Int32 { value > 0.5 ? 2 : (value < -0.5 ? 0 : 1) }
            return axis(n.x) * 9 + axis(n.y) * 3 + axis(n.z)
        }

        var vertexID: [SIMD3<Int32>: UInt32] = [:]
        var normalSum: [SIMD3<Float>] = []
        var cellOfOutput: [Int32] = []
        var seenTriangles = Set<SIMD4<Int32>>()
        for t in 0..<triangleCount {
            let v0 = Int(indices[t * 3]), v1 = Int(indices[t * 3 + 1]), v2 = Int(indices[t * 3 + 2])
            let c0 = cellOfVertex[v0], c1 = cellOfVertex[v1], c2 = cellOfVertex[v2]
            guard c0 != c1, c1 != c2, c0 != c2 else { continue }

            // Same three cells, same material, same winding → duplicate after collapse.
            let slot = triangleMaterial[t]
            let sorted = [c0, c1, c2].sorted()
            let rotation = [c0, c1, c2].firstIndex(of: sorted[0]) ?? 0
            let next = [c0, c1, c2][(rotation + 1) % 3]
            let parity: Int32 = next == sorted[1] ? 0 : 1
            let triangleKey = SIMD4<Int32>(sorted[0], sorted[1], sorted[2], slot * 2 + parity)
            guard seenTriangles.insert(triangleKey).inserted else { continue }

            for (v, c) in [(v0, c0), (v1, c1), (v2, c2)] {
                let key = SIMD3<Int32>(c, slot, bucket(normals[v]))
                if let existing = vertexID[key] {
                    normalSum[Int(existing)] += normals[v]
                    result.indices.append(existing)
                } else {
                    let id = UInt32(normalSum.count)
                    vertexID[key] = id
                    normalSum.append(normals[v])
                    cellOfOutput.append(c)
                    result.uvs.append(uvs[v])
                    result.indices.append(id)
                }
            }
            result.triangleMaterial.append(slot)
            result.triangleBoxUV.append(triangleBoxUV[t])
        }

        result.positions = cellOfOutput.map { cellSum[Int($0)] / cellCount[Int($0)] }
        result.normals = normalSum.map { TriangleSoup.safeNormalize($0) }
        return result
    }

    /// Texture-free geometry for far range: one element for every `.matte`
    /// material, one for every `.glossy` material (each with per-vertex colour),
    /// plus one element per `.own` material. UVs are kept only so `.own` atlas
    /// materials (neon) still show the right colour; the shared vertex-colour
    /// materials sample nothing.
    func makeVertexColorGeometry(matte: SCNMaterial, glossy: SCNMaterial,
                                 shading: (SCNMaterial) -> FarShading) -> SCNGeometry? {
        guard triangleCount > 0 else { return nil }
        let classes = materials.map(shading)

        var outPositions: [Float] = []
        var outNormals: [Float] = []
        var outColors: [Float] = []
        var outUVs: [Float] = []
        var remap: [SIMD2<Int32>: UInt32] = [:]
        var elementIndices: [[UInt32]] = [[], []]           // 0 matte, 1 glossy
        var elementMaterials: [SCNMaterial] = [matte, glossy]
        var ownElement: [Int32: Int] = [:]

        for t in 0..<triangleCount {
            let slot = triangleMaterial[t]
            let element: Int
            var color: SIMD3<Float>
            var atlas: PaletteAtlas?
            switch classes[Int(slot)] {
            case .matte(let c):
                element = 0
                color = c
            case .glossy(let c):
                element = 1
                color = c
            case .atlas(let source, let glossy):
                element = glossy ? 1 : 0
                color = SIMD3<Float>(repeating: 1)
                atlas = source
            case .own(let material):
                if let existing = ownElement[slot] {
                    element = existing
                } else {
                    element = elementIndices.count
                    ownElement[slot] = element
                    elementIndices.append([])
                    elementMaterials.append(material)
                }
                color = SIMD3<Float>(repeating: 1)
            }
            for k in 0..<3 {
                let vertex = Int(indices[t * 3 + k])
                let key = SIMD2<Int32>(Int32(vertex), slot)
                if let existing = remap[key] {
                    elementIndices[element].append(existing)
                    continue
                }
                let p = positions[vertex], n = normals[vertex], uv = uvs[vertex]
                if let atlas { color = atlas.linearColor(at: uv) }
                let newIndex = UInt32(outPositions.count / 3)
                outPositions.append(contentsOf: [p.x, p.y, p.z])
                outNormals.append(contentsOf: [n.x, n.y, n.z])
                outColors.append(contentsOf: [color.x, color.y, color.z, 1])
                outUVs.append(contentsOf: [uv.x, uv.y])
                remap[key] = newIndex
                elementIndices[element].append(newIndex)
            }
        }

        var elements: [SCNGeometryElement] = []
        var usedMaterials: [SCNMaterial] = []
        for (index, list) in elementIndices.enumerated() where !list.isEmpty {
            elements.append(SCNGeometryElement(indices: list, primitiveType: .triangles))
            usedMaterials.append(elementMaterials[index])
        }
        guard !elements.isEmpty else { return nil }
        let sources = [
            TriangleSoup.makeSource(outPositions, semantic: .vertex, components: 3),
            TriangleSoup.makeSource(outNormals, semantic: .normal, components: 3),
            TriangleSoup.makeSource(outColors, semantic: .color, components: 4),
            TriangleSoup.makeSource(outUVs, semantic: .texcoord, components: 2)
        ]
        let geometry = SCNGeometry(sources: sources, elements: elements)
        geometry.materials = usedMaterials
        return geometry
    }
}

// MARK: - Matrix helpers

enum Transform3D {
    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
        return m
    }

    static func rotationY(_ angle: Float) -> simd_float4x4 {
        simd_float4x4(simd_quatf(angle: angle, axis: SIMD3<Float>(0, 1, 0)))
    }

    static func scale(_ s: Float) -> simd_float4x4 {
        simd_float4x4(diagonal: SIMD4<Float>(s, s, s, 1))
    }

    /// Scale, then rotate about Y, then move to `position`.
    static func place(position: SIMD3<Float>, yaw: Float, scale s: Float) -> simd_float4x4 {
        translation(position) * rotationY(yaw) * scale(s)
    }
}
