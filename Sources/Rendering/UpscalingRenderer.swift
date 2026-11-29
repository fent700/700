import Foundation
import Metal
#if canImport(MetalFX)
import MetalFX
#endif
import MetalKit
import QuartzCore
import SceneKit
import UIKit

#if canImport(MetalFX)

/// Renders the SceneKit scene at a reduced internal resolution and upscales it
/// to the display with MetalFX spatial scaling.
///
/// Per frame (MTKView, 30 FPS, main thread):
/// 1. `SCNRenderer` draws the scene into an offscreen colour target at
///    `renderScale` × native (≈ 2098×965 for 80 % on iPhone 17), with 2× MSAA
///    resolved into the scaler's input (the spatial scaler wants anti-aliased input)
/// 2. `MTLFXSpatialScaler` upscales it to the drawable size (2622×1206)
/// 3. the result is drawn into the drawable through `DisplayGradePass` (the
///    filmic display grade, ColorGrading) and presented; a plain blit if the
///    grade pass couldn't be built
///
/// SceneKit runs its scene update, physics and `SCNSceneRendererDelegate`
/// callbacks inside `render(atTime:...)`, so the game loop works unchanged.
///
/// Health checks for the first few seconds: a handful of pixels are read back
/// to make sure SceneKit actually drew (not just our sentinel clear colour),
/// and the game loop's physics heartbeat must advance. If either fails,
/// `onFailure` fires and the view controller falls back to a scaled SCNView.
@MainActor
final class MetalFXRenderBackend: NSObject, MTKViewDelegate {
    let view: MTKView
    let renderer: SCNRenderer
    private(set) var renderScale: Float

    /// Called once if the backend can't produce frames; switch to another backend.
    var onFailure: ((String) -> Void)?
    /// Called with a human-readable description whenever the resolution changes.
    var onStatusChange: ((String) -> Void)?
    /// Returns a counter the game loop increments after every physics step.
    var physicsHeartbeat: (() -> Int)?

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let msaaSamples: Int

    private var scaler: MTLFXSpatialScaler?
    private var gradePass: DisplayGradePass?
    private var msaaTexture: MTLTexture?
    private var colorTexture: MTLTexture?
    private var depthTexture: MTLTexture?
    private var outputTexture: MTLTexture?
    private var inputSize = (width: 0, height: 0)
    private var outputSize = (width: 0, height: 0)
    private let passDescriptor = MTLRenderPassDescriptor()

    private static let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
    /// Clear colour SceneKit always paints over (scene background / sky dome).
    /// Still seeing it in the read-back means SceneKit didn't draw.
    private static let sentinel = MTLClearColor(red: 1, green: 0, blue: 1, alpha: 1)

    // Health check state.
    private let probe = FrameProbe()
    private var frameIndex = 0
    private var heartbeatAtStart: Int?
    private var failed = false

    /// nil if MetalFX spatial scaling isn't available on this device (or the simulator).
    init?(renderScale: Float, antialiasing: SCNAntialiasingMode) {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(device),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.renderScale = min(max(renderScale, 0.5), 1)
        switch antialiasing {
        case .multisampling4X: msaaSamples = device.supportsTextureSampleCount(4) ? 4 : 1
        case .multisampling2X: msaaSamples = device.supportsTextureSampleCount(2) ? 2 : 1
        default: msaaSamples = 1
        }

        let sceneRenderer = SCNRenderer(device: device, options: nil)
        sceneRenderer.isPlaying = true
        sceneRenderer.autoenablesDefaultLighting = false
        renderer = sceneRenderer

        let mtkView = MTKView(frame: .zero, device: device)
        mtkView.colorPixelFormat = MetalFXRenderBackend.colorFormat
        mtkView.depthStencilPixelFormat = .invalid
        mtkView.framebufferOnly = false             // the upscaled image is blitted into the drawable
        mtkView.preferredFramesPerSecond = GameConfig.targetFramesPerSecond
        mtkView.enableSetNeedsDisplay = false
        mtkView.isPaused = false
        mtkView.autoResizeDrawable = true
        mtkView.backgroundColor = .black
        view = mtkView
        super.init()

        // Refuse up front if a scaler can't be created at all.
        guard makeScaler(input: (64, 64), output: (128, 128)) != nil else { return nil }
        if let library = device.makeDefaultLibrary() {
            gradePass = DisplayGradePass(device: device, library: library, outputFormat: MetalFXRenderBackend.colorFormat,
                                         table: ColorGrading.filmic())
        }
        view.delegate = self
    }

    var statusText: String {
        guard outputSize.width > 0 else { return "MetalFX \(Int(renderScale * 100))%" }
        return "MetalFX \(Int((renderScale * 100).rounded()))% \(inputSize.width)×\(inputSize.height)"
            + " → \(outputSize.width)×\(outputSize.height)"
    }

    /// Changes the internal resolution (thermal budget); targets rebuild on the next frame.
    func setRenderScale(_ scale: Float) {
        let clamped = min(max(scale, 0.5), 1)
        guard abs(clamped - renderScale) > 0.001 else { return }
        renderScale = clamped
        outputSize = (0, 0)
        rebuildTargets(for: view.drawableSize)
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        rebuildTargets(for: size)
    }

    func draw(in view: MTKView) {
        guard !failed else { return }
        if outputSize.width == 0 { rebuildTargets(for: view.drawableSize) }
        guard renderer.scene != nil,
              let scaler, let colorTexture, let outputTexture,
              let commandBuffer = queue.makeCommandBuffer() else { return }
        commandBuffer.label = "GDA frame"

        // 1. SceneKit at internal resolution.
        let viewport = CGRect(x: 0, y: 0, width: inputSize.width, height: inputSize.height)
        renderer.render(atTime: CACurrentMediaTime(), viewport: viewport, commandBuffer: commandBuffer,
                        passDescriptor: passDescriptor)

        // 2. MetalFX spatial upscale.
        scaler.colorTexture = colorTexture
        scaler.outputTexture = outputTexture
        scaler.inputContentWidth = inputSize.width
        scaler.inputContentHeight = inputSize.height
        scaler.encode(commandBuffer: commandBuffer)

        // 3. Into the drawable (fetched as late as possible), graded on the way.
        guard let drawable = view.currentDrawable,
              drawable.texture.width == outputTexture.width,
              drawable.texture.height == outputTexture.height else {
            commandBuffer.commit()
            return
        }
        let graded = gradePass?.encode(commandBuffer: commandBuffer, source: outputTexture,
                                       destination: drawable.texture,
                                       shafts: LightShaftSource.shared.get()) ?? false
        var probing = false
        if !graded || probeDue, let blit = commandBuffer.makeBlitCommandEncoder() {
            if !graded {
                blit.copy(from: outputTexture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: outputTexture.width, height: outputTexture.height, depth: 1),
                          to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            }
            probing = scheduleProbe(from: colorTexture, with: blit)
            blit.endEncoding()
        }

        if probing {
            let probe = self.probe
            commandBuffer.addCompletedHandler { _ in probe.evaluate() }
        }
        // GPU time for the governor (scene + upscale + grade).
        commandBuffer.addCompletedHandler { buffer in
            let gpu = buffer.gpuEndTime - buffer.gpuStartTime
            if gpu > 0 { GPUTiming.shared.add(milliseconds: gpu * 1000) }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()

        frameIndex += 1
        checkHealth()
    }

    // MARK: - Targets

    private func rebuildTargets(for size: CGSize) {
        let outWidth = Int(size.width), outHeight = Int(size.height)
        guard outWidth > 0, outHeight > 0 else { return }
        guard outWidth != outputSize.width || outHeight != outputSize.height else { return }

        // Even input sizes keep the scaler's ratio exact on both axes.
        let inWidth = max(Int(Float(outWidth) * renderScale) & ~1, 2)
        let inHeight = max(Int(Float(outHeight) * renderScale) & ~1, 2)
        guard let newScaler = makeScaler(input: (inWidth, inHeight), output: (outWidth, outHeight)) else {
            fail("MetalFX couldn't create a \(inWidth)×\(inHeight) → \(outWidth)×\(outHeight) scaler")
            return
        }

        let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalFXRenderBackend.colorFormat,
                                                             width: inWidth, height: inHeight, mipmapped: false)
        color.usage = newScaler.colorTextureUsage.union([.renderTarget, .shaderRead])
        color.storageMode = .private

        let output = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalFXRenderBackend.colorFormat,
                                                              width: outWidth, height: outHeight, mipmapped: false)
        output.usage = newScaler.outputTextureUsage.union([.shaderRead])
        output.storageMode = .private

        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                             width: inWidth, height: inHeight, mipmapped: false)
        depth.usage = .renderTarget
        depth.storageMode = .private
        if msaaSamples > 1 {
            depth.textureType = .type2DMultisample
            depth.sampleCount = msaaSamples
        }

        var msaa: MTLTexture?
        if msaaSamples > 1 {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalFXRenderBackend.colorFormat,
                                                                      width: inWidth, height: inHeight,
                                                                      mipmapped: false)
            descriptor.textureType = .type2DMultisample
            descriptor.sampleCount = msaaSamples
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            msaa = device.makeTexture(descriptor: descriptor)
        }

        guard let colorTexture = device.makeTexture(descriptor: color),
              let outputTexture = device.makeTexture(descriptor: output),
              let depthTexture = device.makeTexture(descriptor: depth),
              msaaSamples == 1 || msaa != nil else {
            fail("Couldn't allocate MetalFX render targets")
            return
        }
        colorTexture.label = "GDA scene (internal)"
        outputTexture.label = "GDA upscaled"
        depthTexture.label = "GDA depth"

        let attachment = passDescriptor.colorAttachments[0]!
        if let msaa {
            msaa.label = "GDA scene MSAA"
            attachment.texture = msaa
            attachment.resolveTexture = colorTexture
            attachment.storeAction = .multisampleResolve
        } else {
            attachment.texture = colorTexture
            attachment.resolveTexture = nil
            attachment.storeAction = .store
        }
        attachment.loadAction = .clear
        attachment.clearColor = MetalFXRenderBackend.sentinel
        passDescriptor.depthAttachment.texture = depthTexture
        passDescriptor.depthAttachment.loadAction = .clear
        passDescriptor.depthAttachment.clearDepth = 1.0
        passDescriptor.depthAttachment.storeAction = .dontCare

        scaler = newScaler
        msaaTexture = msaa
        self.colorTexture = colorTexture
        self.outputTexture = outputTexture
        self.depthTexture = depthTexture
        inputSize = (inWidth, inHeight)
        outputSize = (outWidth, outHeight)
        onStatusChange?(statusText)
    }

    private func makeScaler(input: (Int, Int), output: (Int, Int)) -> MTLFXSpatialScaler? {
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = input.0
        descriptor.inputHeight = input.1
        descriptor.outputWidth = output.0
        descriptor.outputHeight = output.1
        descriptor.colorTextureFormat = MetalFXRenderBackend.colorFormat
        descriptor.outputTextureFormat = MetalFXRenderBackend.colorFormat
        descriptor.colorProcessingMode = .perceptual
        return descriptor.makeSpatialScaler(device: device)
    }

    // MARK: - Health checks

    /// True on the few early frames that read back pixels for the health check.
    private var probeDue: Bool {
        frameIndex >= 15 && frameIndex <= 150 && frameIndex % 15 == 0
    }

    /// Copies five pixels of the scene image into the probe buffer on a few
    /// early frames. Returns true if a copy was encoded.
    private func scheduleProbe(from texture: MTLTexture, with blit: MTLBlitCommandEncoder) -> Bool {
        guard probeDue, let buffer = probe.buffer(device: device) else { return false }
        let points = [(0.5, 0.5), (0.25, 0.3), (0.75, 0.3), (0.3, 0.75), (0.7, 0.75)]
        for (index, point) in points.enumerated() {
            let x = min(Int(Double(texture.width) * point.0), texture.width - 1)
            let y = min(Int(Double(texture.height) * point.1), texture.height - 1)
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: x, y: y, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: buffer, destinationOffset: index * 4, destinationBytesPerRow: 4,
                      destinationBytesPerImage: 4)
        }
        return true
    }

    private func checkHealth() {
        if frameIndex == 30 { heartbeatAtStart = physicsHeartbeat?() }
        if frameIndex == 165 {
            if probe.blankFrames >= probe.evaluatedFrames, probe.evaluatedFrames >= 3 {
                fail("SceneKit produced no visible pixels through MetalFX")
            } else if let start = heartbeatAtStart, let now = physicsHeartbeat?(), now == start {
                fail("SceneKit didn't advance physics through SCNRenderer")
            }
        }
    }

    private func fail(_ reason: String) {
        guard !failed else { return }
        failed = true
        view.isPaused = true
        view.delegate = nil
        #if DEBUG
        print("[MetalFX] \(reason); falling back.")
        #endif
        onFailure?(reason)
    }
}

/// Read-back buffer for the black-frame check. Written by the GPU completion
/// handler (any thread), read on the main thread.
private final class FrameProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: MTLBuffer?
    private var evaluated = 0
    private var blank = 0

    var evaluatedFrames: Int { lock.withLock { evaluated } }
    var blankFrames: Int { lock.withLock { blank } }

    func buffer(device: MTLDevice) -> MTLBuffer? {
        lock.withLock {
            if storage == nil { storage = device.makeBuffer(length: 64, options: .storageModeShared) }
            return storage
        }
    }

    /// A frame counts as blank if every probed pixel is the sentinel clear
    /// colour (magenta) or pure black.
    func evaluate() {
        lock.withLock {
            guard let storage else { return }
            let bytes = storage.contents().bindMemory(to: UInt8.self, capacity: 20)
            var allBlank = true
            for pixel in 0..<5 {
                let b = bytes[pixel * 4], g = bytes[pixel * 4 + 1], r = bytes[pixel * 4 + 2]
                let isSentinel = r == 255 && g == 0 && b == 255
                let isBlack = r == 0 && g == 0 && b == 0
                if !isSentinel && !isBlack { allBlank = false }
            }
            evaluated += 1
            if allBlank { blank += 1 }
        }
    }
}

#else

/// The iOS Simulator SDK has no MetalFX: this stub's init always fails, so the
/// game uses its scaled `SCNView` path there (same API as the real backend).
final class MetalFXRenderBackend: NSObject {
    let view = MTKView()
    let renderer = SCNRenderer(device: nil, options: nil)
    private(set) var renderScale: Float = 1
    var onFailure: ((String) -> Void)?
    var onStatusChange: ((String) -> Void)?
    var physicsHeartbeat: (() -> Int)?
    var statusText: String { "MetalFX unavailable" }

    init?(renderScale: Float, antialiasing: SCNAntialiasingMode) {
        return nil
    }

    func setRenderScale(_ scale: Float) {}
}

#endif
