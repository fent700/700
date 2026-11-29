import Foundation
import SceneKit
import simd

/// Wanted level, modelled on GTA 6's: six stars, crimes that need a witness (or
/// an alarm, or a patrol seeing it) before police know, "heat" — what they know
/// about you — and star states that say how hot the search is:
///
/// - hollow white (`reported`): a crime was phoned in, but nobody has a
///   description; cruisers go to the scene. Leave before they arrive.
/// - solid white (`seen`): police have eyes on you and give chase.
/// - flashing white (`searching`): they lost you and comb the red search zone
///   round your last known position.
/// - red (`cooling`): you got away; the area stays hot for a while and a
///   patrol that spots you there (still matching the heat) restarts the chase.
///
/// Heat icons: face (once seen), vehicle (the car they saw you in — ditch it
/// out of sight to clear it), weapon (put it away out of sight).
///
/// Render thread only.
final class WantedSystem {
    enum Crime: String {
        case assault, nonLethal, gunfire, murder, carjack, breakIn, alarm, copAttacked
    }

    enum Status: Int {
        case clear, reported, seen, searching, cooling
    }

    struct Heat: OptionSet, Equatable {
        let rawValue: Int
        static let face = Heat(rawValue: 1)
        static let vehicle = Heat(rawValue: 2)
        static let weapon = Heat(rawValue: 4)
    }

    static let maxStars = 6

    private(set) var stars = 0
    private(set) var status = Status.clear
    private(set) var heat: Heat = []
    /// Where police think you are (the crime scene, or where you were last seen).
    private(set) var lastKnown = SIMD3<Float>(repeating: 0)
    /// Red search zone on the minimap (0 when there's none).
    var zoneRadius: Float {
        switch status {
        case .clear: return 0
        case .reported: return 45
        default: return 50 + Float(stars) * 24          // six stars ≈ most of the city
        }
    }
    /// Set for a few seconds after an arrest / death (HUD banners).
    private(set) var bustedTime: Float = 0
    private(set) var wastedTime: Float = 0

    private var unseenTime: Float = 0
    private var coolTime: Float = 0
    private var chaseTime: Float = 0
    private var reportedTime: Float = 0
    private var clock: Float = 0
    private var lastMurder: Float = -10
    private var lastCopAttack: Float = -100
    private var knownVehicle: ObjectIdentifier?

    /// A witness on the phone to the police: if they finish, the crime is reported.
    struct Call {
        var witness: Int
        var crime: Crime
        var position: SIMD3<Float>
        var heat: Heat
        var timeLeft: Float
    }
    private(set) var calls: [Call] = []

    // MARK: - Crimes

    /// A crime at `position`. Patrols that see it react at once; otherwise the
    /// nearest witness phones it in (if not stopped first); an alarm reports it
    /// without a description.
    func crime(_ crime: Crime, at position: SIMD3<Float>, heat: Heat, policeSaw: Bool, witness: Int?,
               cityLife: CityLifeSystem?) {
        if policeSaw {
            apply(crime, at: position, heat: heat, seen: true)
        } else if status == .seen {
            // Already in a chase: everything adds up at once.
            apply(crime, at: position, heat: heat, seen: true)
        } else if let witness, let life = cityLife, !calls.contains(where: { $0.witness == witness }) {
            life.startCall(witness)
            calls.append(Call(witness: witness, crime: crime, position: position, heat: heat,
                              timeLeft: Float.random(in: 3.8 ... 5.2)))
            print("[Wanted] witness \(witness) is calling it in (\(crime.rawValue))")
        } else if crime == .alarm {
            apply(crime, at: position, heat: [], seen: false)
        }
    }

    private func apply(_ crime: Crime, at position: SIMD3<Float>, heat newHeat: Heat, seen: Bool) {
        let before = stars
        switch crime {
        case .assault, .nonLethal, .breakIn, .alarm, .carjack:
            stars = max(stars, 1)
        case .gunfire:
            stars = max(stars, 2)
        case .murder:
            if clock - lastMurder > 5 { stars += 1; lastMurder = clock }
            stars = max(stars, 2)
        case .copAttacked:
            // Firing on police is three stars at once; keeping it up adds one
            // every 8 s (every bullet that hit a cruiser used to add a star:
            // two to six stars in about six seconds).
            if stars < 3 {
                stars = 3
            } else if clock - lastCopAttack > 8 {
                stars += 1
            }
            lastCopAttack = clock
        }
        stars = min(stars, WantedSystem.maxStars)
        heat.formUnion(newHeat)
        if seen {
            status = .seen
            heat.insert(.face)
            unseenTime = 0
        } else if status == .clear || status == .cooling {
            status = .reported
            reportedTime = 0
        }
        lastKnown = position
        if stars != before { print("[Wanted] \(crime.rawValue): \(before) -> \(stars) stars, \(status)") }
    }

    // MARK: - Tick

    /// `policeSeePlayer`: a cruiser or the helicopter has line of sight this frame.
    func update(deltaTime dt: Float, player: SIMD3<Float>, vehicle: ObjectIdentifier?, armed: Bool,
                policeSeePlayer: Bool, cityLife: CityLifeSystem?) {
        clock += dt
        if bustedTime > 0 { bustedTime -= dt }
        if wastedTime > 0 { wastedTime -= dt }

        // Witness calls: cut off if the caller is hit, killed or scared off the phone.
        for k in calls.indices.reversed() {
            calls[k].timeLeft -= dt
            guard let life = cityLife, life.isCalling(calls[k].witness) else {
                print("[Wanted] call from witness \(calls[k].witness) cut off")
                calls.remove(at: k)
                continue
            }
            if calls[k].timeLeft <= 0 {
                let call = calls.remove(at: k)
                life.endCall(call.witness)
                apply(call.crime, at: call.position, heat: call.heat, seen: false)
            }
        }

        let inZone = simd_distance(SIMD2<Float>(player.x, player.z), SIMD2<Float>(lastKnown.x, lastKnown.z)) < zoneRadius
        switch status {
        case .clear:
            return
        case .reported:
            reportedTime += dt
            if policeSeePlayer && inZone {
                status = .seen
                heat.insert(.face)
            } else if !inZone && reportedTime > 20 {
                clear()
            }
        case .seen:
            if policeSeePlayer {
                unseenTime = 0
                lastKnown = player
                chaseTime += dt
                // A long chase draws more units (up to four stars on its own).
                if chaseTime > 60 && stars < 4 { stars += 1; chaseTime = 0 }
                if let vehicle { heat.insert(.vehicle); knownVehicle = vehicle }
                if armed { heat.insert(.weapon) }
            } else {
                unseenTime += dt
                if unseenTime > 2.5 { status = .searching; unseenTime = 0 }
            }
        case .searching:
            if policeSeePlayer {
                status = .seen
                unseenTime = 0
            } else {
                unseenTime += dt * (inZone ? 0.35 : 1)
                if unseenTime > 8 + 3 * Float(stars) { status = .cooling; coolTime = 30 }
            }
        case .cooling:
            if policeSeePlayer && inZone && !heat.isEmpty {
                status = .seen
                unseenTime = 0
            } else {
                coolTime -= dt
                if coolTime <= 0 { clear() }
            }
        }
        // Heat you can shake while out of sight.
        if status != .seen {
            if heat.contains(.vehicle) && vehicle != knownVehicle { heat.remove(.vehicle) }
            if heat.contains(.weapon) && !armed { heat.remove(.weapon) }
        }
    }

    private func clear() {
        if stars > 0 { print("[Wanted] cleared") }
        stars = 0
        status = .clear
        heat = []
        knownVehicle = nil
        chaseTime = 0
        unseenTime = 0
    }

    func busted() {
        clear()
        calls.removeAll()
        bustedTime = 3.5
        print("[Wanted] busted")
    }

    func wasted() {
        clear()
        calls.removeAll()
        wastedTime = 4.5
        print("[Wanted] wasted")
    }

    /// Screenshot tour / debugging: wanted at once, seen at `position`.
    func debugSet(stars: Int, at position: SIMD3<Float>? = nil) {
        if stars <= 0 { clear(); return }
        self.stars = min(stars, WantedSystem.maxStars)
        status = .seen
        heat = [.face]
        if let position { lastKnown = position }
        unseenTime = 0
    }
}
