import Foundation
import SceneKit

/// Per-frame driver, called by SceneKit once per frame (30 Hz).
///
/// Frame order:
/// 1. `updateAtTime`            – read input, move the player, apply vehicle forces
/// 2. SceneKit simulates physics
/// 3. `didSimulatePhysicsAtTime` – camera follows the simulated positions, sky dome /
///    exposure / LOD update against the new camera, HUD update
/// 4. SceneKit renders
///
/// Deliberately not a main-actor type: with an `SCNView` these callbacks arrive
/// on SceneKit's render thread; with the MetalFX backend (`SCNRenderer` driven
/// by an `MTKView`) they arrive on the main thread. Nothing here depends on which.
final class GameLoop: NSObject, SCNSceneRendererDelegate {
    weak var world: GameWorld?
    weak var player: PlayerController?
    var input: InputState?
    var hud: HUDModel?
    var minimap: MinimapFeed?
    /// Thermal / memory / frame-rate watchdog; budgets are applied here on the render thread.
    var governor: PerformanceGovernor?
    /// Called (on the render thread) when the governor wants a different internal resolution.
    var onRenderScaleChange: ((Float) -> Void)?

    /// CI screenshot tour (launch argument `-GDATour` only).
    var tour: ScreenshotTour?

    private var lastUpdateTime: TimeInterval?
    private var lastDeltaTime: TimeInterval = 0
    /// Clamp large gaps (debugger pauses, returning from background).
    private let maxDeltaTime: TimeInterval = 0.25

    private var frameRate = FrameRateCounter()
    private var memoryMB = 0
    private var lastMemorySampleTime: TimeInterval = 0
    private var lastPublished = HUDSnapshot()
    private var lastPublishTime: TimeInterval = 0
    private let hudPublishInterval: TimeInterval = 0.15

    /// Incremented after every physics step (render-backend health check).
    private(set) var physicsTicks = 0

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        var deltaTime: TimeInterval = 0
        if let last = lastUpdateTime {
            deltaTime = min(max(time - last, 0), maxDeltaTime)
        }
        lastUpdateTime = time
        lastDeltaTime = deltaTime
        frameRate.tick(time: time)

        if let governor, let world,
           let budget = governor.evaluate(time: time, deltaTime: Float(deltaTime), fps: frameRate.fps) {
            world.apply(budget)
            onRenderScaleChange?(budget.renderScale)
        }

        if let tour, let player, let world, let input {
            tour.update(time: time, context: ScreenshotTour.Context(player: player, world: world, input: input))
        }
        let frameInput = input?.consume() ?? InputSnapshot()
        player?.update(deltaTime: deltaTime, input: frameInput)
        if let player { world?.updateCrime(deltaTime: deltaTime, player: player) }
        world?.update(deltaTime: deltaTime)
    }

    func renderer(_ renderer: SCNSceneRenderer, didSimulatePhysicsAtTime time: TimeInterval) {
        physicsTicks &+= 1
        player?.updateCamera(deltaTime: lastDeltaTime)
        if let camera = renderer.pointOfView {
            world?.updateView(camera: camera, renderer: renderer, player: player, minimap: minimap)
        }
        publishHUD(time: time)
    }

    private func publishHUD(time: TimeInterval) {
        guard let hud, let player else { return }
        // Cheap early-out: only build a snapshot (strings and all) when it may be sent.
        let mode = player.controlMode
        if time - lastPublishTime < hudPublishInterval, mode == lastPublished.mode,
           player.interactPrompt == lastPublished.interactPrompt, player.weapon == lastPublished.weapon,
           player.isAiming == lastPublished.aiming, (world?.wanted.stars ?? 0) == lastPublished.wantedStars { return }

        if time - lastMemorySampleTime >= 1 {
            memoryMB = MemoryUsage.footprintMB()
            lastMemorySampleTime = time
        }

        let snapshot = HUDSnapshot(mode: player.controlMode,
                                   interactPrompt: player.interactPrompt,
                                   weapon: player.weapon,
                                   hasWeapons: player.hasWeapons,
                                   wantedStars: world?.wanted.stars ?? 0,
                                   wantedSearching: world?.wanted.isSearching ?? false,
                                   busted: (world?.wanted.bustedTime ?? 0) > 0,
                                   aiming: player.isAiming,
                                   speedKmh: Int(abs(player.vehicleSpeedKmh).rounded()),
                                   fps: frameRate.fps,
                                   memoryMB: memoryMB,
                                   cityDrawCalls: world?.cityDrawCalls ?? 0,
                                   visibleDrawCalls: world?.visibleDrawCalls ?? 0,
                                   lodHigh: world?.lod.counts.high ?? 0,
                                   lodMid: world?.lod.counts.mid ?? 0,
                                   lodFar: world?.lod.counts.far ?? 0,
                                   lodCulled: world?.culledCount ?? 0,
                                   clock: GameLoop.clockText(world?.environment.timeOfDay.hour),
                                   performance: performanceText())

        // Mode / prompt changes go out immediately; numbers are throttled.
        let isUrgent = snapshot.mode != lastPublished.mode
            || snapshot.interactPrompt != lastPublished.interactPrompt
            || snapshot.aiming != lastPublished.aiming || snapshot.wantedStars != lastPublished.wantedStars
            || snapshot.busted != lastPublished.busted
        guard snapshot != lastPublished,
              isUrgent || time - lastPublishTime >= hudPublishInterval else { return }

        lastPublished = snapshot
        lastPublishTime = time
        hud.publish(snapshot)
    }

    private func performanceText() -> String {
        guard let governor else { return "" }
        var text = "THERM \(governor.thermalLabel) · \(governor.tierLabel)"
        if let life = world?.cityLife {
            text += " · \(life.activeTraffic) cars \(life.activePedestrians) peds"
        }
        return text
    }

    private static func clockText(_ hour: Float?) -> String {
        guard let hour else { return "" }
        let minutes = Int((hour * 60).rounded(.down)) % (24 * 60)
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
