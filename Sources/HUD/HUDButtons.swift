import SwiftUI

/// What a HUD button shows: an SF Symbol, or one of the drawn weapon silhouettes.
enum HUDGlyph: Equatable {
    case symbol(String)
    case pistol
    case knife
}

/// Rockstar-style touch button: a translucent dark disc with a thin white
/// rim and a white glyph. Monochrome, no words. The title is only the
/// VoiceOver label. Pressed: the disc darkens, the rim brightens, it dips.
struct HUDButtonFace: View {
    let title: String
    let glyph: HUDGlyph
    let diameter: CGFloat
    let isPressed: Bool

    var body: some View {
        ZStack {
            // Faint at rest so the city shows through; brightens when pressed.
            Circle()
                .fill(Color.black.opacity(isPressed ? 0.42 : 0.2))
            Circle()
                .fill(Color.white.opacity(isPressed ? 0.12 : 0))
            Circle()
                .strokeBorder(Color.white.opacity(isPressed ? 0.85 : 0.38), lineWidth: 1.5)
            glyphView
                .foregroundStyle(Color.white.opacity(isPressed ? 0.95 : 0.66))
                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
        }
        .frame(width: diameter, height: diameter)
        .scaleEffect(isPressed ? 0.92 : 1)
        .contentShape(Circle())
        .animation(.easeOut(duration: 0.08), value: isPressed)
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private var glyphView: some View {
        switch glyph {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: diameter * 0.36, weight: .semibold))
        case .pistol:
            PistolGlyph()
                .frame(width: diameter * 0.52, height: diameter * 0.4)
        case .knife:
            KnifeGlyph()
                .frame(width: diameter * 0.56, height: diameter * 0.34)
        }
    }
}

/// Side-on pistol silhouette (muzzle to the right).
struct PistolGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        p.move(to: pt(0.02, 0.08))
        p.addLine(to: pt(0.98, 0.08))                 // top of the slide
        p.addLine(to: pt(0.98, 0.36))
        p.addLine(to: pt(0.44, 0.36))                 // under the slide
        p.addLine(to: pt(0.42, 0.5))                  // trigger guard front
        p.addQuadCurve(to: pt(0.3, 0.5), control: pt(0.37, 0.64))
        p.addLine(to: pt(0.3, 0.42))
        p.addLine(to: pt(0.26, 0.42))
        p.addLine(to: pt(0.22, 0.96))                 // grip front
        p.addLine(to: pt(0.04, 0.96))
        p.addLine(to: pt(0.1, 0.4))                   // grip back
        p.addLine(to: pt(0.02, 0.36))
        p.closeSubpath()
        return p
    }
}

/// Fighting knife silhouette (point to the right).
struct KnifeGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        // Blade with a clip point.
        p.move(to: pt(0.42, 0.3))
        p.addLine(to: pt(0.86, 0.3))
        p.addLine(to: pt(1.0, 0.5))
        p.addQuadCurve(to: pt(0.42, 0.66), control: pt(0.8, 0.68))
        p.closeSubpath()
        // Guard.
        p.addRoundedRect(in: CGRect(x: rect.minX + 0.36 * w, y: rect.minY + 0.1 * h, width: 0.06 * w, height: 0.78 * h),
                         cornerSize: CGSize(width: 2, height: 2))
        // Handle.
        p.addRoundedRect(in: CGRect(x: rect.minX + 0.02 * w, y: rect.minY + 0.3 * h, width: 0.33 * w, height: 0.38 * h),
                         cornerSize: CGSize(width: 0.08 * h, height: 0.08 * h))
        return p
    }
}

/// Reports `true` while a finger is down and `false` when it lifts, is
/// cancelled, or the button disappears (e.g. on a mode switch).
struct HoldButton: View {
    private let title: String
    private let glyph: HUDGlyph
    private let diameter: CGFloat
    private let onPressChange: (Bool) -> Void

    @GestureState private var isPressed = false

    init(title: String, glyph: HUDGlyph, diameter: CGFloat = 76, onPressChange: @escaping (Bool) -> Void) {
        self.title = title
        self.glyph = glyph
        self.diameter = diameter
        self.onPressChange = onPressChange
    }

    var body: some View {
        HUDButtonFace(title: title, glyph: glyph, diameter: diameter, isPressed: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressed) { _, state, _ in state = true }
            )
            .onChange(of: isPressed) { _, pressed in onPressChange(pressed) }
            .onDisappear { onPressChange(false) }
    }
}

/// Fires `action` the moment a finger touches down (snappier than tap-on-release).
struct PressButton: View {
    private let title: String
    private let glyph: HUDGlyph
    private let diameter: CGFloat
    private let action: () -> Void

    @GestureState private var isPressed = false

    init(title: String, glyph: HUDGlyph, diameter: CGFloat = 76, action: @escaping () -> Void) {
        self.title = title
        self.glyph = glyph
        self.diameter = diameter
        self.action = action
    }

    var body: some View {
        HUDButtonFace(title: title, glyph: glyph, diameter: diameter, isPressed: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressed) { _, state, _ in state = true }
            )
            .onChange(of: isPressed) { _, pressed in
                if pressed { action() }
            }
    }
}
