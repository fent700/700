import Combine
import Foundation

enum ControlMode: Equatable {
    case onFoot
    case driving
}

/// Everything the HUD displays, produced by the game loop each frame.
struct HUDSnapshot: Equatable {
    var mode: ControlMode = .onFoot
    /// Context button label ("Enter" / "Exit"), nil to hide it.
    var interactPrompt: String? = nil
    /// Held weapon (`CharacterRig.Weapon` raw value) and whether any can be held.
    var weapon: Int = 0
    var hasWeapons = false
    /// Wanted level 0 … 6 and its state (`WantedSystem.Status` raw value:
    /// 0 clear, 1 reported — hollow stars, 2 seen — solid, 3 searching —
    /// flashing, 4 cooling — red).
    var wantedStars: Int = 0
    var wantedStatus: Int = 0
    /// `WantedSystem.Heat` bits: 1 face, 2 vehicle, 4 weapon.
    var heat: Int = 0
    /// Police units on the job (the icons under the stars).
    var policeCars: Int = 0
    var policeHelicopter = false
    /// A witness is on the phone to the police.
    var witnessCalling = false
    /// Just arrested / killed (banners).
    var busted = false
    var wasted = false
    /// Meters, 0 … 100, as on GTA 6's top-left HUD.
    var health: Int = 100
    var stamina: Int = 100
    var focus: Int = 100
    var focusing = false
    var winded = false
    /// Hurt in the last half second (red flash).
    var hurt = false
    /// Pistol rounds: magazine / spare, and reloading.
    var magazine: Int = 17
    var spareRounds: Int = 85
    var reloading = false
    /// Slim jim progress (the pink gauge), nil when not breaking in.
    var lockpick: Int? = nil
    /// Hands up: arrest progress 0 … 100.
    var arrest: Int = 0
    /// Pistol raised: show the reticle.
    var aiming = false
    var speedKmh: Int = 0
    var fps: Int = 0
    var memoryMB: Int = 0
    /// Estimated draw calls for the batched city at full detail (0 if no city loaded).
    var cityDrawCalls: Int = 0
    /// Draw calls actually submitted this frame for visible city chunks and LOD entities.
    var visibleDrawCalls: Int = 0
    /// LOD entities currently at high / mid / far detail.
    var lodHigh: Int = 0
    var lodMid: Int = 0
    var lodFar: Int = 0
    /// Chunks, LOD entities and pedestrians hidden by distance / frustum culling.
    var lodCulled: Int = 0
    /// Game clock, "HH:MM".
    var clock: String = ""
    /// Thermal state, performance tier and city-life counts.
    var performance: String = ""
    /// The car is on its roof / side: pedals fade out, only Exit is left.
    var carWrecked = false
    /// Fading to black / the wake-up shot: HUD hidden, letterbox bars.
    var hudHidden = false
    var cinematic = false
    /// Screenshot tour: show the weapon wheel (-1 closed, 0…5 highlighted slot, 6 open).
    var debugWheel: Int = -1
}

struct LoadingStatus: Equatable {
    var progress: Double
    var message: String
}

/// Observable HUD state. The `publish` / `setLoading` methods may be called
/// from any thread; updates are applied on the main thread.
///
/// `@unchecked Sendable`: all mutation happens on the main queue.
final class HUDModel: ObservableObject, @unchecked Sendable {
    @Published private(set) var snapshot = HUDSnapshot()
    /// Non-nil while assets are loading; the HUD shows a loading screen.
    @Published private(set) var loading: LoadingStatus? = LoadingStatus(progress: 0, message: "Starting…")
    /// Which render path is active, e.g. "MetalFX 80% 2098×965 → 2622×1206".
    @Published private(set) var renderLabel: String = ""

    func publish(_ newSnapshot: HUDSnapshot) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.snapshot != newSnapshot else { return }
            self.snapshot = newSnapshot
        }
    }

    func setRenderLabel(_ label: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.renderLabel != label else { return }
            self.renderLabel = label
        }
    }

    func setLoading(_ status: LoadingStatus?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.loading != status else { return }
            self.loading = status
        }
    }
}
