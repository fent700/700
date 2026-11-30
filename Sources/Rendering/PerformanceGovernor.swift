import Foundation
import os
import QuartzCore
import UIKit

/// GPU time per frame, measured on the MetalFX path from each frame's command
/// buffer (`gpuEndTime − gpuStartTime`: scene, upscale and grade). Written from
/// Metal's completion threads, read once a second by the governor.
final class GPUTiming: @unchecked Sendable {
    static let shared = GPUTiming()

    private let lock = NSLock()
    private var samples: [Double] = []
    private var lastAverage: Double = 0

    init() { samples.reserveCapacity(256) }

    func add(milliseconds: Double) {
        guard milliseconds > 0, milliseconds < 500 else { return }
        lock.withLock {
            if samples.count < 256 { samples.append(milliseconds) }
        }
    }

    /// Average, median and worst GPU ms since the last call, or nil with no
    /// samples (the SCNView paths and the simulator don't measure). The governor
    /// decides on the median: a shader compile or a car being built is one or
    /// two long frames, not a GPU that can't keep up.
    func drain() -> (average: Double, median: Double, peak: Double)? {
        lock.withLock {
            guard !samples.isEmpty else { return nil }
            samples.sort()
            let average = samples.reduce(0, +) / Double(samples.count)
            let result = (average, samples[samples.count / 2], samples[samples.count - 1])
            lastAverage = average
            samples.removeAll(keepingCapacity: true)
            return result
        }
    }

    /// Last drained average (ms) for the debug readout; 0 when not measured.
    var displayMilliseconds: Double { lock.withLock { lastAverage } }
}

/// Keeps the iPhone 17 at a steady 30 FPS at the best quality it can hold,
/// trading detail for headroom before the OS throttles us.
///
/// Inputs, sampled about once a second on the render thread:
/// - `ProcessInfo.thermalState` (plus its change notification for an immediate re-check)
/// - Low Power Mode
/// - memory: what the OS will still let us allocate (`os_proc_available_memory`)
///   and system memory warnings. The game may use well over 1 GB when that buys
///   quality; it only sheds detail when the headroom gets genuinely short.
/// - GPU time per frame (MetalFX path) and the measured frame rate
///
/// Output: one of four tiers. The game starts at `full`; it climbs to `high`
/// after 20 s of GPU headroom. Heat, Low Power Mode and memory step it down at
/// once. Load (frame rate, GPU time) is judged on the *median* frame of each
/// second, so hitches (a cruiser arriving, a shader compiling) don't count:
/// only 5 s of genuinely slow frames (or 4 s of a GPU over budget) drop one
/// tier, at most one step per 12 s, and load alone never goes below `reduced`
/// (`minimal` is for heat and memory emergencies). It climbs back after 20 s
/// of headroom; that wait doubles (to 2 min at most) only if it keeps
/// bouncing between two tiers, and resets after 5 calm minutes.
///
/// Tier changes are cheap: `full`, `reduced` and `high` share the reflection
/// map size and shadow sample count, and ambient occlusion stays on (dimmer)
/// in `reduced`, because changing those recompiles shaders or re-filters the
/// sky, and the hitch from switching used to cause the next drop.
///
/// | tier    | trigger                              | shadows             | traffic | peds | render | LOD   | AO | reflections |
/// |---------|--------------------------------------|---------------------|---------|------|--------|-------|----|-------------|
/// | high    | GPU < 22 ms, ≥ 1.2 GB headroom       | 110 m, 4096², 8 smp | 14      | 26   | 92 %   | ×1.3  | on | on          |
/// | full    | default                              | 80 m, 2048², 8 smp  | 12      | 20   | 80 %   | ×1.0  | on | on          |
/// | reduced | serious, Low Power, < 700 MB left    | 45 m, 2048², 8 smp  | 8       | 12   | 72 %   | ×0.8  | –  | on          |
/// | minimal | critical, < 350 MB left              | 25 m, 1024², 4 smp  | 8       | 6    | 67 %   | ×0.65 | –  | –           |
final class PerformanceGovernor: @unchecked Sendable {
    enum Tier: Int, Comparable {
        case high, full, reduced, minimal

        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .high: return "high"
            case .full: return "full"
            case .reduced: return "reduced"
            case .minimal: return "minimal"
            }
        }
    }

    struct Budget: Equatable {
        var tier: Tier
        var shadowDistance: Float
        var shadowSamples: Int
        /// Side of the sun's shadow map (each cascade).
        var shadowMapSize: Int = 2048
        var traffic: Int
        var pedestrians: Int
        var renderScale: Float
        var lodScale: Float
        /// fbm octaves per sky cloud layer.
        var cloudOctaves: Int
        /// Width of the IBL / reflection map (height is half).
        var reflectionResolution: Int
        /// Screen-space ambient occlusion strength (0 = off).
        var ambientOcclusion: Float
        /// Light-shaft (god ray) strength, 0 … 1.
        var lightShafts: Float
        /// Screen-space reflections on the wet roads (AtmosphereTechnique).
        var reflections: Bool = true
    }

    /// Memory the OS must still be willing to give us (MB): below these, shed detail.
    static let reducedHeadroomMB = 700
    static let minimalHeadroomMB = 350
    /// Headroom needed to climb to `high` (its bigger shadow maps, crowds and render targets).
    static let highHeadroomMB = 1200
    /// Where `os_proc_available_memory` isn't available (simulator): footprint caps.
    static let fallbackSoftLimitMB = 2600
    static let fallbackHardLimitMB = 3200
    /// GPU ms per frame (30 FPS = 33.3 ms): below `climb` there's room for `high`;
    /// above `shed` for 3 s, step down before the frame rate suffers.
    static let climbGPUMilliseconds = 22.0
    static let shedGPUMilliseconds = 30.5

    private let settings: RenderSettings
    private let lock = NSLock()
    private var thermalDirty = true
    private var memoryWarningAt: CFTimeInterval = -1000
    private var observers: [NSObjectProtocol] = []

    // Render-thread state.
    /// Driving fast: the lighter "fast" variant of the current tier (see `budget(for:)`).
    private(set) var drivingFast = false
    private var fastTime: Float = 0
    private var slowTime2: Float = 0
    private var tier: Tier = .full
    /// Cap from frame drops / GPU load (moves one tier at a time).
    private var loadTier: Tier = .full
    private var lastSample: TimeInterval = -1
    private var slowTime: Float = 0
    private var heavyGPUTime: Float = 0
    private var goodTime: Float = 0
    /// How long the load must stay good before climbing again (doubles when bouncing).
    private var climbWait: Float = 20
    private var calmTime: Float = 0
    private var elapsed: Float = 0
    /// No load step for this long after the last one (or after a tier switch).
    private var loadCooldown: Float = 0
    private var lastClimbAt: Float = -1000
    private var lastDropAt: Float = -1000
    /// Real frame intervals since the last sample (seconds).
    private var frameIntervals: [Float] = []
    private var lastFrameAt: TimeInterval = -1
    private(set) var medianFrameMilliseconds: Float = 0
    private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    private(set) var footprintMB = 0
    /// What the OS will still allocate to us (MB), or nil where unknown.
    private(set) var headroomMB: Int?
    private(set) var gpuMilliseconds: Double = 0

    init(settings: RenderSettings) {
        self.settings = settings
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.thermalDirty = true }
        })
        observers.append(center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                                            object: nil, queue: nil) { [weak self] _ in
            self?.lock.withLock { self?.thermalDirty = true }
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                            object: nil, queue: nil) { [weak self] _ in
            let now = CACurrentMediaTime()
            self?.lock.withLock {
                self?.memoryWarningAt = now
                self?.thermalDirty = true
            }
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var tierLabel: String { tier.label }
    var currentTier: Tier { tier }

    /// The budget the game starts with (before the first evaluation).
    var initialBudget: Budget { budget(for: .full) }

    /// Full graphics on foot and driving slowly; driving fast trades the
    /// expensive distance work (shadow reach, LOD distances, AO, cloud detail)
    /// for frame rate. Resolution, traffic and people stay as they are, so the
    /// switch is cheap and nothing pops away. Hysteresis: fast above 75 km/h
    /// for 1 s, back below 50 km/h for 2 s. Returns a budget when it changes.
    func setSpeed(kmh: Float, driving: Bool, deltaTime: Float) -> Budget? {
        let speed = driving ? abs(kmh) : 0
        if speed > 75 { fastTime += deltaTime } else { fastTime = 0 }
        if speed < 50 { slowTime2 += deltaTime } else { slowTime2 = 0 }
        if !drivingFast, fastTime > 1 {
            drivingFast = true
            return budget(for: tier)
        }
        if drivingFast, slowTime2 > 2 {
            drivingFast = false
            return budget(for: tier)
        }
        return nil
    }

    func budget(for tier: Tier) -> Budget {
        var budget = baseBudget(for: tier)
        if drivingFast {
            budget.shadowDistance = min(budget.shadowDistance, 50)
            budget.lodScale = min(budget.lodScale, 0.82)
            budget.ambientOcclusion = min(budget.ambientOcclusion, 0.45)
            budget.lightShafts = min(budget.lightShafts, 0.7)
            budget.cloudOctaves = min(budget.cloudOctaves, 3)
        }
        return budget
    }

    private func baseBudget(for tier: Tier) -> Budget {
        switch tier {
        case .high:
            return Budget(tier: .high, shadowDistance: max(settings.maxShadowDistance, 110),
                          shadowSamples: settings.shadowSamples, shadowMapSize: 4096,
                          traffic: 14, pedestrians: 26, renderScale: min(settings.renderScale + 0.12, 1),
                          lodScale: 1.3, cloudOctaves: 5, reflectionResolution: settings.iblResolution,
                          ambientOcclusion: 1, lightShafts: 1)
        case .full:
            return Budget(tier: .full, shadowDistance: settings.maxShadowDistance, shadowSamples: settings.shadowSamples,
                          shadowMapSize: settings.shadowMapSize, traffic: 12, pedestrians: 20,
                          renderScale: settings.renderScale, lodScale: 1, cloudOctaves: 5,
                          reflectionResolution: settings.iblResolution, ambientOcclusion: 0.9, lightShafts: 1)
        case .reduced:
            return Budget(tier: .reduced, shadowDistance: min(45, settings.maxShadowDistance),
                          shadowSamples: settings.shadowSamples, shadowMapSize: settings.shadowMapSize,
                          traffic: 8, pedestrians: 12,
                          renderScale: max(settings.renderScale * 0.9, 0.6), lodScale: 0.8,
                          cloudOctaves: 3, reflectionResolution: settings.iblResolution,
                          ambientOcclusion: 0.45, lightShafts: 0.7)
        case .minimal:
            return Budget(tier: .minimal, shadowDistance: min(25, settings.maxShadowDistance),
                          shadowSamples: max(settings.shadowSamples / 2, 1), shadowMapSize: 1024,
                          traffic: 8, pedestrians: 6,
                          renderScale: max(settings.renderScale * 0.84, 0.6), lodScale: 0.65,
                          cloudOctaves: 2, reflectionResolution: max(settings.iblResolution / 4, 64),
                          ambientOcclusion: 0, lightShafts: 0, reflections: false)
        }
    }

    /// Call every frame on the render thread. Returns a budget only when the tier changes.
    func evaluate(time: TimeInterval, deltaTime: Float, fps: Int) -> Budget? {
        elapsed += deltaTime
        if lastFrameAt >= 0 {
            let interval = Float(time - lastFrameAt)
            // Gaps over a second are the app pausing, not rendering.
            if interval > 0, interval < 1, frameIntervals.count < 256 { frameIntervals.append(interval) }
        }
        lastFrameAt = time
        let dirty = lock.withLock { () -> Bool in
            defer { thermalDirty = false }
            return thermalDirty
        }
        guard dirty || time - lastSample >= 1 else { return nil }
        let step = lastSample < 0 ? 0 : Float(min(time - lastSample, 2))
        lastSample = time
        var medianFrame: Float = 1 / Float(GameConfig.targetFramesPerSecond)
        if frameIntervals.count >= 8 {
            frameIntervals.sort()
            medianFrame = frameIntervals[frameIntervals.count / 2]
        }
        frameIntervals.removeAll(keepingCapacity: true)
        medianFrameMilliseconds = medianFrame * 1000

        let info = ProcessInfo.processInfo
        thermalState = info.thermalState
        footprintMB = MemoryUsage.footprintMB()
        let available = os_proc_available_memory()
        headroomMB = available > 0 ? Int(available / 1_048_576) : nil
        let gpu = GPUTiming.shared.drain()
        gpuMilliseconds = gpu?.average ?? 0
        let lastWarning = lock.withLock { memoryWarningAt }
        let warnedRecently = CACurrentMediaTime() - lastWarning < 60

        // Hard limits: heat, power, memory.
        var pressure: Tier
        switch thermalState {
        case .critical: pressure = .minimal
        case .serious: pressure = .reduced
        case .fair: pressure = .full
        default: pressure = .high
        }
        if info.isLowPowerModeEnabled { pressure = max(pressure, .reduced) }
        if let headroom = headroomMB {
            if headroom < PerformanceGovernor.minimalHeadroomMB {
                pressure = .minimal
            } else if headroom < PerformanceGovernor.reducedHeadroomMB {
                pressure = max(pressure, .reduced)
            } else if headroom < PerformanceGovernor.highHeadroomMB {
                pressure = max(pressure, .full)
            }
        } else if footprintMB > PerformanceGovernor.fallbackHardLimitMB {
            pressure = .minimal
        } else if footprintMB > PerformanceGovernor.fallbackSoftLimitMB {
            pressure = max(pressure, .reduced)
        }
        if warnedRecently { pressure = max(pressure, .reduced) }

        // Load, from the median frame of the last second (spikes ignored).
        // Slow frames or a GPU out of time push one tier down, never below
        // `reduced`; headroom lets it climb back. Without GPU timing, never
        // above `full`.
        loadCooldown = max(loadCooldown - step, 0)
        if elapsed > 10 {
            let target = 1 / Float(GameConfig.targetFramesPerSecond)
            let slow = medianFrame > target * 1.12            // most frames under ~27 FPS
            let heavy = (gpu?.median ?? 0) > PerformanceGovernor.shedGPUMilliseconds
            slowTime = slow ? slowTime + step : 0
            heavyGPUTime = heavy ? heavyGPUTime + step : 0
            if loadCooldown <= 0, loadTier < .reduced, slowTime >= 5 || heavyGPUTime >= 4 {
                loadTier = Tier(rawValue: loadTier.rawValue + 1) ?? .reduced
                slowTime = 0
                heavyGPUTime = 0
                goodTime = 0
                loadCooldown = 12
                // Bouncing (dropped soon after climbing): wait longer next time.
                if elapsed - lastClimbAt < 90 { climbWait = min(climbWait * 2, 120) }
                lastDropAt = elapsed
            } else {
                let roomy = gpu.map { $0.median < PerformanceGovernor.climbGPUMilliseconds } ?? (loadTier > .full)
                goodTime = !slow && roomy ? goodTime + step : 0
                if goodTime >= climbWait, loadTier > .high {
                    loadTier = Tier(rawValue: loadTier.rawValue - 1) ?? .high
                    goodTime = 0
                    lastClimbAt = elapsed
                    loadCooldown = 4
                }
                if elapsed - lastDropAt > 300 { climbWait = 20 }
            }
        }

        let desired = max(pressure, loadTier)
        if desired > tier {
            tier = desired
            calmTime = 0
            loadCooldown = max(loadCooldown, 3)       // the switch itself costs a frame or two
            return budget(for: tier)
        }
        if desired < tier {
            calmTime += step
            if calmTime >= 10 {
                tier = Tier(rawValue: tier.rawValue - 1) ?? .high
                calmTime = 0
                loadCooldown = max(loadCooldown, 3)
                return budget(for: tier)
            }
        } else {
            calmTime = 0
        }
        return nil
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "?"
        }
    }
}
