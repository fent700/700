import SwiftUI
import UIKit

/// GTA-style weapon wheel.
///
/// The weapon button works two ways:
/// - **tap**: cycles unarmed → pistol → knife, as before
/// - **hold** (0.2 s, or start dragging): the wheel opens in the middle of the
///   screen and time slows; the button becomes a joystick: push your thumb
///   toward a slot to highlight it (a light haptic tick on each change) and
///   lift to equip it. Lifting near the centre keeps what you hold.
///
/// Six slots, clockwise from the top: unarmed, pistol, then empty shotgun,
/// throwable and rifle slots (dimmed, for weapons the game doesn't have yet),
/// and the knife.
final class WeaponWheelModel: ObservableObject {
    struct Slot {
        let weapon: Int?          // CharacterRig.Weapon raw value; nil = empty slot
        let name: String
        let glyph: HUDGlyph?
    }

    static let slots: [Slot] = [
        Slot(weapon: 0, name: "Unarmed", glyph: .symbol("hand.raised.fill")),
        Slot(weapon: 1, name: "Pistol", glyph: .pistol),
        Slot(weapon: nil, name: "Shotgun", glyph: nil),
        Slot(weapon: nil, name: "Throwable", glyph: nil),
        Slot(weapon: nil, name: "Rifle", glyph: nil),
        Slot(weapon: 2, name: "Knife", glyph: .knife),
    ]

    @Published var isOpen = false
    /// Highlighted slot index, nil while the thumb is near the centre.
    @Published var highlighted: Int?
}

/// The weapon button (tap to cycle, hold to open the wheel and steer it).
struct WeaponWheelButton: View {
    let glyph: HUDGlyph
    let diameter: CGFloat
    let input: InputState
    @ObservedObject var wheel: WeaponWheelModel

    @State private var pressStarted: Date?
    @State private var holdTask: Task<Void, Never>?
    private let haptics = UISelectionFeedbackGenerator()

    var body: some View {
        HUDButtonFace(title: "Weapon wheel", glyph: glyph, diameter: diameter, isPressed: pressStarted != nil)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if pressStarted == nil {
                            pressStarted = Date()
                            haptics.prepare()
                            holdTask?.cancel()
                            holdTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 200_000_000)
                                if !Task.isCancelled, pressStarted != nil { open() }
                            }
                        }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        let length = (dx * dx + dy * dy).squareRoot()
                        if !wheel.isOpen, length > 14 { open() }
                        guard wheel.isOpen else { return }
                        // Joystick: direction from where the thumb landed picks the slot.
                        let slot: Int?
                        if length < 20 {
                            slot = nil
                        } else {
                            // 0 at the top, clockwise.
                            var angle = atan2(dx, -dy)
                            if angle < 0 { angle += 2 * .pi }
                            let count = WeaponWheelModel.slots.count
                            slot = Int((angle / (2 * .pi) * CGFloat(count) + 0.5).rounded(.down)) % count
                        }
                        if slot != wheel.highlighted {
                            wheel.highlighted = slot
                            if slot != nil { haptics.selectionChanged() }
                        }
                    }
                    .onEnded { _ in
                        holdTask?.cancel()
                        holdTask = nil
                        pressStarted = nil
                        if wheel.isOpen {
                            if let index = wheel.highlighted, let weapon = WeaponWheelModel.slots[index].weapon {
                                input.selectWeapon(weapon)
                            }
                            close()
                        } else {
                            input.pressWeapon()
                        }
                    }
            )
            .onDisappear {
                holdTask?.cancel()
                pressStarted = nil
                if wheel.isOpen { close() }
            }
    }

    private func open() {
        guard !wheel.isOpen else { return }
        wheel.highlighted = nil
        wheel.isOpen = true
        input.setWeaponWheel(true)
        haptics.selectionChanged()
    }

    private func close() {
        wheel.isOpen = false
        wheel.highlighted = nil
        input.setWeaponWheel(false)
    }
}

/// The wheel itself, centred on the screen while open.
struct WeaponWheelOverlay: View {
    let highlighted: Int?
    /// Held weapon (raw), ammo for the centre readout.
    let current: Int
    let magazine: Int
    let spare: Int

    private let outer: CGFloat = 150
    private let inner: CGFloat = 70

    var body: some View {
        let slots = WeaponWheelModel.slots
        let count = slots.count
        let span = 360.0 / Double(count)
        ZStack {
            // Dim the world behind it.
            RadialGradient(colors: [Color.black.opacity(0.45), Color.black.opacity(0.15)],
                           center: .center, startRadius: 40, endRadius: 420)
                .ignoresSafeArea()

            ForEach(0..<count, id: \.self) { index in
                let slot = slots[index]
                let isHighlighted = highlighted == index
                let isHeld = slot.weapon == current
                let available = slot.weapon != nil
                let centreDegrees = Double(index) * span - 90
                let centre = Angle.degrees(centreDegrees)
                let start = Angle.degrees(centreDegrees - (span / 2 - 1.6))
                let end = Angle.degrees(centreDegrees + (span / 2 - 1.6))
                WedgeShape(start: start, end: end, inner: inner, outer: outer)
                    .fill(isHighlighted && available ? Color.white.opacity(0.9)
                          : Color.black.opacity(available ? 0.62 : 0.4))
                    .overlay(
                        WedgeShape(start: start, end: end, inner: inner, outer: outer)
                            .stroke(isHeld ? HUDPalette.health : Color.white.opacity(available ? 0.35 : 0.12),
                                    lineWidth: isHeld ? 2.5 : 1)
                    )
                    .scaleEffect(isHighlighted && available ? 1.06 : 1)
                    .animation(.easeOut(duration: 0.1), value: isHighlighted)

                let radius = (inner + outer) / 2
                let x = CGFloat(cos(centre.radians)) * radius
                let y = CGFloat(sin(centre.radians)) * radius
                Group {
                    if let glyph = slot.glyph {
                        WheelGlyph(glyph: glyph)
                            .foregroundStyle(isHighlighted ? Color.black : Color.white.opacity(0.92))
                    } else {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.22))
                    }
                }
                .offset(x: x, y: y)
            }

            // Centre: highlighted (or held) weapon and its ammo.
            VStack(spacing: 3) {
                let shown = highlighted.map { slots[$0] } ?? slots.first { $0.weapon == current }
                let shownWeapon: Int? = shown?.weapon ?? nil
                Text(shown?.name.uppercased() ?? "")
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .tracking(1.2)
                    .foregroundStyle(shownWeapon == nil ? Color.white.opacity(0.4) : Color.white)
                if shownWeapon == 1 {
                    Text("\(magazine) / \(spare)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.75))
                } else if shownWeapon == nil {
                    Text("EMPTY")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.35))
                }
            }
            .frame(width: inner * 1.7)
        }
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }
}

private struct WheelGlyph: View {
    let glyph: HUDGlyph

    var body: some View {
        switch glyph {
        case .symbol(let name):
            Image(systemName: name).font(.system(size: 24, weight: .semibold))
        case .pistol:
            PistolGlyph().frame(width: 40, height: 30)
        case .knife:
            KnifeGlyph().frame(width: 42, height: 26)
        }
    }
}

/// A ring segment between two angles (0° = +x, clockwise on screen).
private struct WedgeShape: Shape {
    let start: Angle
    let end: Angle
    let inner: CGFloat
    let outer: CGFloat

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        p.addArc(center: c, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        p.closeSubpath()
        return p
    }
}
