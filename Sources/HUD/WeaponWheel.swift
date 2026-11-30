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
        let category: String
        let glyph: HUDGlyph?
    }

    /// Eight tiles clockwise from the top. Empty tiles are slots for weapons
    /// the game doesn't have yet.
    static let slots: [Slot] = [
        Slot(weapon: 1, name: "Pistol", category: "Handguns", glyph: .pistol),
        Slot(weapon: nil, name: "", category: "", glyph: nil),
        Slot(weapon: 0, name: "Unarmed", category: "Fists", glyph: .symbol("hand.raised.fill")),
        Slot(weapon: nil, name: "", category: "", glyph: nil),
        Slot(weapon: nil, name: "", category: "", glyph: nil),
        Slot(weapon: nil, name: "", category: "", glyph: nil),
        Slot(weapon: nil, name: "", category: "", glyph: nil),
        Slot(weapon: 2, name: "Knife", category: "Melee", glyph: .knife),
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

/// The wheel itself: a ring of eight tiles round the middle of the screen
/// over a blurred, darkened world (the blur is the composite pass, see
/// `PlayerVision`). The highlighted tile gets a white frame, the equipped one
/// a teal glow along its foot with the ammo; the middle names the highlighted
/// (or equipped) weapon and its category. Tabs above: Weapons (Items is for
/// later, dimmed).
struct WeaponWheelOverlay: View {
    let highlighted: Int?
    /// Held weapon (raw), ammo for the readouts.
    let current: Int
    let magazine: Int
    let spare: Int

    private let tile = CGSize(width: 86, height: 54)
    private static let teal = Color(red: 0.2, green: 0.9, blue: 0.82)

    var body: some View {
        let slots = WeaponWheelModel.slots
        GeometryReader { geometry in
            let centre = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let radiusX = min(geometry.size.width * 0.2, 190)
            let radiusY = min(geometry.size.height * 0.31, 128)
            ZStack {
                // A real backdrop blur (works on every render path), darkened.
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.38)
                RadialGradient(colors: [Color.clear, Color.black.opacity(0.35)], center: .center,
                               startRadius: 120, endRadius: max(geometry.size.width, geometry.size.height) * 0.6)

                // Tabs.
                HStack(spacing: 14) {
                    tab("WEAPONS", active: true)
                    tab("ITEMS", active: false)
                }
                .position(x: centre.x, y: centre.y - radiusY - tile.height / 2 - 30)

                ForEach(0..<slots.count, id: \.self) { index in
                    let slot = slots[index]
                    let angle = Double(index) / Double(slots.count) * 2 * Double.pi - Double.pi / 2
                    tileView(slot, highlighted: highlighted == index && slot.weapon != nil,
                             equipped: slot.weapon == current)
                        .position(x: centre.x + CGFloat(cos(angle)) * radiusX,
                                  y: centre.y + CGFloat(sin(angle)) * radiusY)
                }

                // Middle: name and category.
                let shown = highlighted.flatMap { slots[$0].weapon == nil ? nil : slots[$0] }
                    ?? slots.first { $0.weapon == current }
                VStack(spacing: 3) {
                    Text((shown?.name ?? "").uppercased())
                        .font(.system(size: 15, weight: .heavy, design: .default))
                        .tracking(0.8)
                        .foregroundStyle(Color.white)
                    Text((shown?.category ?? "").uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1)
                        .foregroundStyle(Color.white.opacity(0.62))
                }
                .shadow(color: .black.opacity(0.6), radius: 3)
                .position(centre)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func tab(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(active ? Color.white : Color.white.opacity(0.35))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .overlay(alignment: .bottom) {
                Rectangle().fill(active ? Color.white : Color.clear).frame(height: 1.5)
            }
    }

    @ViewBuilder
    private func tileView(_ slot: WeaponWheelModel.Slot, highlighted: Bool, equipped: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        ZStack(alignment: .bottom) {
            shape.fill(Color(white: highlighted ? 0.22 : 0.13).opacity(slot.weapon == nil ? 0.55 : 0.82))
            if equipped {
                // Teal glow rising from the foot of the equipped tile.
                LinearGradient(colors: [WeaponWheelOverlay.teal.opacity(0.75), WeaponWheelOverlay.teal.opacity(0)],
                               startPoint: .bottom, endPoint: .top)
                    .frame(height: tile.height * 0.55)
                    .clipShape(shape)
            }
            if let glyph = slot.glyph {
                WheelGlyph(glyph: glyph)
                    .foregroundStyle(Color.white.opacity(highlighted || equipped ? 1 : 0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, slot.weapon == 1 ? 12 : 0)
            }
            if slot.weapon == 1 {
                Text("\(magazine)  \(spare)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.white)
                    .padding(.bottom, 3)
            }
        }
        .frame(width: tile.width, height: tile.height)
        .overlay(shape.strokeBorder(highlighted ? Color.white : Color.white.opacity(0.07),
                                    lineWidth: highlighted ? 2 : 1))
        .scaleEffect(highlighted ? 1.06 : 1)
        .animation(.easeOut(duration: 0.1), value: highlighted)
    }
}

private struct WheelGlyph: View {
    let glyph: HUDGlyph

    var body: some View {
        switch glyph {
        case .symbol(let name):
            Image(systemName: name).font(.system(size: 20, weight: .semibold))
        case .pistol:
            PistolGlyph().frame(width: 34, height: 24)
        case .knife:
            KnifeGlyph().frame(width: 40, height: 22)
        }
    }
}
