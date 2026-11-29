import Foundation
import QuartzCore
import UIKit

/// Keeps the base iPhone 17 (8 GB, passively cooled) at a steady 30 FPS by
/// trading detail for headroom before the OS throttles us.
///
/// Inputs, sampled about once a second on the render thread:
/// - `ProcessInfo.thermalState` (plus its change notification for an immediate re-check)
/// - Low Power Mode
/// - memory footprint against the 2.5 GB budget (soft limit 2.2 GB, hard 2.45 GB)
///   and system memory warnings
/// - measured frame rate (sustained drops below 28 FPS)
///
/// Output: one of three tiers. Stepping down is immediate; stepping back up
/// needs 20 s of good conditions so the game doesn't oscillate at a boundary.
///
/// | tier    | trigger                         | shadows       | clouds    | reflections | traffic | peds | render | LOD   |
/// |---------|---------------------------------|---------------|-----------|-------------|---------|------|--------|-------|
/// | full    | nominal / fair                  | 80 m, 8 smp   | 5 octaves | 512 × 256   | 10      | 18   | 80 %   | ×1.0  |
/// | reduced | serious, Low Power, soft memory | 45 m, 8 smp   | 3 octaves | 256 × 128   | 8       | 10   | 72 %   | ×0.8  |
/// | minimal | critical, hard memory           | 25 m, 4 smp   | 2 octaves | 128 × 64    | 8       | 6    | 67 %   | ×0.65 |
final class PerformanceGovernor: @unchecked Sendable {
    enum Tier: Int, Comparable {
        case full, reduced, minimal

        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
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

    /// The game's footprint budget is 1.2 GB: start shedding detail well before it.
    static let softMemoryLimitMB = 1000
    static let hardMemoryLimitMB = 1150

    private let settings: RenderSettings
    private let lock = NSLock()
    private var thermalDirty = true
    private var memoryWarningAt: CFTimeInterval = -1000
    private var observers: [NSObjectProtocol] = []

    // Render-thread state.
    private var tier: Tier = .full
    private var frameTier: Tier = .full
    private var lastSample: TimeInterval = -1
    private var lowFrameTime: Float = 0
    private var goodFrameTime: Float = 0
    private var calmTime: Float = 0
    private var elapsed: Float = 0
    private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    private(set) var footprintMB = 0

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

    func budget(for tier: Tier) -> Budget {
        switch tier {
        case .full:
            return Budget(tier: .full, shadowDistance: settings.maxShadowDistance, shadowSamples: settings.shadowSamples,
                          traffic: 10, pedestrians: 18, renderScale: settings.renderScale, lodScale: 1,
                          cloudOctaves: 5, reflectionResolution: settings.iblResolution,
                          ambientOcclusion: 0.9, lightShafts: 1)
        case .reduced:
            return Budget(tier: .reduced, shadowDistance: min(45, settings.maxShadowDistance),
                          shadowSamples: settings.shadowSamples, traffic: 8, pedestrians: 10,
                          renderScale: max(settings.renderScale * 0.9, 0.6), lodScale: 0.8,
                          cloudOctaves: 3, reflectionResolution: max(settings.iblResolution / 2, 128),
                          ambientOcclusion: 0, lightShafts: 0.7)
        case .minimal:
            return Budget(tier: .minimal, shadowDistance: min(25, settings.maxShadowDistance),
                          shadowSamples: max(settings.shadowSamples / 2, 1), traffic: 8, pedestrians: 6,
                          renderScale: max(settings.renderScale * 0.84, 0.6), lodScale: 0.65,
                          cloudOctaves: 2, reflectionResolution: max(settings.iblResolution / 4, 64),
                          ambientOcclusion: 0, lightShafts: 0, reflections: false)
        }
    }

    /// Call every frame on the render thread. Returns a budget only when the tier changes.
    func evaluate(time: TimeInterval, deltaTime: Float, fps: Int) -> Budget? {
        elapsed += deltaTime
        let dirty = lock.withLock { () -> Bool in
            defer { thermalDirty = false }
            return thermalDirty
        }
        guard dirty || time - lastSample >= 1 else { return nil }
        let step = lastSample < 0 ? 0 : Float(min(time - lastSample, 2))
        lastSample = time

        let info = ProcessInfo.processInfo
        thermalState = info.thermalState
        footprintMB = MemoryUsage.footprintMB()
        let lastWarning = lock.withLock { memoryWarningAt }
        let warnedRecently = CACurrentMediaTime() - lastWarning < 60

        var pressure: Tier
        switch thermalState {
        case .critical: pressure = .minimal
        case .serious: pressure = .reduced
        default: pressure = .full
        }
        if info.isLowPowerModeEnabled { pressure = max(pressure, .reduced) }
        if footprintMB > PerformanceGovernor.hardMemoryLimitMB {
            pressure = .minimal
        } else if footprintMB > PerformanceGovernor.softMemoryLimitMB || warnedRecently {
            pressure = max(pressure, .reduced)
        }

        // Sustained frame drops push one tier further (after a 10 s warm-up).
        if elapsed > 10 {
            if fps > 0 && fps < GameConfig.targetFramesPerSecond - 2 {
                lowFrameTime += step
                goodFrameTime = 0
                if lowFrameTime >= 4 {
                    frameTier = min(Tier(rawValue: frameTier.rawValue + 1) ?? .minimal, .minimal)
                    lowFrameTime = 0
                }
            } else {
                lowFrameTime = 0
                goodFrameTime += step
                if goodFrameTime >= 30, frameTier > .full {
                    frameTier = Tier(rawValue: frameTier.rawValue - 1) ?? .full
                    goodFrameTime = 0
                }
            }
        }

        let desired = max(pressure, frameTier)
        if desired > tier {
            tier = desired
            calmTime = 0
            return budget(for: tier)
        }
        if desired < tier {
            calmTime += step
            if calmTime >= 20 {
                tier = Tier(rawValue: tier.rawValue - 1) ?? .full
                calmTime = 0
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
