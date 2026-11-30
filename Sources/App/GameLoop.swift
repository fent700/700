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
    var overlay: OverlayFeed?
    /// Game time per real second: 0.3 during Focus (eased in and out).
    private(set) var timeScale: Float = 1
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

    private var appliedInitialBudget = false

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

        if let governor, let world {
            if !appliedInitialBudget {
                appliedInitialBudget = true
                world.apply(governor.initialBudget)
            }
            if let budget = governor.evaluate(time: time, deltaTime: Float(deltaTime), fps: frameRate.fps) {
                world.apply(budget)
                onRenderScaleChange?(budget.renderScale)
            }
            // Full graphics on foot / driving slowly, the lighter variant at speed.
            if let player, let budget = governor.setSpeed(kmh: player.vehicleSpeedKmh,
                                                          driving: player.controlMode == .driving,
                                                          deltaTime: Float(deltaTime)) {
                world.apply(budget)
            }
        }

        if let tour, let player, let world, let input {
            tour.update(time: time, context: ScreenshotTour.Context(player: player, world: world, input: input))
        }
        // Focus slows the world (physics too); the camera and the meters run in real time.
        // The weapon wheel slows it too, a little less.
        let wheelOpen = input?.isWeaponWheelOpen == true && player?.controlMode == .onFoot
        let targetScale: Float = player?.vitals.isFocusing == true ? 0.3 : (wheelOpen ? 0.15 : 1)
        timeScale += (targetScale - timeScale) * min(1, Float(deltaTime) * 7)
        if abs(timeScale - targetScale) < 0.01 { timeScale = targetScale }
        if let physics = world?.scene.physicsWorld, abs(Float(physics.speed) - timeScale) > 0.005 {
            physics.speed = CGFloat(timeScale)
        }
        let gameDelta = deltaTime * TimeInterval(timeScale)

        let frameInput = input?.consume() ?? InputSnapshot()
        player?.update(deltaTime: gameDelta, realDeltaTime: deltaTime, input: frameInput)
        if let player { world?.updateCrime(deltaTime: gameDelta, player: player) }
        world?.update(deltaTime: gameDelta)
    }

    func renderer(_ renderer: SCNSceneRenderer, didSimulatePhysicsAtTime time: TimeInterval) {
        physicsTicks &+= 1
        player?.updateCamera(deltaTime: lastDeltaTime)
        if let camera = renderer.pointOfView {
            if world?.overlay == nil { world?.overlay = overlay }
            world?.updateView(camera: camera, renderer: renderer, player: player, minimap: minimap)
        }
        publishHUD(time: time)
    }

    private func publishHUD(time: TimeInterval) {
        guard let hud, let player else { return }
        // Cheap early-out: only build a snapshot (strings and all) when it may be sent.
        let mode = player.controlMode
        let vitals = player.vitals
        let hurt = vitals.sinceDamage < 0.5
        let wanted = world?.wanted
        if time - lastPublishTime < hudPublishInterval, mode == lastPublished.mode,
           player.interactPrompt == lastPublished.interactPrompt, player.weapon == lastPublished.weapon,
           player.isAiming == lastPublished.aiming, (wanted?.stars ?? 0) == lastPublished.wantedStars,
           (wanted?.status.rawValue ?? 0) == lastPublished.wantedStatus, vitals.isFocusing == lastPublished.focusing,
           hurt == lastPublished.hurt, ((wanted?.bustedTime ?? 0) > 0) == lastPublished.busted,
           ((wanted?.wastedTime ?? 0) > 0) == lastPublished.wasted,
           player.isCinematic == lastPublished.cinematic,
           (player.isCinematic || player.screenFade > 0.3) == lastPublished.hudHidden,
           player.drivenCarWrecked == lastPublished.carWrecked { return }

        if time - lastMemorySampleTime >= 1 {
            memoryMB = MemoryUsage.footprintMB()
            lastMemorySampleTime = time
        }

        var snapshot = HUDSnapshot(mode: player.controlMode,
                                   interactPrompt: player.interactPrompt,
                                   weapon: player.weapon,
                                   hasWeapons: player.hasWeapons,
                                   wantedStars: wanted?.stars ?? 0,
                                   wantedStatus: wanted?.status.rawValue ?? 0,
                                   heat: wanted?.heat.rawValue ?? 0,
                                   policeCars: world?.police?.activeCruisers ?? 0,
                                   policeHelicopter: world?.police?.helicopterActive ?? false,
                                   witnessCalling: !(wanted?.calls.isEmpty ?? true),
                                   busted: (wanted?.bustedTime ?? 0) > 0,
                                   wasted: (wanted?.wastedTime ?? 0) > 0,
                                   health: Int(vitals.health.rounded(.up)),
                                   stamina: Int(vitals.stamina.rounded()),
                                   focus: Int(vitals.focus.rounded()),
                                   focusing: vitals.isFocusing,
                                   winded: vitals.winded,
                                   hurt: hurt,
                                   magazine: player.magazine,
                                   spareRounds: player.spare,
                                   reloading: player.reloadTime > 0,
                                   lockpick: player.lockpickProgress.map { Int(($0 * 100).rounded()) },
                                   arrest: Int((player.arrestProgress * 100).rounded()),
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
        snapshot.debugWheel = player.debugWheelSlot
        snapshot.carWrecked = player.drivenCarWrecked
        snapshot.cinematic = player.isCinematic
        snapshot.hudHidden = player.isCinematic || player.screenFade > 0.3

        // Mode / prompt changes go out immediately; numbers are throttled.
        let isUrgent = snapshot.mode != lastPublished.mode
            || snapshot.interactPrompt != lastPublished.interactPrompt
            || snapshot.aiming != lastPublished.aiming || snapshot.wantedStars != lastPublished.wantedStars
            || snapshot.busted != lastPublished.busted || snapshot.wasted != lastPublished.wasted
            || snapshot.wantedStatus != lastPublished.wantedStatus || snapshot.focusing != lastPublished.focusing
            || snapshot.hurt != lastPublished.hurt || snapshot.hudHidden != lastPublished.hudHidden
            || snapshot.cinematic != lastPublished.cinematic || snapshot.carWrecked != lastPublished.carWrecked
        guard snapshot != lastPublished,
              isUrgent || time - lastPublishTime >= hudPublishInterval else { return }

        lastPublished = snapshot
        lastPublishTime = time
        hud.publish(snapshot)
    }

    private func performanceText() -> String {
        guard let governor else { return "" }
        var text = "THERM \(governor.thermalLabel) · \(governor.tierLabel)\(governor.drivingFast ? " (fast)" : "")"
        if governor.gpuMilliseconds > 0 { text += String(format: " · GPU %.1f ms", governor.gpuMilliseconds) }
        if let headroom = governor.headroomMB { text += " · \(headroom) MB free" }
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
