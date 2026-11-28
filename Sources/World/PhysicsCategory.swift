/// Physics category bit masks shared by every body in the game.
enum PhysicsCategory {
    static let world = 1 << 0
    static let player = 1 << 1
    static let vehicle = 1 << 2
    /// Pooled pedestrians (kinematic capsules). Solid to the on-foot player;
    /// vehicle impacts are resolved by `CityLifeSystem` (knockback / sidestep),
    /// so a car never dead-stops on an immovable person.
    static let pedestrian = 1 << 3
    /// Query-only volumes (bushes, palm crowns). Nothing collides with them;
    /// the camera's obstruction sweep sees them.
    static let cameraBlocker = 1 << 4

    /// Everything solid to cars and the player (not pedestrians, not camera-only volumes).
    static let all = world | player | vehicle
    /// Surfaces the on-foot player can stand on.
    static let walkable = world | vehicle
    /// What the follow camera pulls in for.
    static let cameraObstruction = world | cameraBlocker
}
