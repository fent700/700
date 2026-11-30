import Foundation
import simd

/// One frame's worth of player input.
struct InputSnapshot {
    /// Left thumbstick. x: right +, y: forward/up +. Magnitude 0 ... 1.
    var move: SIMD2<Float> = .zero
    /// Camera drag accumulated since the last frame, in screen points.
    var look: SIMD2<Float> = .zero

    // Held buttons
    var sprint = false
    var gas = false
    var brake = false
    var handbrake = false

    // One-shot presses (cleared after each frame)
    var jumpPressed = false
    var interactPressed = false
    /// Cycle the held weapon (unarmed → pistol → knife).
    var weaponPressed = false
    /// Weapon wheel: open (time slows) and the weapon picked on release
    /// (`CharacterRig.Weapon` raw value, one-shot).
    var weaponWheelOpen = false
    var weaponSelected: Int?
    /// Attack button: held (pistol aim / fire) and the press itself (melee swing).
    var attackHeld = false
    var attackPressed = false
    /// Focus on / off (the eye button).
    var focusPressed = false
}

/// Thread-safe bridge between the HUD (main thread) and the game loop
/// (SceneKit render thread).
final class InputState {
    private let lock = NSLock()
    private var current = InputSnapshot()

    // MARK: HUD side (main thread)

    func setMove(_ value: SIMD2<Float>) { lock.withLock { current.move = value } }
    func addLook(_ delta: SIMD2<Float>) { lock.withLock { current.look += delta } }
    func setSprint(_ isHeld: Bool) { lock.withLock { current.sprint = isHeld } }
    func setGas(_ isHeld: Bool) { lock.withLock { current.gas = isHeld } }
    func setBrake(_ isHeld: Bool) { lock.withLock { current.brake = isHeld } }
    func setHandbrake(_ isHeld: Bool) { lock.withLock { current.handbrake = isHeld } }
    func pressJump() { lock.withLock { current.jumpPressed = true } }
    func pressInteract() { lock.withLock { current.interactPressed = true } }
    func pressWeapon() { lock.withLock { current.weaponPressed = true } }
    func setWeaponWheel(_ open: Bool) { lock.withLock { current.weaponWheelOpen = open } }
    func selectWeapon(_ raw: Int) { lock.withLock { current.weaponSelected = raw } }
    /// Read without consuming (the game loop slows time while the wheel is open).
    var isWeaponWheelOpen: Bool { lock.withLock { current.weaponWheelOpen } }
    func pressFocus() { lock.withLock { current.focusPressed = true } }
    func setAttack(_ isHeld: Bool) {
        lock.withLock {
            if isHeld && !current.attackHeld { current.attackPressed = true }
            current.attackHeld = isHeld
        }
    }

    // MARK: Game side (render thread)

    /// Returns the current input and clears per-frame values (look delta, presses).
    func consume() -> InputSnapshot {
        lock.withLock {
            let snapshot = current
            current.look = .zero
            current.jumpPressed = false
            current.interactPressed = false
            current.weaponPressed = false
            current.weaponSelected = nil
            current.attackPressed = false
            current.focusPressed = false
            return snapshot
        }
    }
}
