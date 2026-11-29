import Foundation
import Metal
import simd

/// Full-screen colour-grade pass (see `DisplayGrade.metal`): copies a source
/// texture into a same-sized destination through a display-space 3D LUT, with
/// optional light shafts (god rays) from a quarter-resolution pre-pass.
/// Used by the MetalFX backend in place of its final blit; Metal only, so the
/// CI smoke render runs exactly this code on macOS.
///
/// Per frame it creates one or two render encoders (unavoidable) and nothing
/// else: pass descriptors, pipelines, sampler, LUT and the shaft target are
/// built once (the shaft target again only if the output size changes).
final class DisplayGradePass {
    private let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let shaftPipeline: MTLRenderPipelineState?
    private let sampler: MTLSamplerState
    private let lut: MTLTexture
    private let noShafts: MTLTexture
    private var shaftTarget: MTLTexture?
    private let passDescriptor = MTLRenderPassDescriptor()
    private let shaftPassDescriptor = MTLRenderPassDescriptor()

    /// Matches `GdaGradeUniforms` in DisplayGrade.metal.
    private struct GradeUniforms {
        var shaftColor = SIMD4<Float>(0, 0, 0, 0)
        var invSize = SIMD2<Float>(1, 1)
        var pad = SIMD2<Float>(0, 0)
    }

    /// Matches `GdaShaftUniforms` in DisplayGrade.metal.
    private struct ShaftUniforms {
        var sun = SIMD2<Float>(0.5, 0.3)
        var invSize = SIMD2<Float>(1, 1)
        var aspect: Float = 1
        var threshold: Float = 0.62
        var density: Float = 0.85
        var pad: Float = 0
    }

    /// - Parameters:
    ///   - library: must contain `gda_gradeVertex` / `gda_gradeFragment` (and `gda_shaftsFragment` for shafts)
    ///   - outputFormat: the destination's pixel format (sRGB, e.g. the drawable's)
    ///   - table: `ColorGrading.size`³ RGBA8 entries (red fastest)
    init?(device: MTLDevice, library: MTLLibrary, outputFormat: MTLPixelFormat, table: [UInt8]) {
        let n = ColorGrading.size
        guard table.count == n * n * n * 4,
              let vertexFunction = library.makeFunction(name: "gda_gradeVertex"),
              let fragmentFunction = library.makeFunction(name: "gda_gradeFragment") else { return nil }
        self.device = device

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "GDA display grade"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.colorAttachments[0].pixelFormat = outputFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipelineDescriptor) else { return nil }

        if let shaftFunction = library.makeFunction(name: "gda_shaftsFragment") {
            let shaftDescriptor = MTLRenderPipelineDescriptor()
            shaftDescriptor.label = "GDA light shafts"
            shaftDescriptor.vertexFunction = vertexFunction
            shaftDescriptor.fragmentFunction = shaftFunction
            shaftDescriptor.colorAttachments[0].pixelFormat = .r16Float
            shaftPipeline = try? device.makeRenderPipelineState(descriptor: shaftDescriptor)
        } else {
            shaftPipeline = nil
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        samplerDescriptor.rAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }

        let textureDescriptor = MTLTextureDescriptor()
        textureDescriptor.textureType = .type3D
        textureDescriptor.pixelFormat = .rgba8Unorm
        textureDescriptor.width = n
        textureDescriptor.height = n
        textureDescriptor.depth = n
        textureDescriptor.usage = .shaderRead
        guard let lut = device.makeTexture(descriptor: textureDescriptor) else { return nil }
        lut.label = "GDA grade LUT"
        table.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            lut.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                        withBytes: base, bytesPerRow: n * 4, bytesPerImage: n * n * 4)
        }

        let blackDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1,
                                                                       mipmapped: false)
        blackDescriptor.usage = .shaderRead
        guard let black = device.makeTexture(descriptor: blackDescriptor) else { return nil }
        var zero: UInt16 = 0
        black.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 2)

        self.pipeline = pipeline
        self.sampler = sampler
        self.lut = lut
        self.noShafts = black
        passDescriptor.colorAttachments[0].loadAction = .dontCare
        passDescriptor.colorAttachments[0].storeAction = .store
        shaftPassDescriptor.colorAttachments[0].loadAction = .dontCare
        shaftPassDescriptor.colorAttachments[0].storeAction = .store
    }

    /// Encodes source → destination (same size), with light shafts when
    /// `shafts` has any colour. Returns false if nothing was encoded.
    @discardableResult
    func encode(commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture,
                shafts: LightShaftSource.State = LightShaftSource.State()) -> Bool {
        guard source.width == destination.width, source.height == destination.height else { return false }

        var grade = GradeUniforms()
        grade.invSize = SIMD2<Float>(1 / Float(destination.width), 1 / Float(destination.height))
        var shaftTexture = noShafts
        if simd_reduce_max(shafts.color) > 0.002, let shaftPipeline, let target = shaftTarget(for: source) {
            var uniforms = ShaftUniforms()
            uniforms.sun = shafts.sun
            uniforms.invSize = SIMD2<Float>(1 / Float(target.width), 1 / Float(target.height))
            uniforms.aspect = Float(source.width) / Float(max(source.height, 1))
            shaftPassDescriptor.colorAttachments[0].texture = target
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: shaftPassDescriptor) {
                encoder.label = "GDA light shafts"
                encoder.setRenderPipelineState(shaftPipeline)
                encoder.setFragmentTexture(source, index: 0)
                encoder.setFragmentSamplerState(sampler, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaftUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
                shaftTexture = target
                grade.shaftColor = SIMD4<Float>(shafts.color * 0.55, 0)
            }
            shaftPassDescriptor.colorAttachments[0].texture = nil
        }

        passDescriptor.colorAttachments[0].texture = destination
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else { return false }
        encoder.label = "GDA display grade"
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentTexture(lut, index: 1)
        encoder.setFragmentTexture(shaftTexture, index: 2)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentBytes(&grade, length: MemoryLayout<GradeUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        passDescriptor.colorAttachments[0].texture = nil
        return true
    }

    /// Quarter-resolution shaft target (re-made only when the size changes).
    private func shaftTarget(for source: MTLTexture) -> MTLTexture? {
        let width = max(source.width / 4, 1), height = max(source.height / 4, 1)
        if let existing = shaftTarget, existing.width == width, existing.height == height { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        shaftTarget = device.makeTexture(descriptor: descriptor)
        shaftTarget?.label = "GDA light shafts"
        return shaftTarget
    }
}
