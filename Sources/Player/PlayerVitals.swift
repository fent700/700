import Foundation

/// Lucia's meters, as on GTA 6's HUD: health (pink, regenerates to the divider
/// at half), Focus (purple: slows time and paints targets) and stamina / energy
/// (bolt: sprinting, swings and jumps spend it; at zero she's winded until
/// half recovered).
///
/// Render thread only.
struct PlayerVitals {
    static let maxHealth: Float = 100
    /// Health regenerates on its own only up to here (the divider on the bar).
    static let regenCap: Float = 50

    private(set) var health: Float = maxHealth
    private(set) var stamina: Float = 100
    private(set) var focus: Float = 100
    private(set) var isFocusing = false
    /// Out of breath: no sprinting until stamina is back to 35.
    private(set) var winded = false
    /// Seconds since the last damage (drives regeneration and the red flash).
    private(set) var sinceDamage: Float = 99
    var isDead: Bool { health <= 0 }

    // MARK: Health

    /// Returns true if this hit killed her.
    @discardableResult
    mutating func damage(_ amount: Float) -> Bool {
        guard !isDead, amount > 0 else { return false }
        health = max(health - amount, 0)
        sinceDamage = 0
        return isDead
    }

    mutating func restore() {
        health = PlayerVitals.maxHealth
        stamina = 100
        focus = max(focus, 50)
        winded = false
        isFocusing = false
        sinceDamage = 99
    }

    // MARK: Stamina

    /// Spends stamina; false if there wasn't enough (the action still happens weaker).
    @discardableResult
    mutating func spend(_ amount: Float) -> Bool {
        let enough = stamina >= amount
        stamina = max(stamina - amount, 0)
        if stamina <= 0 { winded = true }
        return enough
    }

    // MARK: Focus

    mutating func toggleFocus() {
        if isFocusing { isFocusing = false } else if focus > 12 { isFocusing = true }
    }

    mutating func endFocus() { isFocusing = false }

    /// Takedowns and kills refill a little Focus.
    mutating func rewardFocus(_ amount: Float) { focus = min(focus + amount, 100) }

    // MARK: Tick

    /// `dt` is real time (Focus drains in real seconds, not slowed ones).
    mutating func update(deltaTime dt: Float, sprinting: Bool) {
        sinceDamage += dt
        if !isDead, sinceDamage > 6, health < PlayerVitals.regenCap {
            health = min(health + 2.5 * dt, PlayerVitals.regenCap)
        }
        if sprinting {
            stamina = max(stamina - 11 * dt, 0)
            if stamina <= 0 { winded = true }
        } else {
            stamina = min(stamina + (winded ? 9 : 16) * dt, 100)
        }
        if winded && stamina >= 35 { winded = false }
        if isFocusing {
            focus = max(focus - 15 * dt, 0)
            if focus <= 0 { isFocusing = false }
        } else {
            focus = min(focus + 1.6 * dt, 100)
        }
    }
}
