/// Physics category bit masks shared by every body in the game.
enum PhysicsCategory {
    static let world = 1 << 0
    static let player = 1 << 1
    static let vehicle = 1 << 2

    static let all = world | player | vehicle
    /// Surfaces the on-foot player can stand on.
    static let walkable = world | vehicle
}
