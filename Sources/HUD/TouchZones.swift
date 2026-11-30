import SwiftUI
import simd

/// Dynamic virtual thumbstick: invisible until touched, then the base fades in
/// wherever the finger lands inside this view (and fades out on release).
/// Reports a vector with x right, y up/forward, length 0 ... 1.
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

                Group {
                    Circle()
                        .fill(Color.black.opacity(0.18))
                        .overlay(Circle().stroke(Color.white.opacity(0.45), lineWidth: 2.5))
                        .frame(width: radius * 2, height: radius * 2)
                        .position(center)

                    Circle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: knobDiameter, height: knobDiameter)
                        .position(x: center.x + offset.width, y: center.y + offset.height)
                }
                .opacity(isActive ? 1 : 0)
                .animation(.easeOut(duration: isActive ? 0.08 : 0.25), value: isActive)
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
