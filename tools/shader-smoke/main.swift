// Shader smoke render (CI, macOS).
//
// SceneKit compiles shader modifiers at runtime, so a clean Xcode build doesn't
// prove they work. This tool builds a small test scene with the game's real
// shader sources (wet asphalt, car glass), PBR car paint / chrome and the
// procedural sky program, renders it offscreen with SceneKit on the runner's
// Metal device, then runs the frames through the game's final display-grade
// pass (DisplayGradePass + ColorGrading) and writes PNGs. SceneKit reports
// shader compile failures on stderr, which the workflow greps for.
//
// Usage: shader-smoke <output dir> <shaders.metallib (SkyDome + DisplayGrade)>
// Compiled together with: AsphaltSurfaceShader.swift, VehicleShaders.swift,
// ColorGrading.swift, DisplayGradePass.swift, TimeOfDay.swift.

import AppKit
import Foundation
import Metal
import SceneKit
import simd

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    print("usage: shader-smoke <output dir> <shaders.metallib>")
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
let metallibURL = URL(fileURLWithPath: arguments[2])
try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

guard let device = MTLCreateSystemDefaultDevice() else {
    print("SKIP: no Metal device on this runner")
    exit(0)
}
print("Metal device: \(device.name)")

// MARK: - Environment image (sky gradient + skyline band), like the game's IBL

func environmentImage(width: Int, height: Int, toSun: SIMD3<Float>) -> CGImage? {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    let zenith = SIMD3<Float>(0.16, 0.26, 0.55), horizon = SIMD3<Float>(1.0, 0.72, 0.5)
    let ground = SIMD3<Float>(0.4, 0.3, 0.28), sun = SIMD3<Float>(1.0, 0.8, 0.58)
    for y in 0..<height {
        let latitude = (0.5 - (Float(y) + 0.5) / Float(height)) * Float.pi
        let up = sin(latitude)
        for x in 0..<width {
            let longitude = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * Float.pi
            let dir = SIMD3<Float>(cos(latitude) * sin(longitude), up, -cos(latitude) * cos(longitude))
            var c = simd_mix(zenith, horizon, SIMD3<Float>(repeating: pow(1 - max(up, 0), 3.2)))
            if up < 0 { c = simd_mix(horizon, ground, SIMD3<Float>(repeating: min(-up * 5, 1))) }
            let skyline = 2 + 6 * abs(sin(Float(x) * 0.37) * cos(Float(x) * 0.11))
            if latitude * 180 / Float.pi > -3 && latitude * 180 / Float.pi < skyline { c = SIMD3<Float>(0.12, 0.1, 0.12) }
            c += sun * pow(max(simd_dot(dir, toSun), 0), 24) * 0.8
            let i = (y * width + x) * 4
            pixels[i] = UInt8(min(c.x, 1) * 255)
            pixels[i + 1] = UInt8(min(c.y, 1) * 255)
            pixels[i + 2] = UInt8(min(c.z, 1) * 255)
        }
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

// MARK: - Scene

func pbr(_ color: NSColor, roughness: Float, metalness: Float) -> SCNMaterial {
    let material = SCNMaterial()
    material.lightingModel = .physicallyBased
    material.diffuse.contents = color
    material.roughness.contents = NSNumber(value: roughness)
    material.metalness.contents = NSNumber(value: metalness)
    return material
}

let timeOfDay = TimeOfDay(startHour: 18.4, dayLengthMinutes: 48, cycles: false)
let toSun = timeOfDay.state().toSun

let library: MTLLibrary? = {
    do {
        return try device.makeLibrary(URL: metallibURL)
    } catch {
        print("ERROR: couldn't load \(metallibURL.path): \(error)")
        return nil
    }
}()

func makeScene(lookTowardSun: Bool) -> (SCNScene, SCNNode) {
    let scene = SCNScene()
    if let environment = environmentImage(width: 512, height: 256, toSun: toSun) {
        scene.lightingEnvironment.contents = environment
        scene.lightingEnvironment.intensity = 1.1
        scene.background.contents = environment
    }

    let sun = SCNNode()
    sun.light = SCNLight()
    sun.light?.type = .directional
    sun.light?.intensity = 1500
    sun.light?.color = NSColor(red: 1, green: 0.8, blue: 0.58, alpha: 1)
    sun.light?.castsShadow = true
    sun.simdLook(at: -toSun, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
    scene.rootNode.addChildNode(sun)
    let ambient = SCNNode()
    ambient.light = SCNLight()
    ambient.light?.type = .ambient
    ambient.light?.intensity = 150
    scene.rootNode.addChildNode(ambient)

    // Wet asphalt.
    let ground = SCNNode(geometry: SCNPlane(width: 80, height: 80))
    ground.simdEulerAngles = SIMD3<Float>(-Float.pi / 2, 0, 0)
    let asphalt = pbr(NSColor(white: 0.22, alpha: 1), roughness: 0.75, metalness: 0)
    AsphaltSurfaceShader.apply(to: asphalt, wetness: 0.9)
    AsphaltSurfaceShader.setLight(towardLight: toSun, color: SIMD3<Float>(1.0, 0.8, 0.58) * 1.95)
    ground.geometry?.firstMaterial = asphalt
    scene.rootNode.addChildNode(ground)

    // Clear-coated paint, chrome, and tinted glass in front of a bright panel.
    let paint = pbr(NSColor(red: 0.6, green: 0.04, blue: 0.06, alpha: 1), roughness: 0.38, metalness: 0.45)
    paint.clearCoat.contents = NSNumber(value: 1.0)
    paint.clearCoatRoughness.contents = NSNumber(value: 0.04)
    let paintNode = SCNNode(geometry: SCNSphere(radius: 1.1))
    paintNode.geometry?.firstMaterial = paint
    paintNode.simdPosition = SIMD3<Float>(-2.6, 1.1, -1)
    scene.rootNode.addChildNode(paintNode)

    let chromeNode = SCNNode(geometry: SCNSphere(radius: 0.8))
    chromeNode.geometry?.firstMaterial = pbr(NSColor(white: 0.86, alpha: 1), roughness: 0.12, metalness: 1)
    chromeNode.simdPosition = SIMD3<Float>(0, 0.8, -3)
    scene.rootNode.addChildNode(chromeNode)

    let panel = SCNNode(geometry: SCNBox(width: 2, height: 1.4, length: 0.1, chamferRadius: 0))
    panel.geometry?.firstMaterial = pbr(NSColor(red: 1, green: 0.85, blue: 0.2, alpha: 1), roughness: 0.6, metalness: 0)
    panel.simdPosition = SIMD3<Float>(2.6, 1.2, -1.6)
    scene.rootNode.addChildNode(panel)
    let glass = pbr(NSColor(red: 0.05, green: 0.065, blue: 0.075, alpha: 1), roughness: 0.03, metalness: 0)
    VehicleShaders.makeGlass(glass, opacity: 0.42)
    let glassNode = SCNNode(geometry: SCNBox(width: 2.4, height: 1.6, length: 0.05, chamferRadius: 0))
    glassNode.geometry?.firstMaterial = glass
    glassNode.simdPosition = SIMD3<Float>(2.2, 1.2, -0.6)
    glassNode.simdEulerAngles = SIMD3<Float>(0, 0.6, 0)
    scene.rootNode.addChildNode(glassNode)

    // Procedural sky dome (the game's SCNProgram).
    if let library {
        let program = SCNProgram()
        program.library = library
        program.vertexFunctionName = "gda_skyVertex"
        program.fragmentFunctionName = "gda_skyFragment"
        program.handleBinding(ofBufferNamed: "sky", frequency: .perFrame) { stream, _, _, _ in
            var uniforms = timeOfDay.skyUniforms()
            stream.writeBytes(&uniforms, count: MemoryLayout<SkyUniforms>.stride)
        }
        let material = SCNMaterial()
        material.program = program
        material.cullMode = .front
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        let sphere = SCNSphere(radius: 1)
        sphere.segmentCount = 48
        sphere.firstMaterial = material
        let dome = SCNNode(geometry: sphere)
        dome.renderingOrder = -1000
        dome.simdScale = SIMD3<Float>(repeating: 400)
        scene.rootNode.addChildNode(dome)
    }

    let camera = SCNCamera()
    camera.wantsHDR = true
    camera.wantsExposureAdaptation = false
    camera.exposureOffset = -0.15
    camera.bloomIntensity = 0.42
    camera.bloomThreshold = 1.0
    camera.bloomBlurRadius = 12
    camera.zFar = 900
    camera.fieldOfView = 62
    let cameraNode = SCNNode()
    cameraNode.camera = camera
    let eye = SIMD3<Float>(0, 1.6, 9)
    cameraNode.simdPosition = eye
    let flatSun = simd_normalize(SIMD3<Float>(toSun.x, 0, toSun.z))
    let target = lookTowardSun ? eye + flatSun * 20 + SIMD3<Float>(0, -1.5, 0) : SIMD3<Float>(0, 0.9, -1)
    cameraNode.simdLook(at: target, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
    scene.rootNode.addChildNode(cameraNode)
    return (scene, cameraNode)
}

// MARK: - Render

let renderer = SCNRenderer(device: device, options: nil)
let size = CGSize(width: 960, height: 540)

func render(lookTowardSun: Bool, antialiasing: SCNAntialiasingMode = .multisampling4X) -> CGImage? {
    let (scene, cameraNode) = makeScene(lookTowardSun: lookTowardSun)
    renderer.scene = scene
    renderer.pointOfView = cameraNode
    // A few frames so the environment is prefiltered and shaders are compiled.
    var image: NSImage?
    for frame in 0..<4 {
        image = renderer.snapshot(atTime: TimeInterval(frame) / 30, with: size, antialiasingMode: antialiasing)
    }
    return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
}

func write(_ image: CGImage?, _ name: String) {
    guard let image else {
        print("ERROR: no image for \(name)")
        return
    }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try? data.write(to: outputDirectory.appendingPathComponent(name))
    print("wrote \(name) \(image.width)x\(image.height)")
}

func rgba(_ image: CGImage) -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    pixels.withUnsafeMutableBytes { raw in
        guard let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return pixels
}

// MARK: - Display grade (the MetalFX backend's final pass)

func grade(_ image: CGImage?, table: [UInt8], shafts: LightShaftSource.State = LightShaftSource.State()) -> CGImage? {
    guard let image, let library,
          let pass = DisplayGradePass(device: device, library: library, outputFormat: .rgba8Unorm_srgb, table: table)
    else {
        print("ERROR: couldn't build DisplayGradePass")
        return nil
    }
    let width = image.width, height = image.height
    let source = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: width,
                                                          height: height, mipmapped: false)
    source.usage = .shaderRead
    let destination = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: width,
                                                               height: height, mipmapped: false)
    destination.usage = .renderTarget
    destination.storageMode = .shared   // Apple-silicon runner: CPU-readable without a sync blit
    guard let sourceTexture = device.makeTexture(descriptor: source),
          let destinationTexture = device.makeTexture(descriptor: destination),
          let queue = device.makeCommandQueue(),
          let commandBuffer = queue.makeCommandBuffer() else { return nil }
    let input = rgba(image)
    input.withUnsafeBytes { raw in
        sourceTexture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                              withBytes: raw.baseAddress!, bytesPerRow: width * 4)
    }
    guard pass.encode(commandBuffer: commandBuffer, source: sourceTexture, destination: destinationTexture,
                      shafts: shafts) else {
        print("ERROR: DisplayGradePass encoded nothing")
        return nil
    }
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    if let error = commandBuffer.error { print("ERROR: grade pass failed: \(error)") }

    var output = [UInt8](repeating: 0, count: width * height * 4)
    output.withUnsafeMutableBytes { raw in
        destinationTexture.getBytes(raw.baseAddress!, bytesPerRow: width * 4,
                                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
    guard let provider = CGDataProvider(data: Data(output) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

/// Mean absolute difference, plus the signed difference split by brightness,
/// so a failure says where (crushed shadows, clipped highlights, a tint).
func compare(_ label: String, _ reference: CGImage?, _ candidate: CGImage?) -> Double {
    guard let reference, let candidate else {
        print("ERROR: no image for \(label)")
        return .infinity
    }
    let a = rgba(reference), b = rgba(candidate)
    var total = 0.0
    var binSum = [SIMD3<Double>](repeating: .zero, count: 8)
    var binCount = [Int](repeating: 0, count: 8)
    for i in stride(from: 0, to: min(a.count, b.count), by: 4) {
        let d = SIMD3<Double>(Double(Int(b[i]) - Int(a[i])), Double(Int(b[i + 1]) - Int(a[i + 1])),
                              Double(Int(b[i + 2]) - Int(a[i + 2])))
        total += abs(d.x) + abs(d.y) + abs(d.z)
        let luma = (Int(a[i]) * 54 + Int(a[i + 1]) * 183 + Int(a[i + 2]) * 19) >> 8
        let bin = min(luma / 32, 7)
        binSum[bin] += d
        binCount[bin] += 1
    }
    let mean = total / Double(a.count / 4 * 3)
    var line = String(format: "%@: mean abs %.2f | signed RGB by brightness:", label as NSString, mean)
    for k in 0..<8 where binCount[k] > 200 {
        let m = binSum[k] / Double(binCount[k])
        line += String(format: " [%d] %+.1f/%+.1f/%+.1f", k * 32, m.x, m.y, m.z)
    }
    print(line)
    return mean
}

let plain = render(lookTowardSun: false)
let towardSun = render(lookTowardSun: true)

// Wet-road screen-space reflections: the SCNTechnique the game puts on its renderer
// (functions from default.metallib next to this binary). The camera reaches the
// shader as technique values; check which binding SceneKit honours.
func renderSSR(_ technique: SCNTechnique, binding: WetReflections.Binding) -> CGImage? {
    let (scene, cameraNode) = makeScene(lookTowardSun: false)
    renderer.scene = scene
    renderer.pointOfView = cameraNode
    renderer.technique = technique
    var image: NSImage?
    for frame in 0..<4 {
        WetReflections.update(technique, camera: cameraNode, viewport: size, binding: binding)
        image = renderer.snapshot(atTime: TimeInterval(frame) / 30, with: size, antialiasingMode: .multisampling4X)
    }
    renderer.technique = nil
    return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
}
var workingBinding: WetReflections.Binding?
for binding in WetReflections.Binding.allCases {
    guard let debugTechnique = WetReflections.makeTechnique(debug: true, binding: binding) else {
        print("WARNING: SceneKit rejected the SSR debug technique (\(binding.rawValue))")
        continue
    }
    print("SSR binding \(binding.rawValue) starts at \(Date().timeIntervalSince1970)")
    let image = renderSSR(debugTechnique, binding: binding)
    write(image, "smoke-ssr-debug-\(binding.rawValue).png")
    if let image {
        let px = rgba(image)
        var top = SIMD3<Double>(repeating: 0), ground = SIMD2<Double>(repeating: 0), count = 0, groundCount = 0
        for y in 0..<image.height {
            for x in stride(from: 0, to: image.width, by: 4) {
                let i = (y * image.width + x) * 4
                if y < image.height / 4 - 4 {
                    top += SIMD3<Double>(Double(px[i]), Double(px[i + 1]), Double(px[i + 2])); count += 1
                } else if y > image.height * 3 / 4 {
                    ground += SIMD2<Double>(Double(px[i + 1]), Double(px[i + 2])); groundCount += 1
                }
            }
        }
        top /= Double(max(count, 1)); ground /= Double(max(groundCount, 1))
        print(String(format: "SSR binding %@: camera values RGB %.0f/%.0f/%.0f, near-ground mask finite %.0f infinite %.0f",
                     binding.rawValue, top.x, top.y, top.z, ground.x, ground.y))
        if workingBinding == nil && top.x > 20 { workingBinding = binding }
    }
}
if let binding = workingBinding {
    print("SSR binding that works: \(binding.rawValue)\(binding == WetReflections.binding ? "" : " (the game uses \(WetReflections.binding.rawValue)!)")")
    if binding != WetReflections.binding { print("ERROR: WetReflections.binding must be .\(binding.rawValue)") }
    if let technique = WetReflections.makeTechnique(binding: binding) {
        let reflected = renderSSR(technique, binding: binding)
        write(reflected, "smoke-ssr.png")
        let change = compare("SSR vs none", plain, reflected)
        if change < 0.05 { print("WARNING: the SSR technique changed nothing") }
        if change > 25 { print("ERROR: the SSR technique wrecked the frame (mean \(change) / 255)") }
    }
} else {
    print("ERROR: no technique binding delivered the camera to the SSR shader")
}

let filmic = ColorGrading.filmic()
let graded = grade(plain, table: filmic)
write(plain, "smoke-no-grade.png")
write(graded, "smoke-filmic.png")
write(grade(towardSun, table: filmic), "smoke-wet-road-toward-sun.png")
// Light shafts with the sun near the top of the toward-sun view.
var shaftState = LightShaftSource.State()
shaftState.sun = SIMD2<Float>(0.5, 0.42)
shaftState.color = SIMD3<Float>(1.0, 0.78, 0.5)
write(grade(towardSun, table: filmic, shafts: shaftState), "smoke-light-shafts.png")

// The identity table through the grade pass must reproduce the frame: proves the
// LUT layout, texel-centre sampling and the sRGB decode/encode round trip.
let identityMean = compare("identity grade vs ungraded", plain, grade(plain, table: ColorGrading.identity()))
_ = compare("filmic grade vs ungraded", plain, graded)
if identityMean > 1.5 { print("ERROR: identity grade changes the image (mean \(identityMean) / 255)") }
print("smoke render done")
