import SwiftUI

/// Round HUD button face shared by hold and press buttons.
struct HUDButtonFace: View {
    let title: String
    let systemImage: String
    let tint: Color
    let diameter: CGFloat
    let isPressed: Bool

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: diameter * 0.28, weight: .bold))
            Text(title)
                .font(.system(size: max(10, diameter * 0.15), weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .foregroundStyle(Color.white)
        .frame(width: diameter, height: diameter)
        .background(Circle().fill(tint.opacity(isPressed ? 0.85 : 0.45)))
        .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 2))
        .scaleEffect(isPressed ? 0.92 : 1)
        .contentShape(Circle())
        .animation(.easeOut(duration: 0.08), value: isPressed)
    }
}

/// Reports `true` while a finger is down and `false` when it lifts, is
/// cancelled, or the button disappears (e.g. on a mode switch).
struct HoldButton: View {
    private let title: String
    private let systemImage: String
    private let tint: Color
    private let diameter: CGFloat
    private let onPressChange: (Bool) -> Void

    @GestureState private var isPressed = false

    init(title: String, systemImage: String, tint: Color, diameter: CGFloat = 76,
         onPressChange: @escaping (Bool) -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.diameter = diameter
        self.onPressChange = onPressChange
    }

    var body: some View {
        HUDButtonFace(title: title, systemImage: systemImage, tint: tint,
                      diameter: diameter, isPressed: isPressed)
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
    private let systemImage: String
    private let tint: Color
    private let diameter: CGFloat
    private let action: () -> Void

    @GestureState private var isPressed = false

    init(title: String, systemImage: String, tint: Color, diameter: CGFloat = 76,
         action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.diameter = diameter
        self.action = action
    }

    var body: some View {
        HUDButtonFace(title: title, systemImage: systemImage, tint: tint,
                      diameter: diameter, isPressed: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressed) { _, state, _ in state = true }
            )
            .onChange(of: isPressed) { _, pressed in
                if pressed { action() }
            }
    }
}
