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
        /// Hold the attack button during the settle.
        var attack = false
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
            c.player.debugIgnorePolice = true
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
        // People, combat, police, carjacking.
        list.append(Step(name: "peds-closeup", settle: 2.5) { c in
            c.world.environment.timeOfDay.setHour(17.9)
            ScreenshotTour.faceNearestPedestrian(c, distance: 3.4)
        })
        list.append(Step(name: "pistol-aim-fire", settle: 1.3, setup: { c in
            ScreenshotTour.faceNearestPedestrian(c, distance: 7)
            c.input.pressWeapon()                   // unarmed -> pistol
        }, attack: true))
        list.append(Step(name: "gunfire-panic", settle: 2.2, setup: { _ in }, attack: true))
        list.append(Step(name: "knife-slash", settle: 0.22, setup: { c in
            c.input.pressWeapon()                   // pistol -> knife
            ScreenshotTour.faceNearestPedestrian(c, distance: 1.3)
        }, attack: true))
        // Focus: time slows, red (lethal) and yellow (non-lethal) markers.
        list.append(Step(name: "focus-markers", settle: 1.0) { c in
            c.player.debugSetWeapon(.pistol)
            ScreenshotTour.faceNearestPedestrian(c, distance: 7)
            c.player.debugStartFocus()
        })
        list.append(Step(name: "focus-takedown", settle: 1.2, setup: { _ in }, attack: true))
        list.append(Step(name: "wanted-police", settle: 7, setup: { c in
            c.player.debugEndFocus()
            c.player.debugSetWeapon(.none)
            c.world.wanted.debugSet(stars: 2, at: c.player.focusPosition)
        }))
        list.append(Step(name: "police-arrival", settle: 5) { _ in })
        list.append(Step(name: "police-arrest", settle: 2.5) { _ in })
        list.append(Step(name: "carjack-pull", settle: 1.15) { c in
            c.world.wanted.debugSet(stars: 0)
            c.world.police?.standDownAll()
            ScreenshotTour.jackNearestCar(c)
        })
        list.append(Step(name: "carjack-drive", settle: 4, setup: { _ in }, move: SIMD2<Float>(0.1, 0), gas: true))
        // Four stars: more cruisers, PIT, roadblocks with spikes, the helicopter.
        // The chase runs south down the long avenue (the jacked car is moved to its north end).
        list.append(Step(name: "chase-4-stars", settle: 8, setup: { c in
            var start = SIMD3<Float>(road - 1.6, 0, 150)
            if let roads = c.world.roads { start.z = roads.reach - 30 }
            if let car = c.player.drivenVehicle as? VehicleController {
                c.world.unstash(car, at: start, yaw: Float.pi)
                car.isOccupied = true
                c.player.cameraRig.setOrbit(yaw: 0, pitch: -0.2)
            }
            c.world.wanted.debugSet(stars: 4, at: start)
        }, gas: true))
        list.append(Step(name: "chase-roadblock", settle: 4, setup: { _ in }, gas: true))
        // Out of the car and looking up: the air unit and its searchlight after dark.
        list.append(Step(name: "helicopter-searchlight", settle: 1.6) { c in
            c.world.environment.timeOfDay.setHour(20.7)
            let p = c.player.focusPosition
            c.player.debugTeleport(to: SIMD3<Float>(p.x, 0.2, p.z), heading: Float.pi, cameraPitch: 0.28)
            c.world.wanted.debugSet(stars: 4, at: p)
            // Face the helicopter (a little ahead of it on its orbit).
            if let heli = c.world.police?.helicopter, heli.isActive {
                var d = heli.position + heli.forward * 12 - p
                d.y = 0
                if simd_length(d) > 1 {
                    c.player.cameraRig.setOrbit(yaw: atan2(-d.x, -d.z), pitch: 0.28)
                }
            }
        })
        list.append(Step(name: "haze-golden-avenue", settle: 3.5) { c in
            c.world.wanted.debugSet(stars: 0)
            c.world.police?.standDownAll()
            c.world.environment.timeOfDay.setHour(18.35)
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 125), heading: Float.pi, cameraPitch: -0.03)
        })
        // Health, stamina, ragdoll, BUSTED and WASTED.
        list.append(Step(name: "ragdoll-hit", settle: 0.45) { c in
            c.player.debugHeal()
            c.player.takeDamage(34, knock: SIMD3<Float>(5.5, 4.2, -2.5))
        })
        list.append(Step(name: "ragdoll-landed", settle: 1.2) { _ in })
        list.append(Step(name: "get-up", settle: 2.6) { _ in })
        list.append(Step(name: "hurt-winded", settle: 1.2) { c in
            c.player.debugSetHealth(19)
            c.player.debugSpendStamina(100)
        })
        list.append(Step(name: "busted", settle: 1.4) { c in
            c.world.wanted.busted()
            c.player.busted()
        })
        list.append(Step(name: "wasted", settle: 1.6) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 118), heading: Float.pi, cameraPitch: -0.2)
            c.player.takeDamage(150, knock: SIMD3<Float>(-3, 3, 1))
        })
        list.append(Step(name: "respawn", settle: 4.5) { _ in })

        list.append(Step(name: "approach-police-car", settle: 2) { c in
            c.world.environment.timeOfDay.setHour(17.8)
            c.world.wanted.debugSet(stars: 0)
            // South-west of the driver's door, so the camera sees past the palm.
            c.player.debugTeleport(to: SIMD3<Float>(13.4, 0.15, 1.2), heading: 2.6, cameraPitch: -0.22)
        })
        list.append(Step(name: "slim-jim", settle: 2.4) { c in c.input.pressInteract() })
        list.append(Step(name: "enter-car", settle: 4) { _ in })
        list.append(Step(name: "driving", settle: 3.5, setup: { _ in }, move: SIMD2<Float>(0.15, 0), gas: true))
        // After dark: headlights, the street lamps lighting the road, tail lamps.
        list.append(Step(name: "night-drive-headlights", settle: 3, setup: { c in
            c.world.environment.timeOfDay.setHour(22.6)
        }, move: SIMD2<Float>(0.05, 0), gas: true))
        list.append(Step(name: "night-street-on-foot", settle: 2.5) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 125), heading: Float.pi, cameraPitch: -0.08)
        })
        // The container yard (it was plain black boxes at night).
        list.append(Step(name: "container-yard-night", settle: 2.5) { c in
            c.player.debugTeleport(to: SIMD3<Float>(-181, 0.2, -30), heading: Float.pi, cameraPitch: -0.1)
        })
        list.append(Step(name: "container-yard-day", settle: 3) { c in
            c.world.environment.timeOfDay.setHour(11.5)
        })
        // Cover lots (crates, pallets, barriers, dumpster), daytime motes near plants.
        list.append(Step(name: "cover-lot", settle: 2.5) { c in
            c.world.environment.timeOfDay.setHour(16.8)
            if let barrier = c.world.coverPoints.first(where: { abs($0.height - 0.81) < 0.01 }),
               let roads = c.world.roads {
                // Stand on the sidewalk outside the lot, looking in (lots face their nearest street).
                let p = barrier.center
                let block = roads.blockCenters[roads.nearestBlock(to: SIMD2<Float>(p.x, p.z))]
                let rel = SIMD2<Float>(p.x - block.x, p.z - block.y)
                let out = abs(rel.x) > abs(rel.y) ? SIMD3<Float>(rel.x > 0 ? 1 : -1, 0, 0)
                                                  : SIMD3<Float>(0, 0, rel.y > 0 ? 1 : -1)
                let at = p + out * 4.5
                c.player.debugTeleport(to: SIMD3<Float>(at.x, 0.2, at.z), heading: atan2(-out.x, -out.z), cameraPitch: -0.2)
            }
        })
        list.append(Step(name: "weapon-wheel", settle: 0.8) { c in
            c.player.debugTeleport(to: SIMD3<Float>(6, 0.15, 9), heading: 0.6, cameraPitch: -0.12)
            c.player.debugWheelSlot = 1
        })
        list.append(Step(name: "gunpoint-hands-up", settle: 1.6) { c in
            c.player.debugWheelSlot = -1
            c.player.debugSetWeapon(.pistol)
            ScreenshotTour.faceNearestPedestrian(c, distance: 5.5)
            c.player.debugAimOnly = true
        })
        list.append(Step(name: "stab-hold-side", settle: 0.9, setup: { c in
            c.player.debugAimOnly = false
            c.player.debugSetWeapon(.knife)
            ScreenshotTour.faceNearestPedestrian(c, distance: 1.3)
        }, attack: true))
        list.append(Step(name: "fist-fight", settle: 1.4) { c in
            c.player.debugSetWeapon(.none)
            ScreenshotTour.faceNearestPedestrian(c, distance: 1.6)
            c.world.cityLife?.debugStartFight(near: c.player.focusPosition)
        })
        // Three stars on foot: cruisers pull up, officers get out and take cover.
        list.append(Step(name: "officers-arrive", settle: 9) { c in
            c.player.debugHeal()
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 60), heading: Float.pi, cameraPitch: -0.1)
            c.world.wanted.debugSet(stars: 3, at: c.player.focusPosition)
        })
        list.append(Step(name: "officers-cover", settle: 2.5) { c in
            c.player.debugHeal()
            ScreenshotTour.facePolice(c)
        })
        list.append(Step(name: "threat-glow", settle: 1.6) { c in
            c.player.debugHeal()
            ScreenshotTour.facePolice(c, turn: Float.pi * 0.62)
        })
        list.append(Step(name: "standoff-over", settle: 2) { c in
            c.world.wanted.debugSet(stars: 0)
            c.world.police?.standDownAll()
            c.player.debugHeal()
        })
        // A rolled car: pedals gone, only Exit left.
        list.append(Step(name: "car-rolled-over", settle: 3.5) { c in
            c.world.environment.timeOfDay.setHour(15.5)
            let p = c.player.focusPosition
            let car = c.world.vehicles.vehicles
                .compactMap { $0 as? VehicleController }
                .filter { !$0.isPolice && $0.node.parent != nil }
                .min { simd_distance($0.worldPosition, p) < simd_distance($1.worldPosition, p) }
            if let car {
                c.world.unstash(car, at: SIMD3<Float>(road + 1.5, 0, 40), yaw: 0)
                c.player.debugBoard(car)
                car.debugRollOver()
                c.player.cameraRig.setOrbit(yaw: 0.9, pitch: -0.25)
            }
        })
        list.append(Step(name: "wheel-slowmo-blur", settle: 0.8) { c in
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 30), heading: Float.pi, cameraPitch: -0.1)
            c.player.debugWheelSlot = 7
        })
        list.append(Step(name: "focus-grey", settle: 1.0) { c in
            c.player.debugWheelSlot = -1
            c.player.debugSetWeapon(.pistol)
            ScreenshotTour.faceNearestPedestrian(c, distance: 7)
            c.player.debugStartFocus()
        })
        list.append(Step(name: "night-lamp-pools", settle: 3) { c in
            c.player.debugEndFocus()
            c.player.debugSetWeapon(.none)
            c.world.environment.timeOfDay.setHour(22.2)
            c.player.debugTeleport(to: SIMD3<Float>(road + 0.5, 0, 140), heading: Float.pi, cameraPitch: -0.04)
        })
        return list
    }

    /// Puts the player `distance` m from the nearest standing pedestrian, facing them
    /// from the road side of their sidewalk.
    private static func faceNearestPedestrian(_ c: Context, distance: Float) {
        guard let life = c.world.cityLife, let roads = c.world.roads,
              let i = life.nearestPedestrian(to: c.player.focusPosition, beyond: 1.5),
              let p = life.pedestrianPosition(i) else { return }
        let center = roads.blockCenters[roads.nearestBlock(to: SIMD2<Float>(p.x, p.z))]
        var out = SIMD2<Float>(p.x - center.x, p.z - center.y)
        out = simd_length(out) > 0.1 ? simd_normalize(out) : SIMD2<Float>(1, 0)
        let at = SIMD3<Float>(p.x + out.x * distance, 0.15, p.z + out.y * distance)
        c.player.debugTeleport(to: at, heading: atan2(-out.x, -out.y), cameraPitch: -0.12)
    }

    /// Turns the camera toward the nearest police unit (plus `turn` radians).
    private static func facePolice(_ c: Context, turn: Float = 0) {
        let p = c.player.focusPosition
        guard let nearest = c.world.police?.blips().filter({ !$0.air })
            .min(by: { simd_distance($0.position, p) < simd_distance($1.position, p) }) else { return }
        var d = nearest.position - p
        d.y = 0
        guard simd_length(d) > 1 else { return }
        c.player.cameraRig.setOrbit(yaw: atan2(-d.x, -d.z) + turn, pitch: -0.12)
    }

    /// Stands the player at the nearest AI car's driver door and starts a carjack.
    private static func jackNearestCar(_ c: Context) {
        guard let life = c.world.cityLife, let car = life.nearestTrafficCar(to: c.player.focusPosition) else { return }
        let door = life.driverDoor(ofCar: car)
        let pose = life.carPose(car)
        var out = door - pose.position
        out.y = 0
        out = simd_length(out) > 0.1 ? simd_normalize(out) : SIMD3<Float>(1, 0, 0)
        let at = door + out * 1.0
        c.player.debugTeleport(to: SIMD3<Float>(at.x, 0.05, at.z), heading: atan2(-out.x, -out.z), cameraPitch: -0.14)
        c.player.debugJack(car: car)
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
        context.input.setAttack(step.attack)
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
        if time - since > 90 { return true }        // the host can be slow to grab a screenshot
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
