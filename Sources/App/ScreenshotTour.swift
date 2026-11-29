import Foundation
import Metal
import simd

/// Scripted camera tour for CI screenshots, active only when the app is
/// launched with `-GDATour` (the Simulator job in `sim-tour.yml` does this).
/// Otherwise it is never created.
///
/// It runs inside the game loop (render thread), so every change it makes
/// (teleporting the player, setting the clock, holding buttons) happens
/// exactly where real input would. For each step it sets the scene up, lets it
/// settle, then writes `Documents/tour/NN-name.ready` with a line of stats; the
/// host takes a Simulator screenshot and answers with `NN-name.done`. Without
/// an answer it moves on after 25 s, so a local launch just plays through.
final class ScreenshotTour {
    struct Step {
        let name: String
        /// Seconds to let the scene settle (and inputs act) before the screenshot.
        let settle: TimeInterval
        let setup: (ScreenshotTour.Context) -> Void
        var move = SIMD2<Float>(0, 0)
        var gas = false
    }

    struct Context {
        let player: PlayerController
        let world: GameWorld
        let input: InputState
    }

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-GDATour") }

    private let directory: URL
    private var steps: [Step] = []
    private var index = -1
    private var stepStart: TimeInterval = 0
    private var waitingSince: TimeInterval?
    private var lastPoll: TimeInterval = 0
    private var startTime: TimeInterval?

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = documents.appendingPathComponent("tour", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        steps = ScreenshotTour.makeSteps()
        print("[Tour] \(steps.count) steps, files in \(directory.path)")
    }

    // swiftlint:disable:next function_body_length
    private static func makeSteps() -> [Step] {
        let road: Float = 18            // centre of the road east of the plaza (x)
        var list: [Step] = []
        list.append(Step(name: "spawn-golden-hour", settle: 6) { c in
            c.world.environment.timeOfDay.setHour(17.6)
        })
        list.append(Step(name: "walk-forward", settle: 2.2, setup: { _ in }, move: SIMD2<Float>(0, 0.62)))
        list.append(Step(name: "sprint-turning", settle: 2.0, setup: { c in c.input.setSprint(true) },
                         move: SIMD2<Float>(0.75, 0.66)))
        list.append(Step(name: "minimap-after-moving", settle: 1.2) { c in c.input.setSprint(false) })
        list.append(Step(name: "cars-near-H", settle: 3) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road - 0.5, 0, -13), heading: 0, cameraPitch: -0.16)
        })
        list.append(Step(name: "cars-mid-M", settle: 3) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road, 0, -78), heading: 0, cameraPitch: -0.08)
        })
        list.append(Step(name: "cars-far-F", settle: 3) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road, 0, -150), heading: 0, cameraPitch: -0.06)
        })
        list.append(Step(name: "pistol", settle: 2.5) { c in
            c.player.debugTeleport(to: SIMD3<Float>(6, 0.15, 9), heading: 0.6, cameraPitch: -0.12)
            c.input.pressWeapon()
        })
        list.append(Step(name: "knife", settle: 2) { c in c.input.pressWeapon() })
        list.append(Step(name: "park-foliage", settle: 3.5) { c in
            c.input.pressWeapon()       // back to unarmed
            c.player.debugTeleport(to: SIMD3<Float>(2, 0, 97), heading: 0, cameraPitch: -0.22)
        })
        list.append(Step(name: "planters-closeup", settle: 3) { c in
            c.player.debugTeleport(to: SIMD3<Float>(-26.5, 0.15, 33), heading: Float.pi * 0.5, cameraPitch: -0.3)
        })
        list.append(Step(name: "beach-sunset-shafts", settle: 5) { c in
            c.world.environment.timeOfDay.setHour(18.75)
            c.player.debugTeleport(to: SIMD3<Float>(182, 0.05, 66), heading: -Float.pi / 2, cameraPitch: -0.04)
        })
        list.append(Step(name: "industrial-tower", settle: 3.5) { c in
            c.world.environment.timeOfDay.setHour(17.4)
            c.player.debugTeleport(to: SIMD3<Float>(-148, 0, 14), heading: -Float.pi * 0.62, cameraPitch: -0.1)
        })
        list.append(Step(name: "night-wet-street", settle: 6) { c in
            c.world.environment.timeOfDay.setHour(21.6)
            c.player.debugTeleport(to: SIMD3<Float>(road + 1.5, 0, -62), heading: 0, cameraPitch: -0.05)
        })
        list.append(Step(name: "night-cars", settle: 3) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road - 0.5, 0, -14), heading: 0, cameraPitch: -0.14)
        })
        list.append(Step(name: "approach-police-car", settle: 2) { c in
            c.world.environment.timeOfDay.setHour(17.8)
            c.player.debugTeleport(to: SIMD3<Float>(14.2, 0.15, -1), heading: Float.pi / 2, cameraPitch: -0.2)
        })
        list.append(Step(name: "enter-car", settle: 5) { c in c.input.pressInteract() })
        list.append(Step(name: "driving", settle: 3.5, setup: { _ in }, move: SIMD2<Float>(0.15, 0), gas: true))
        return list
    }

    /// Called at the start of every game-loop frame.
    func update(time: TimeInterval, context: Context) {
        if startTime == nil { startTime = time }
        guard let start = startTime, time - start > 2 else { return }      // let the first frames settle
        if index >= steps.count { return }

        if index < 0 {
            for line in SceneCensus.report(context.world.scene) { print("[Tour] " + line) }
        }
        if index < 0 || (waitingSince != nil && finishedWaiting(time: time)) {
            index += 1
            waitingSince = nil
            context.input.setMove(.zero)
            context.input.setGas(false)
            guard index < steps.count else {
                write("finished", contents: "done\n")
                print("[Tour] finished")
                return
            }
            stepStart = time
            steps[index].setup(context)
            return
        }

        guard waitingSince == nil else { return }
        let step = steps[index]
        context.input.setMove(step.move)
        context.input.setGas(step.gas)
        if time - stepStart >= step.settle {
            waitingSince = time
            lastPoll = time
            let line = String(format: "%02d %@ | %@", index, step.name, ScreenshotTour.stats(context))
            print("[Tour] " + line)
            write(fileName(index), contents: line + "\n")
        }
    }

    private func fileName(_ i: Int) -> String { String(format: "%02d-%@", i, steps[i].name) }

    private func finishedWaiting(time: TimeInterval) -> Bool {
        guard let since = waitingSince else { return false }
        if time - since > 25 { return true }
        guard time - lastPoll > 0.2 else { return false }
        lastPoll = time
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(fileName(index) + ".done").path)
    }

    private func write(_ name: String, contents: String) {
        let url = directory.appendingPathComponent(name + (name == "finished" ? "" : ".ready"))
        try? contents.data(using: .utf8)?.write(to: url)
    }

    private static func stats(_ c: Context) -> String {
        let lod = c.world.lod.counts
        let gpu = (MTLCreateSystemDefaultDevice()?.currentAllocatedSize ?? 0) / 1_048_576
        return "mem \(MemoryUsage.footprintMB()) MB, gpu \(gpu) MB, LOD H\(lod.high) M\(lod.mid) F\(lod.far) C\(c.world.culledCount), "
            + "city DC \(c.world.visibleDrawCalls)/\(c.world.cityDrawCalls), mode \(c.player.controlMode), "
            + String(format: "hour %.2f", c.world.environment.timeOfDay.hour)
    }
}
