import SwiftUI

/// Touch controls and readouts drawn over the SceneKit viewport.
///
/// - Left ~45%: dynamic thumbstick (walk on foot, steer in a car).
/// - Rest of the screen: drag to orbit the camera 360°.
/// - Bottom right: monochrome glyph buttons, no words (Sprint / Jump and the
///   weapon switch on foot, Handbrake / Brake / Gas in a car) plus Enter / Exit
///   when available.
/// - Top left: GTA 6-style meters (health, Focus, stamina), then the debug
///   readout (FPS, clock, memory, draw calls, LOD, render path, thermal tier).
///   Top centre: speed while driving. Top right: weapon and ammo, six wanted
///   stars, police units and heat, then the radar.
///
/// GTA 6 puts the radar bottom-left; here the left half of the screen is the
/// thumbstick, so it stays top-right where a thumb never covers it. It only
/// shows while driving, and the thumbstick only while a thumb is on it.
struct HUDView: View {
    let input: InputState
    @ObservedObject var model: HUDModel
    let minimap: MinimapFeed
    let overlay: OverlayFeed
    @StateObject private var wheel = WeaponWheelModel()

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

            ScreenEffects(focusing: snapshot.focusing, hurt: snapshot.hurt,
                          lowHealth: snapshot.health <= 25 && !snapshot.wasted,
                          winded: snapshot.winded, wasted: snapshot.wasted)

            if model.loading == nil {
                // Only while wanted (a paused timeline would keep showing its last frame).
                if snapshot.wantedStars > 0 {
                    ThreatOverlay(feed: overlay, active: true)
                }
                AimOverlay(feed: overlay, aiming: snapshot.aiming, focusing: snapshot.focusing)

                VStack {
                    HStack(alignment: .top) {
                        VitalsPanel(health: snapshot.health, focus: snapshot.focus, stamina: snapshot.stamina,
                                    focusing: snapshot.focusing, winded: snapshot.winded, hurt: snapshot.hurt)
                            .padding(.top, 4)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 7) {
                            if snapshot.mode == .onFoot && snapshot.weapon != 0 {
                                WeaponAmmo(weapon: snapshot.weapon, magazine: snapshot.magazine,
                                           spare: snapshot.spareRounds, reloading: snapshot.reloading)
                            }
                            WantedPanel(stars: snapshot.wantedStars, status: snapshot.wantedStatus, heat: snapshot.heat,
                                        cars: snapshot.policeCars, helicopter: snapshot.policeHelicopter,
                                        calling: snapshot.witnessCalling)
                        }
                        .padding(.top, 2)
                        // Radar only while driving (on foot the screen stays clear).
                        if snapshot.mode == .driving {
                            MinimapView(feed: minimap, size: 124)
                                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
                        }
                    }
                    .animation(.easeInOut(duration: 0.3), value: snapshot.mode == .driving)
                    Spacer()
                }
                .padding(12)
                .allowsHitTesting(false)
                .opacity(snapshot.hudHidden ? 0 : 1)
                .animation(.easeInOut(duration: 0.6), value: snapshot.hudHidden)

                if (wheel.isOpen || snapshot.debugWheel >= 0) && snapshot.mode == .onFoot {
                    let debugSlot = snapshot.debugWheel >= 0 && snapshot.debugWheel < WeaponWheelModel.slots.count
                        ? snapshot.debugWheel : nil
                    WeaponWheelOverlay(highlighted: wheel.isOpen ? wheel.highlighted : debugSlot,
                                       current: snapshot.weapon, magazine: snapshot.magazine,
                                       spare: snapshot.spareRounds)
                }

                if let lockpick = snapshot.lockpick {
                    LockpickGauge(progress: lockpick).offset(y: 46)
                }
                if snapshot.arrest > 0 && !snapshot.busted {
                    ArrestRing(progress: snapshot.arrest).offset(y: -70)
                }
                if snapshot.wasted && !snapshot.hudHidden {
                    EndCard(title: "wasted", color: HUDPalette.lethal)
                } else if snapshot.busted {
                    EndCard(title: "busted", color: .white)
                }
            }

            // Debug readout: its own layer so it can take a tap (collapse / expand).
            VStack {
                HStack {
                    DebugReadout(snapshot: snapshot, renderLabel: model.renderLabel)
                    Spacer()
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 62)
            .opacity(snapshot.hudHidden ? 0 : 1)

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
                    ActionCluster(mode: snapshot.mode, interactPrompt: snapshot.interactPrompt,
                                  weapon: snapshot.weapon, hasWeapons: snapshot.hasWeapons, input: input,
                                  wheel: wheel, wrecked: snapshot.carWrecked)
                }
            }
            .padding(.trailing, 20)
            .padding(.bottom, 16)
            // Hidden during the fade and the wake-up shot; touches still reach the
            // thumbstick / camera zones underneath, which is what ends the shot.
            .opacity(snapshot.hudHidden ? 0 : 1)
            .allowsHitTesting(!snapshot.hudHidden)
            .animation(.easeInOut(duration: 0.6), value: snapshot.hudHidden)

            // Cinematic letterbox for the wake-up shot.
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    Color.black.frame(height: geometry.size.height * 0.085)
                    Spacer()
                    Color.black.frame(height: geometry.size.height * 0.085)
                }
                .offset(y: 0)
                .opacity(snapshot.cinematic ? 1 : 0)
                .animation(.easeInOut(duration: 0.9), value: snapshot.cinematic)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            if let loading = model.loading {
                LoadingOverlay(status: loading)
            }
        }
    }
}

/// Mode-dependent buttons in the bottom-right corner: monochrome glyphs only
/// (see `HUDButtonFace`), arranged in a loose arc round the thumb.
private struct ActionCluster: View {
    let mode: ControlMode
    let interactPrompt: String?
    let weapon: Int
    let hasWeapons: Bool
    let input: InputState
    let wheel: WeaponWheelModel
    /// Flipped car: the pedals fade away.
    let wrecked: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 14) {
            HStack(spacing: 14) {
                PressButton(title: "Focus", glyph: .symbol("eye.fill"), diameter: 54) {
                    input.pressFocus()
                }
                if mode == .onFoot, hasWeapons {
                    // Tap: next weapon. Hold: the weapon wheel (drag to pick, lift to equip).
                    WeaponWheelButton(glyph: weaponGlyph, diameter: 60, input: input, wheel: wheel)
                }
                if let interactPrompt {
                    PressButton(title: interactPrompt, glyph: .symbol(interactSymbol(interactPrompt)), diameter: 64) {
                        input.pressInteract()
                    }
                }
            }

            switch mode {
            case .onFoot:
                HStack(alignment: .bottom, spacing: 16) {
                    HoldButton(title: weapon == 1 ? "Aim and fire" : "Attack", glyph: attackGlyph, diameter: 70) {
                        input.setAttack($0)
                    }
                    HoldButton(title: "Sprint", glyph: .symbol("figure.run"), diameter: 70) {
                        input.setSprint($0)
                    }
                    PressButton(title: "Jump", glyph: .symbol("arrow.up"), diameter: 84) {
                        input.pressJump()
                    }
                }
            case .driving:
                HStack(alignment: .bottom, spacing: 14) {
                    HoldButton(title: "Handbrake", glyph: .symbol("exclamationmark.brakesignal"), diameter: 66) {
                        input.setHandbrake($0)
                    }
                    HoldButton(title: "Brake", glyph: .symbol("arrowtriangle.down.fill"), diameter: 76) {
                        input.setBrake($0)
                    }
                    HoldButton(title: "Gas", glyph: .symbol("arrowtriangle.up.fill"), diameter: 90) {
                        input.setGas($0)
                    }
                }
                .opacity(wrecked ? 0 : 1)
                .allowsHitTesting(!wrecked)
                .animation(.easeInOut(duration: 0.6), value: wrecked)
            }
        }
    }

    private func interactSymbol(_ prompt: String) -> String {
        switch prompt {
        case "Exit": return "figure.walk"
        case "Break in": return "lock.open.fill"
        case "Jack": return "figure.wrestling"
        default: return "car.fill"
        }
    }

    private var attackGlyph: HUDGlyph {
        switch weapon {
        case 1: return .symbol("scope")
        case 2: return .knife
        default: return .symbol("figure.boxing")
        }
    }

    private var weaponGlyph: HUDGlyph {
        switch weapon {
        case 1: return .pistol
        case 2: return .knife
        default: return .symbol("hand.raised.fill")
        }
    }
}

/// Top-left diagnostics in a dark translucent pill. Tap to collapse it to just
/// FPS and the clock (or expand it again); the choice is remembered.
private struct DebugReadout: View {
    let snapshot: HUDSnapshot
    let renderLabel: String
    @AppStorage("gda.hud.debugExpanded") private var expanded = true

    private var healthy: Bool { snapshot.fps >= GameConfig.targetFramesPerSecond - 2 }

    var body: some View {
        Group {
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    header
                    Text("MEM \(snapshot.memoryMB) MB")
                    if snapshot.cityDrawCalls > 0 {
                        Text("CITY DC \(snapshot.visibleDrawCalls) drawn / ~\(snapshot.cityDrawCalls) total")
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
                .foregroundStyle(Color.white.opacity(0.88))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(pill(cornerRadius: 14))
            } else {
                header
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(pill(cornerRadius: 13))
            }
        }
        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(expanded ? "Hide debug readout" : "Show debug readout")
    }

    /// FPS (green when on target, orange when not) and the game clock.
    private var header: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(healthy ? Color.green : Color.orange)
                .frame(width: 6, height: 6)
            Text("FPS \(snapshot.fps)")
                .foregroundStyle(healthy ? Color.green : Color.orange)
            Text(snapshot.clock)
                .foregroundStyle(Color.white.opacity(0.88))
        }
    }

    private func pill(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.black.opacity(0.5))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
            )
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
                    .tint(Color.white)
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
