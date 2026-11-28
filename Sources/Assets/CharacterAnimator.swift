import Foundation
import SceneKit

/// Velocity-matched locomotion blending: Idle → Walk → Jog → Sprint as a 1D
/// blend space over ground speed.
///
/// - Every provided clip loops continuously; only blend weights change, so
///   transitions are cross-fades. Missing clips drop out of the blend space
///   (the neighbours stretch to cover the gap).
/// - Target weights interpolate between the two clips whose authored speeds
///   bracket the current ground speed (e.g. 2.5 m/s ≈ half walk, half jog).
/// - Dynamic transition times: blending into a faster gait takes ~0.15 s, easing
///   back down ~0.3 s, and a full stop from a sprint ~0.4 s, so starts are
///   responsive and stops look weighty.
/// - Each clip plays at ground speed ÷ its authored speed (clamped), so feet
///   don't slide; in the air everything slows down.
///
/// Fixed-size arrays only: no allocations per frame. Runs on the render thread.
final class CharacterAnimator {
    private let players: [[SCNAnimationPlayer]]          // by LocomotionClip.index
    private let clipSpeeds: [Float]                       // authored ground speed per clip
    /// Clips that exist, slowest first.
    private let available: [Int]
    private var weights: [Float] = [1, 0, 0, 0]
    private var targets: [Float] = [1, 0, 0, 0]
    private var previousSpeed: Float = 0

    init(asset: CharacterAsset) {
        var byIndex: [[SCNAnimationPlayer]] = [[], [], [], []]
        for (clip, list) in asset.clips { byIndex[clip.index] = list }
        players = byIndex
        clipSpeeds = [0, max(asset.walkClipSpeed, 0.1), max(asset.jogClipSpeed, 0.1), max(asset.sprintClipSpeed, 0.1)]
        available = (0..<4).filter { !byIndex[$0].isEmpty }

        for (index, list) in byIndex.enumerated() {
            for player in list {
                player.animation.repeatCount = .greatestFiniteMagnitude
                player.animation.isRemovedOnCompletion = false
                player.animation.blendInDuration = 0
                player.animation.blendOutDuration = 0
                player.blendFactor = index == 0 ? 1 : 0
                player.play()
            }
        }
    }

    func update(groundSpeed: Float, isSprinting: Bool, isGrounded: Bool, deltaTime: Float) {
        guard !available.isEmpty else { return }
        let speed = max(groundSpeed, 0)
        computeTargets(speed: speed)

        // Faster gaits blend in quickly; slowing down (and especially stopping
        // from a run) blends more slowly.
        let decelerating = speed < previousSpeed - 0.02
        previousSpeed = speed
        for index in 0..<4 {
            let rising = targets[index] > weights[index]
            let duration: Float
            if rising {
                duration = index == 0 && decelerating ? 0.4 : 0.15
            } else {
                duration = decelerating ? 0.3 : 0.18
            }
            weights[index] += (targets[index] - weights[index]) * smoothingFactor(3 / duration, deltaTime)

            let playback: Float = index == 0 ? 1 : clamp(speed / clipSpeeds[index], 0.5 ... 1.8)
            let rate = isGrounded ? playback : playback * 0.5
            for player in players[index] {
                player.blendFactor = CGFloat(weights[index])
                player.speed = CGFloat(rate)
            }
        }
    }

    /// 1D blend space: weight 1 split between the two available clips bracketing `speed`.
    private func computeTargets(speed: Float) {
        for index in 0..<4 { targets[index] = 0 }
        let first = available[0]
        let last = available[available.count - 1]
        if speed <= clipSpeeds[first] || available.count == 1 {
            targets[first] = 1
            return
        }
        if speed >= clipSpeeds[last] {
            targets[last] = 1
            return
        }
        for k in 0..<(available.count - 1) {
            let a = available[k], b = available[k + 1]
            let lower = clipSpeeds[a], upper = clipSpeeds[b]
            if speed >= lower && speed <= upper {
                let t = (speed - lower) / max(upper - lower, 0.01)
                targets[a] = 1 - t
                targets[b] = t
                return
            }
        }
        targets[last] = 1
    }
}
