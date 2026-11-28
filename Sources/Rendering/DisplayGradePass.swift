import Foundation
import Metal

/// Full-screen colour-grade pass (see `DisplayGrade.metal`): copies a source
/// texture into a same-sized destination through a display-space 3D LUT.
/// Used by the MetalFX backend in place of its final blit; Metal only, so the
/// CI smoke render runs exactly this code on macOS.
///
/// Per frame it creates one render encoder (unavoidable) and nothing else:
/// the pass descriptor, pipeline, sampler and LUT texture are built once.
final class DisplayGradePass {
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private let lut: MTLTexture
    private let passDescriptor = MTLRenderPassDescriptor()

    /// - Parameters:
    ///   - library: must contain `gda_gradeVertex` / `gda_gradeFragment`
    ///   - outputFormat: the destination's pixel format (sRGB, e.g. the drawable's)
    ///   - table: `ColorGrading.size`³ RGBA8 entries (red fastest)
    init?(device: MTLDevice, library: MTLLibrary, outputFormat: MTLPixelFormat, table: [UInt8]) {
        let n = ColorGrading.size
        guard table.count == n * n * n * 4,
              let vertexFunction = library.makeFunction(name: "gda_gradeVertex"),
              let fragmentFunction = library.makeFunction(name: "gda_gradeFragment") else { return nil }

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "GDA display grade"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.colorAttachments[0].pixelFormat = outputFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipelineDescriptor) else { return nil }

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

        self.pipeline = pipeline
        self.sampler = sampler
        self.lut = lut
        passDescriptor.colorAttachments[0].loadAction = .dontCare
        passDescriptor.colorAttachments[0].storeAction = .store
    }

    /// Encodes source → destination (same size). Returns false if nothing was encoded.
    @discardableResult
    func encode(commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture) -> Bool {
        guard source.width == destination.width, source.height == destination.height else { return false }
        passDescriptor.colorAttachments[0].texture = destination
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else { return false }
        encoder.label = "GDA display grade"
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentTexture(lut, index: 1)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        passDescriptor.colorAttachments[0].texture = nil
        return true
    }
}
