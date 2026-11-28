import Foundation
import SceneKit

/// Blends idle / walk / sprint clips from the character's ground speed.
///
/// All clips loop continuously; only their blend weights change, so
/// transitions cross-fade smoothly. Walk and sprint playback speed follows
/// actual movement speed so feet don't slide. Runs on the render thread.
final class CharacterAnimator {
    private let clips: [LocomotionClip: [SCNAnimationPlayer]]
    private var weights: [LocomotionClip: Float] = [.idle: 1, .walk: 0, .sprint: 0]
    private let walkClipSpeed: Float
    private let sprintClipSpeed: Float

    /// Blend speed (1/s).
    var blendSharpness: Float = 10

    init(asset: CharacterAsset) {
        clips = asset.clips
        walkClipSpeed = max(asset.walkClipSpeed, 0.1)
        sprintClipSpeed = max(asset.sprintClipSpeed, 0.1)

        for (clip, players) in clips {
            for player in players {
                player.animation.repeatCount = .greatestFiniteMagnitude
                player.animation.isRemovedOnCompletion = false
                player.animation.blendInDuration = 0
                player.animation.blendOutDuration = 0
                player.blendFactor = clip == .idle ? 1 : 0
                player.play()
            }
        }
    }

    func update(groundSpeed: Float, isSprinting: Bool, isGrounded: Bool, deltaTime: Float) {
        var target: LocomotionClip = .idle
        if groundSpeed > 0.25 {
            target = isSprinting ? .sprint : .walk
        }
        target = available(target)

        let factor = smoothingFactor(blendSharpness, deltaTime)
        for clip in LocomotionClip.allCases {
            let current = weights[clip] ?? 0
            let goal: Float = clip == target ? 1 : 0
            let weight = current + (goal - current) * factor
            weights[clip] = weight

            let playbackSpeed: Float
            switch clip {
            case .idle: playbackSpeed = 1
            case .walk: playbackSpeed = clamp(groundSpeed / walkClipSpeed, 0.6 ... 1.8)
            case .sprint: playbackSpeed = clamp(groundSpeed / sprintClipSpeed, 0.7 ... 1.5)
            }

            for player in clips[clip] ?? [] {
                player.blendFactor = CGFloat(weight)
                player.speed = CGFloat(isGrounded ? playbackSpeed : playbackSpeed * 0.5)
            }
        }
    }

    /// Falls back sprint → walk → idle when a clip wasn't provided.
    private func available(_ clip: LocomotionClip) -> LocomotionClip {
        var candidate = clip
        while (clips[candidate] ?? []).isEmpty {
            switch candidate {
            case .sprint: candidate = .walk
            case .walk: candidate = .idle
            case .idle: return .idle
            }
        }
        return candidate
    }
}
