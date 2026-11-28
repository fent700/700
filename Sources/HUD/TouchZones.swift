import SwiftUI
import simd

/// Dynamic virtual thumbstick: the base appears wherever the finger lands
/// inside this view. Reports a vector with x right, y up/forward, length 0 ... 1.
struct VirtualThumbstick: View {
    private let radius: CGFloat
    private let knobDiameter: CGFloat
    private let onMove: (SIMD2<Float>) -> Void

    private struct StickState: Equatable {
        var origin: CGPoint
        var offset: CGSize
    }

    /// Resets to nil automatically when the touch ends or is cancelled.
    @GestureState private var stick: StickState? = nil

    init(radius: CGFloat = 64, knobDiameter: CGFloat = 58, onMove: @escaping (SIMD2<Float>) -> Void) {
        self.radius = radius
        self.knobDiameter = knobDiameter
        self.onMove = onMove
    }

    var body: some View {
        GeometryReader { geometry in
            let restingCenter = CGPoint(x: min(150, geometry.size.width * 0.4),
                                        y: max(radius + 20, geometry.size.height - 140))
            let center = stick?.origin ?? restingCenter
            let offset = stick?.offset ?? .zero
            let isActive = stick != nil

            ZStack {
                Color.clear
                    .contentShape(Rectangle())

                Circle()
                    .fill(Color.black.opacity(isActive ? 0.25 : 0.12))
                    .overlay(Circle().stroke(Color.white.opacity(isActive ? 0.7 : 0.3), lineWidth: 3))
                    .frame(width: radius * 2, height: radius * 2)
                    .position(center)

                Circle()
                    .fill(Color.white.opacity(isActive ? 0.85 : 0.35))
                    .frame(width: knobDiameter, height: knobDiameter)
                    .position(x: center.x + offset.width, y: center.y + offset.height)
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($stick) { value, state, _ in
                        let origin = state?.origin ?? value.startLocation
                        var dx = value.location.x - origin.x
                        var dy = value.location.y - origin.y
                        let length = (dx * dx + dy * dy).squareRoot()
                        if length > radius {
                            dx *= radius / length
                            dy *= radius / length
                        }
                        state = StickState(origin: origin, offset: CGSize(width: dx, height: dy))
                    }
            )
            .onChange(of: stick) { _, newValue in
                guard let newValue else {
                    onMove(.zero)
                    return
                }
                onMove(SIMD2<Float>(Float(newValue.offset.width / radius),
                                    Float(-newValue.offset.height / radius)))
            }
        }
    }
}

/// Full-area drag zone for orbiting the camera. Reports per-event deltas in points.
struct CameraDragZone: View {
    private let onDrag: (SIMD2<Float>) -> Void

    @GestureState private var lastTranslation: CGSize = .zero

    init(onDrag: @escaping (SIMD2<Float>) -> Void) {
        self.onDrag = onDrag
    }

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($lastTranslation) { value, last, _ in
                        let dx = value.translation.width - last.width
                        let dy = value.translation.height - last.height
                        last = value.translation
                        onDrag(SIMD2<Float>(Float(dx), Float(dy)))
                    }
            )
    }
}
