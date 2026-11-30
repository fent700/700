import SwiftUI

// GTA 6-style HUD pieces (after the trailer / leaked-build HUD): thin stacked
// meters top-left (health, Focus, stamina), the weapon and ammo, six wanted
// stars with the police units and heat icons top-right, white bracket
// reticle with red / yellow X hit markers, Focus target markers, the pink
// lock-picking gauge, screen-edge effects, and the WASTED / BUSTED cards.

enum HUDPalette {
    static let health = Color(red: 1.0, green: 0.36, blue: 0.56)
    static let focus = Color(red: 0.64, green: 0.43, blue: 1.0)
    static let stamina = Color(red: 0.9, green: 0.96, blue: 1.0)
    static let lethal = Color(red: 1.0, green: 0.2, blue: 0.22)
    static let nonLethal = Color(red: 1.0, green: 0.83, blue: 0.18)
    static let heat = Color(red: 0.86, green: 0.1, blue: 0.16)
    static let lockpick = Color(red: 1.0, green: 0.42, blue: 0.68)
}

/// Alternates `on` every half `period` while `active` (a cheap periodic
/// timeline, so it starts and stops with `active`, unlike a repeat-forever
/// animation started once on appear).
struct Blinker<Content: View>: View {
    let active: Bool
    var period: Double = 0.8
    @ViewBuilder let content: (_ on: Bool) -> Content

    var body: some View {
        if active {
            TimelineView(.periodic(from: .now, by: period / 2)) { context in
                content(Int(context.date.timeIntervalSinceReferenceDate / (period / 2)) % 2 == 0)
            }
        } else {
            content(true)
        }
    }
}

// MARK: - Meters (top-left)

struct VitalsPanel: View {
    let health: Int
    let focus: Int
    let stamina: Int
    let focusing: Bool
    let winded: Bool
    let hurt: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            meter(icon: "heart.fill", value: health, color: HUDPalette.health, divider: 0.5,
                  flash: hurt || health <= 25)
            meter(icon: "eye.fill", value: focus, color: HUDPalette.focus, divider: nil, flash: false,
                  glow: focusing)
            meter(icon: "bolt.fill", value: stamina,
                  color: winded ? Color(red: 1, green: 0.55, blue: 0.3) : HUDPalette.stamina,
                  divider: nil, flash: winded)
        }
        .shadow(color: .black.opacity(0.55), radius: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Health \(health), Focus \(focus), stamina \(stamina)")
    }

    private func meter(icon: String, value: Int, color: Color, divider: Double?, flash: Bool,
                       glow: Bool = false) -> some View {
        Blinker(active: flash, period: 0.7) { on in
            meterRow(icon: icon, value: value, color: color, divider: divider, glow: glow)
                .opacity(on ? 1 : 0.4)
        }
    }

    private func meterRow(icon: String, value: Int, color: Color, divider: Double?, glow: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 13)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.black.opacity(0.5))
                    Capsule().fill(color.opacity(0.22))
                    Capsule()
                        .fill(color)
                        .frame(width: max(width * CGFloat(min(max(value, 0), 100)) / 100, value > 0 ? 3 : 0))
                        .animation(.linear(duration: 0.18), value: value)
                    if let divider {
                        Rectangle()
                            .fill(Color.black.opacity(0.75))
                            .frame(width: 1.5)
                            .offset(x: width * divider)
                    }
                }
            }
            .frame(width: 148, height: 5)
            .overlay(Capsule().stroke(Color.black.opacity(0.6), lineWidth: 0.75))
            .shadow(color: glow ? color.opacity(0.95) : .clear, radius: glow ? 5 : 0)
        }
    }
}

// MARK: - Weapon, wanted level, police (top-right, left of the radar)

struct WeaponAmmo: View {
    let weapon: Int
    let magazine: Int
    let spare: Int
    let reloading: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if weapon == 1 {
                Text(reloading ? "– –/\(spare)" : "\(magazine)/\(spare)")
                    .font(.system(size: 17, weight: .heavy, design: .rounded).width(.condensed))
                    .monospacedDigit()
                    .foregroundStyle(magazine == 0 && !reloading ? HUDPalette.lethal : Color.white)
            }
            Group {
                switch weapon {
                case 1: PistolGlyph().frame(width: 40, height: 26)
                case 2: KnifeGlyph().frame(width: 44, height: 24)
                default: Image(systemName: "hand.raised.fill").font(.system(size: 20, weight: .semibold))
                }
            }
            .foregroundStyle(Color.white)
        }
        .shadow(color: .black.opacity(0.8), radius: 2)
    }
}

/// Six stars. Hollow = reported (no description yet), solid white = seen,
/// flashing = police searching your last known position, red = you got
/// away but the area is still hot.
struct WantedPanel: View {
    let stars: Int
    let status: Int
    let heat: Int
    let cars: Int
    let helicopter: Bool
    let calling: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 4) {
                if calling { WitnessIcon() }
                if stars > 0 {
                    // Searching: the stars flash between solid and hollow.
                    Blinker(active: status == 3, period: 0.9) { on in
                        HStack(spacing: 4) {
                            ForEach(0..<6, id: \.self) { k in
                                star(k, hollow: status == 1 || (status == 3 && !on))
                            }
                        }
                    }
                }
            }
            if stars > 0 && (cars > 0 || helicopter || heat != 0) {
                HStack(spacing: 5) {
                    ForEach(0..<min(cars, 6), id: \.self) { _ in
                        Image(systemName: "car.side.fill").font(.system(size: 11, weight: .bold))
                    }
                    if helicopter { HelicopterGlyph().frame(width: 20, height: 12) }
                    if heat & 1 != 0 { heatIcon("person.fill") }
                    if heat & 2 != 0 { heatIcon("car.fill") }
                    if heat & 4 != 0 { heatIcon(nil) }
                }
                .foregroundStyle(Color.white)
            }
        }
        .shadow(color: .black.opacity(0.75), radius: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Wanted level \(stars) of 6")
    }

    @ViewBuilder private func star(_ k: Int, hollow: Bool) -> some View {
        let lit = k < stars
        let red = status == 4
        Image(systemName: lit && !hollow ? "star.fill" : "star")
            .font(.system(size: 15, weight: .heavy))
            .foregroundStyle(lit ? (red ? HUDPalette.lethal : Color.white) : Color.white.opacity(0.22))
    }

    /// GTA 6 heat: what the police know (your face, the car, the gun), in red circles.
    private func heatIcon(_ symbol: String?) -> some View {
        ZStack {
            Circle().fill(HUDPalette.heat)
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            } else {
                PistolGlyph().frame(width: 12, height: 8)
            }
        }
        .frame(width: 19, height: 19)
        .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1))
    }
}

private struct WitnessIcon: View {
    @State private var pulse = false
    var body: some View {
        Image(systemName: "phone.fill")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.black)
            .frame(width: 19, height: 19)
            .background(Circle().fill(Color.white))
            .scaleEffect(pulse ? 1.12 : 0.92)
            .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
    }
}

struct HelicopterGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        p.addRoundedRect(in: CGRect(x: rect.minX + 0.08 * w, y: rect.minY + 0.38 * h, width: 0.42 * w, height: 0.42 * h),
                         cornerSize: CGSize(width: 0.2 * h, height: 0.2 * h))
        p.addRect(CGRect(x: rect.minX + 0.45 * w, y: rect.minY + 0.52 * h, width: 0.48 * w, height: 0.1 * h))
        p.addRect(CGRect(x: rect.minX + 0.86 * w, y: rect.minY + 0.32 * h, width: 0.08 * w, height: 0.32 * h))
        p.addRect(CGRect(x: rect.minX, y: rect.minY + 0.12 * h, width: 0.6 * w, height: 0.08 * h))
        p.addRect(CGRect(x: rect.minX + 0.27 * w, y: rect.minY + 0.12 * h, width: 0.05 * w, height: 0.3 * h))
        p.addRect(CGRect(x: rect.minX + 0.1 * w, y: rect.minY + 0.9 * h, width: 0.4 * w, height: 0.07 * h))
        return p
    }
}

// MARK: - Reticle, hit markers and Focus markers (per frame)

/// Drawn from `OverlayFeed` on a display-linked timeline, only while aiming or in Focus.
struct AimOverlay: View {
    let feed: OverlayFeed
    let aiming: Bool
    let focusing: Bool
    @State private var scratch = OverlayScratch()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !(aiming || focusing))) { timeline in
            // The canvas must read the timeline's date: otherwise SwiftUI sees an
            // unchanged view each tick and never redraws, so markers froze where
            // they were when Focus started.
            let tick = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                _ = tick
                feed.read(into: &scratch.snapshot)
                draw(scratch.snapshot, in: &context, size: size)
            }
            .id(Int(tick * 30))
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func draw(_ snapshot: OverlayFeed.Snapshot, in context: inout GraphicsContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        if focusing {
            for marker in snapshot.markers {
                let p = CGPoint(x: CGFloat(marker.x) * size.width, y: CGFloat(marker.y) * size.height)
                let scale = CGFloat(max(0.6, min(1.25, 14 / max(marker.distance, 1))))
                let color: Color = marker.kind == .lethal ? HUDPalette.lethal : HUDPalette.nonLethal
                let r = (marker.selected ? 9 : 6) * scale
                switch marker.kind {
                case .lethal:
                    let ring = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                    context.stroke(ring, with: .color(.black.opacity(0.6)), lineWidth: 3.5)
                    context.stroke(ring, with: .color(color), lineWidth: 2)
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)), with: .color(color))
                case .nonLethal, .weakPoint:
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: p.x, y: p.y - r))
                    diamond.addLine(to: CGPoint(x: p.x + r, y: p.y))
                    diamond.addLine(to: CGPoint(x: p.x, y: p.y + r))
                    diamond.addLine(to: CGPoint(x: p.x - r, y: p.y))
                    diamond.closeSubpath()
                    context.stroke(diamond, with: .color(.black.opacity(0.6)), lineWidth: 3.5)
                    context.stroke(diamond, with: .color(color), lineWidth: 2)
                    if marker.kind == .weakPoint {
                        context.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)), with: .color(color))
                    }
                }
                if marker.selected {
                    // Lock-on brackets round the chosen target.
                    context.stroke(brackets(at: p, half: r + 6, arm: 5), with: .color(color), lineWidth: 1.6)
                }
            }
        }
        if aiming || focusing {
            // White corner brackets with a centre dot.
            context.stroke(brackets(at: center, half: 11, arm: 5), with: .color(.black.opacity(0.55)), lineWidth: 3)
            context.stroke(brackets(at: center, half: 11, arm: 5), with: .color(.white.opacity(0.95)), lineWidth: 1.6)
            context.fill(Path(ellipseIn: CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3, height: 3)),
                         with: .color(.white))
        }
        // Hit marker: an X, red for a kill, yellow for a takedown; fades over 0.35 s.
        if snapshot.sinceHit < 0.35 {
            let fade = Double(1 - snapshot.sinceHit / 0.35)
            let color = snapshot.hitLethal ? HUDPalette.lethal : HUDPalette.nonLethal
            var x = Path()
            for (dx, dy) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
                x.move(to: CGPoint(x: center.x + 6 * dx, y: center.y + 6 * dy))
                x.addLine(to: CGPoint(x: center.x + 14 * dx, y: center.y + 14 * dy))
            }
            context.stroke(x, with: .color(.black.opacity(0.5 * fade)), lineWidth: 4.5)
            context.stroke(x, with: .color(color.opacity(fade)), lineWidth: 2.5)
        }
    }

    private func brackets(at p: CGPoint, half: CGFloat, arm: CGFloat) -> Path {
        var path = Path()
        for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
            let corner = CGPoint(x: p.x + half * sx, y: p.y + half * sy)
            path.move(to: CGPoint(x: corner.x - arm * sx, y: corner.y))
            path.addLine(to: corner)
            path.addLine(to: CGPoint(x: corner.x, y: corner.y - arm * sy))
        }
        return path
    }
}

/// Off-screen threats (GTA 6): a soft orange glow on the screen edge toward
/// each armed cop out of view, pulsing while they shoot.
struct ThreatOverlay: View {
    let feed: OverlayFeed
    let active: Bool
    @State private var scratch = OverlayScratch()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !active)) { timeline in
            let tick = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                feed.read(into: &scratch.snapshot)
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                for threat in scratch.snapshot.threats where threat.strength > 0.02 {
                    let a = CGFloat(threat.angle)
                    let dx = cos(a), dy = sin(a)
                    let t = min(abs(dx) > 1e-3 ? size.width / 2 / abs(dx) : .greatestFiniteMagnitude,
                                abs(dy) > 1e-3 ? size.height / 2 / abs(dy) : .greatestFiniteMagnitude)
                    let edge = CGPoint(x: centre.x + dx * t, y: centre.y + dy * t)
                    let pulse = threat.strength >= 0.99 ? 0.8 + 0.2 * sin(tick * 13) : 1
                    let alpha = Double(threat.strength) * 0.42 * pulse
                    // Long along the edge it sits on.
                    let vertical = abs(edge.x - centre.x) >= size.width / 2 - 1
                    let along: CGFloat = 280, across: CGFloat = 110
                    let rect = vertical
                        ? CGRect(x: edge.x - across / 2, y: edge.y - along / 2, width: across, height: along)
                        : CGRect(x: edge.x - along / 2, y: edge.y - across / 2, width: along, height: across)
                    let glow = Color(red: 1.0, green: 0.42, blue: 0.08)
                    context.fill(Path(ellipseIn: rect),
                                 with: .radialGradient(Gradient(colors: [glow.opacity(alpha), glow.opacity(alpha * 0.45),
                                                                          glow.opacity(0)]),
                                                       center: edge, startRadius: 0, endRadius: along / 2))
                }
                _ = tick                       // redraw on every timeline tick
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private final class OverlayScratch {
    var snapshot = OverlayFeed.Snapshot()
}

// MARK: - Screen edges: Focus, damage, low health, exhaustion

struct ScreenEffects: View {
    let focusing: Bool
    let hurt: Bool
    let lowHealth: Bool
    let winded: Bool
    let wasted: Bool

    /// Fixed gradients; only layer opacity changes (composited, never re-rasterised).
    var body: some View {
        ZStack {
            vignette(Color(red: 0.2, green: 0.05, blue: 0.0), strength: 0.55)
                .opacity(winded ? 1 : 0)
                .animation(.easeInOut(duration: 0.6), value: winded)
            vignette(Color(red: 0.42, green: 0.18, blue: 0.95), strength: 0.62)
                .opacity(focusing ? 1 : 0)
                .animation(.easeInOut(duration: 0.4), value: focusing)
            // Hits and low health are drawn in the scene's composite pass
            // (PlayerVision: red edges, drained colour, heartbeat, blur).
            Color(red: 0.35, green: 0.0, blue: 0.02)
                .opacity(wasted ? 0.45 : 0)
                .animation(.easeInOut(duration: 0.8), value: wasted)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func vignette(_ color: Color, strength: Double) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            RadialGradient(colors: [color.opacity(0), color.opacity(0), color.opacity(strength)],
                           center: .center, startRadius: 0, endRadius: max(size.width, size.height) * 0.62)
        }
        .drawingGroup()
    }
}

// MARK: - Slim jim / lock picking

/// GTA 6's pink curved progress gauge (breaking into a car).
struct LockpickGauge: View {
    let progress: Int

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0.12, to: 0.88)
                .stroke(Color.black.opacity(0.5), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(90))
            Circle()
                .trim(from: 0.12, to: 0.12 + 0.76 * CGFloat(min(max(progress, 0), 100)) / 100)
                .stroke(HUDPalette.lockpick, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(90))
                .animation(.linear(duration: 0.15), value: progress)
            Image(systemName: progress >= 100 ? "lock.open.fill" : "lock.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color.white)
        }
        .frame(width: 58, height: 58)
        .shadow(color: .black.opacity(0.6), radius: 3)
        .allowsHitTesting(false)
    }
}

/// Hands up: the ring fills as the police cuff you.
struct ArrestRing: View {
    let progress: Int

    var body: some View {
        ZStack {
            Circle().stroke(Color.black.opacity(0.5), lineWidth: 5)
            Circle()
                .trim(from: 0, to: CGFloat(progress) / 100)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "hand.raised.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.white)
        }
        .frame(width: 44, height: 44)
        .shadow(color: .black.opacity(0.6), radius: 3)
        .allowsHitTesting(false)
    }
}

// MARK: - WASTED / BUSTED

struct EndCard: View {
    let title: String
    let color: Color

    var body: some View {
        Text(title)
            .font(.system(size: 66, weight: .black, design: .serif))
            .italic()
            .tracking(2)
            .foregroundStyle(color)
            .shadow(color: .black.opacity(0.9), radius: 8)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
            )
            .transition(.opacity.combined(with: .scale(scale: 1.15)))
            .allowsHitTesting(false)
    }
}
