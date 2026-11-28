import SwiftUI

/// Touch controls and readouts drawn over the SceneKit viewport.
///
/// - Left ~45%: dynamic thumbstick (walk on foot, steer in a car).
/// - Rest of the screen: drag to orbit the camera 360°.
/// - Bottom right: context buttons (Sprint/Jump on foot, Handbrake/Brake/Gas
///   in a car) plus Enter/Exit when available.
/// - Top left: FPS, clock, memory, draw calls, LOD levels, render path, thermal tier.
///   Top centre: speed while driving. Top right: minimap.
struct HUDView: View {
    let input: InputState
    @ObservedObject var model: HUDModel
    let minimap: MinimapFeed

    var body: some View {
        let snapshot = model.snapshot

        ZStack {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    VirtualThumbstick { input.setMove($0) }
                        .frame(width: geometry.size.width * 0.45)
                    CameraDragZone { input.addLook($0) }
                }
            }
            .ignoresSafeArea()

            VStack {
                HStack(alignment: .top) {
                    DebugReadout(snapshot: snapshot, renderLabel: model.renderLabel)
                    Spacer()
                    if model.loading == nil {
                        MinimapView(feed: minimap)
                    }
                }
                Spacer()
            }
            .padding(12)
            .allowsHitTesting(false)

            if snapshot.mode == .driving {
                VStack {
                    Speedometer(kmh: snapshot.speedKmh)
                    Spacer()
                }
                .padding(.top, 12)
                .allowsHitTesting(false)
            }

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    ActionCluster(mode: snapshot.mode, interactPrompt: snapshot.interactPrompt, input: input)
                }
            }
            .padding(.trailing, 20)
            .padding(.bottom, 16)

            if let loading = model.loading {
                LoadingOverlay(status: loading)
            }
        }
    }
}

/// Mode-dependent buttons in the bottom-right corner.
private struct ActionCluster: View {
    let mode: ControlMode
    let interactPrompt: String?
    let input: InputState

    var body: some View {
        VStack(alignment: .trailing, spacing: 14) {
            if let interactPrompt {
                PressButton(title: interactPrompt,
                            systemImage: mode == .driving ? "figure.walk" : "car.fill",
                            tint: .yellow, diameter: 72) {
                    input.pressInteract()
                }
            }

            switch mode {
            case .onFoot:
                HStack(alignment: .bottom, spacing: 16) {
                    HoldButton(title: "Sprint", systemImage: "figure.run", tint: .blue, diameter: 72) {
                        input.setSprint($0)
                    }
                    PressButton(title: "Jump", systemImage: "arrow.up", tint: .green, diameter: 84) {
                        input.pressJump()
                    }
                }
            case .driving:
                HStack(alignment: .bottom, spacing: 14) {
                    HoldButton(title: "Handbrake", systemImage: "exclamationmark.circle", tint: .orange, diameter: 70) {
                        input.setHandbrake($0)
                    }
                    HoldButton(title: "Brake", systemImage: "arrow.down", tint: .red, diameter: 78) {
                        input.setBrake($0)
                    }
                    HoldButton(title: "Gas", systemImage: "arrow.up", tint: .green, diameter: 92) {
                        input.setGas($0)
                    }
                }
            }
        }
    }
}

private struct DebugReadout: View {
    let snapshot: HUDSnapshot
    let renderLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("FPS \(snapshot.fps)  \(snapshot.clock)")
            Text("MEM \(snapshot.memoryMB) MB")
            if snapshot.cityDrawCalls > 0 {
                Text("CITY DC ~\(snapshot.cityDrawCalls) (full detail)")
            }
            if snapshot.lodHigh + snapshot.lodMid + snapshot.lodFar > 0 {
                Text("LOD H\(snapshot.lodHigh) M\(snapshot.lodMid) F\(snapshot.lodFar) C\(snapshot.lodCulled)")
            }
            if !renderLabel.isEmpty {
                Text(renderLabel)
            }
            if !snapshot.performance.isEmpty {
                Text(snapshot.performance)
            }
        }
        .font(.system(size: 12, weight: .semibold, design: .monospaced))
        .foregroundStyle(snapshot.fps >= GameConfig.targetFramesPerSecond - 2 ? Color.green : Color.orange)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.45)))
    }
}

private struct Speedometer: View {
    let kmh: Int

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            Text("\(kmh)")
                .font(.system(size: 34, weight: .heavy, design: .rounded))
                .monospacedDigit()
            Text("km/h")
                .font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.45)))
    }
}

/// Full-screen loading screen shown while `AssetLoader` runs. Blocks touches.
private struct LoadingOverlay: View {
    let status: LoadingStatus

    var body: some View {
        ZStack {
            Color.black.opacity(0.85)
            VStack(spacing: 14) {
                Text("GRAND DYLAN AUTO VI")
                    .font(.system(size: 30, weight: .black, design: .rounded))
                    .foregroundStyle(Color.white)
                ProgressView(value: min(max(status.progress, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(Color.orange)
                    .frame(width: 280)
                Text(status.message)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 320)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
    }
}
