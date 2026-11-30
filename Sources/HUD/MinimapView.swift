import SwiftUI
import simd

/// Radar: a wide rounded rectangle of soft, translucent grey map (light
/// roads, pale blocks, muted sand and sea), heading-up (the camera's view
/// direction points up), the player as a dark disc with a white arrow a
/// little below the middle so more of the road ahead shows, quiet traffic
/// ticks, police blips, an N marker on the rim and the speed in small type
/// in the top-left corner. Zooms out with speed.
///
/// Redraws at up to 30 Hz, whenever the game loop has written a new frame:
/// `MinimapTicker` bumps an observed `tick`, which this view reads, so only the
/// map's Canvas is invalidated. Reads go into a reused buffer (no allocation).
struct MinimapView: View {
    let feed: MinimapFeed
    var width: CGFloat = 196
    var height: CGFloat = 116

    @State private var ticker = MinimapTicker()
    @State private var scratch = MinimapScratch()

    private static let land = Color(white: 0.3).opacity(0.86)
    private static let block = Color(white: 0.4).opacity(0.9)
    private static let road = Color(white: 0.8)
    private static let sand = Color(red: 0.56, green: 0.53, blue: 0.46)
    private static let sea = Color(red: 0.3, green: 0.45, blue: 0.57)
    /// Where the player sits, as a fraction of the height from the top.
    private static let playerY: CGFloat = 0.62

    var body: some View {
        let tick = ticker.tick
        Canvas { context, canvasSize in
            _ = tick   // the redraw dependency
            feed.read(into: &scratch.snapshot)
            draw(scratch.snapshot, roads: feed.roads, in: &context, size: canvasSize)
        }
        .onAppear { ticker.start(feed: feed) }
        .onDisappear { ticker.stop() }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 5, y: 1)
    }

    private func draw(_ snapshot: MinimapFeed.Snapshot, roads: RoadNetwork?,
                      in context: inout GraphicsContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        context.fill(Path(rect), with: .color(MinimapView.land))
        guard snapshot.isLive else { return }

        // Metres visible from the player to the side edges: 80 m standing, up to 160 m at speed.
        let radius = CGFloat(80 + min(max(snapshot.speedKmh, 0), 160) * 0.5)
        let scale = (size.width / 2) / radius
        let origin = CGPoint(x: size.width / 2, y: size.height * MinimapView.playerY)
        let forward = snapshot.cameraForward
        // World x → canvas x, world z → canvas y is an unmirrored top-down view;
        // rotate so the camera's forward ends up pointing up the screen.
        let rotation = -Double.pi / 2 - Double(atan2(forward.y, forward.x))

        var world = context
        world.translateBy(x: origin.x, y: origin.y)
        world.rotate(by: .radians(rotation))
        world.scaleBy(x: scale, y: scale)
        world.translateBy(x: CGFloat(-snapshot.player.x), y: CGFloat(-snapshot.player.y))

        if let roads {
            let reach = CGFloat(roads.reach)
            let far = CGFloat(roads.worldHalf) + 400
            // Beach and sea to the east.
            world.fill(Path(CGRect(x: CGFloat(roads.beachStart), y: -far,
                                   width: CGFloat(roads.shoreX - roads.beachStart), height: far * 2)),
                       with: .color(MinimapView.sand))
            world.fill(Path(CGRect(x: CGFloat(roads.shoreX), y: -far, width: far * 2, height: far * 2)),
                       with: .color(MinimapView.sea))
            // City blocks.
            let blockHalf = CGFloat(roads.blockSize / 2)
            var blocks = Path()
            for center in roads.blockCenters {
                blocks.addRect(CGRect(x: CGFloat(center.x) - blockHalf, y: CGFloat(center.y) - blockHalf,
                                      width: blockHalf * 2, height: blockHalf * 2))
            }
            world.fill(blocks, with: .color(MinimapView.block))
            // Road grid.
            var grid = Path()
            for line in roads.lines {
                let l = CGFloat(line)
                grid.move(to: CGPoint(x: l, y: -reach))
                grid.addLine(to: CGPoint(x: l, y: reach))
                grid.move(to: CGPoint(x: -reach, y: l))
                grid.addLine(to: CGPoint(x: reach, y: l))
            }
            world.stroke(grid, with: .color(MinimapView.road.opacity(0.35)), lineWidth: CGFloat(roads.roadWidth) * 1.05)
            world.stroke(grid, with: .color(MinimapView.road), lineWidth: CGFloat(roads.roadWidth) * 0.7)
        }

        // Wanted area: the red search zone (pulsing) or a faint area round a reported crime.
        if snapshot.zoneStyle != .none, snapshot.zoneRadius > 1 {
            let r = CGFloat(snapshot.zoneRadius)
            let zone = Path(ellipseIn: CGRect(x: CGFloat(snapshot.zoneCenter.x) - r, y: CGFloat(snapshot.zoneCenter.y) - r,
                                              width: r * 2, height: r * 2))
            if snapshot.zoneStyle == .search {
                let pulse = 0.5 + 0.5 * sin(Date.timeIntervalSinceReferenceDate * 4)
                world.fill(zone, with: .color(Color(red: 0.95, green: 0.12, blue: 0.2).opacity(0.22 + 0.12 * pulse)))
                world.stroke(zone, with: .color(Color(red: 1, green: 0.25, blue: 0.3).opacity(0.85)), lineWidth: 2.5 / scale)
            } else {
                world.fill(zone, with: .color(Color.white.opacity(0.1)))
                world.stroke(zone, with: .color(Color.white.opacity(0.45)), lineWidth: 1.5 / scale)
            }
        }
        // Manhunt: the radar goes red-pink; Focus: purple.
        if snapshot.manhunt {
            context.fill(Path(rect), with: .color(Color(red: 0.95, green: 0.2, blue: 0.4).opacity(0.2)))
        } else if snapshot.focus {
            context.fill(Path(rect), with: .color(Color(red: 0.55, green: 0.3, blue: 1).opacity(0.16)))
        }

        // Blips (fixed screen size, so drawn after converting positions).
        let toScreen: (Float, Float) -> CGPoint = { x, z in
            let dx = Double(x - snapshot.player.x), dz = Double(z - snapshot.player.y)
            let c = cos(rotation), s = sin(rotation)
            return CGPoint(x: Double(origin.x) + (dx * c - dz * s) * Double(scale),
                           y: Double(origin.y) + (dx * s + dz * c) * Double(scale))
        }
        let center = origin
        let edge = Double(size.width) / 2
        for blip in snapshot.blips {
            let p = toScreen(blip.x, blip.z)
            guard rect.insetBy(dx: -4, dy: -4).contains(p) else { continue }
            switch blip.kind {
            case .traffic:
                // Quiet: a small grey tick pointing the way it drives.
                let reach = hypot(Double(p.x - center.x), Double(p.y - center.y)) / edge
                let opacity = 0.75 - 0.4 * min(max((reach - 0.55) / 0.45, 0), 1)
                let angle = Double(atan2(blip.hz, blip.hx)) + rotation
                var car = Path()
                car.move(to: CGPoint(x: 3.5, y: 0))
                car.addLine(to: CGPoint(x: -3, y: -2.2))
                car.addLine(to: CGPoint(x: -3, y: 2.2))
                car.closeSubpath()
                var marker = context
                marker.translateBy(x: p.x, y: p.y)
                marker.rotate(by: .radians(angle))
                marker.fill(car, with: .color(Color(white: 0.18).opacity(opacity)))
            case .parkedCar:
                let square = Path(roundedRect: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6), cornerRadius: 1.5)
                context.fill(square, with: .color(Color(red: 0.35, green: 0.62, blue: 1).opacity(0.9)))
            case .pedestrian:
                context.fill(Path(ellipseIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)),
                             with: .color(.white.opacity(0.5)))
            case .police, .policeHelicopter:
                // Flashing red / blue, as in Focus.
                let flash = Int(Date.timeIntervalSinceReferenceDate * 4) % 2 == 0
                let color = flash ? Color(red: 1, green: 0.2, blue: 0.25) : Color(red: 0.25, green: 0.45, blue: 1)
                let radius: CGFloat = blip.kind == .policeHelicopter ? 6 : 4.5
                let dot = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
                context.fill(dot, with: .color(color))
                context.stroke(dot, with: .color(.white.opacity(0.9)), lineWidth: 1.2)
                if blip.kind == .policeHelicopter {
                    var rotor = Path()
                    rotor.move(to: CGPoint(x: p.x - 9, y: p.y)); rotor.addLine(to: CGPoint(x: p.x + 9, y: p.y))
                    rotor.move(to: CGPoint(x: p.x, y: p.y - 9)); rotor.addLine(to: CGPoint(x: p.x, y: p.y + 9))
                    context.stroke(rotor, with: .color(.white.opacity(0.8)), lineWidth: 1.2)
                }
            }
        }

        // North marker where the north direction leaves the rectangle (world north = -z).
        let northAngle = rotation - Double.pi / 2      // direction of world (0, -1) on screen
        let dx = cos(northAngle), dy = sin(northAngle)
        let inset = 11.0
        let tx = abs(dx) > 1e-4 ? ((dx > 0 ? Double(size.width) - inset : inset) - Double(origin.x)) / dx : .greatestFiniteMagnitude
        let ty = abs(dy) > 1e-4 ? ((dy > 0 ? Double(size.height) - inset : inset) - Double(origin.y)) / dy : .greatestFiniteMagnitude
        let t = min(tx, ty)
        let n = CGPoint(x: Double(origin.x) + dx * t, y: Double(origin.y) + dy * t)
        context.fill(Path(ellipseIn: CGRect(x: n.x - 7, y: n.y - 7, width: 14, height: 14)),
                     with: .color(Color(white: 0.12).opacity(0.85)))
        context.draw(Text("N").font(.system(size: 8.5, weight: .bold)).foregroundColor(.white), at: n)

        // Player: a dark disc with a white arrow (the smoothed direction of travel).
        let heading = snapshot.heading
        let arrowAngle = Double(atan2(heading.y, heading.x)) + rotation
        let disc = Path(ellipseIn: CGRect(x: origin.x - 8, y: origin.y - 8, width: 16, height: 16))
        context.fill(disc, with: .color(Color(white: 0.14).opacity(0.92)))
        context.stroke(disc, with: .color(.white.opacity(0.35)), lineWidth: 1)
        var arrow = Path()
        arrow.move(to: CGPoint(x: 5.2, y: 0))
        arrow.addLine(to: CGPoint(x: -3.6, y: -3.8))
        arrow.addLine(to: CGPoint(x: -1.8, y: 0))
        arrow.addLine(to: CGPoint(x: -3.6, y: 3.8))
        arrow.closeSubpath()
        var marker = context
        marker.translateBy(x: origin.x, y: origin.y)
        marker.rotate(by: .radians(arrowAngle))
        marker.fill(arrow, with: .color(.white))

        // Speed, small, in the top-left corner (no pill).
        let speed = Int(abs(snapshot.speedKmh).rounded())
        var label = context
        label.addFilter(.shadow(color: .black.opacity(0.7), radius: 1.5, x: 0, y: 0.5))
        label.draw(Text("\(speed) km/h")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundColor(.white),
                     at: CGPoint(x: 9, y: 6), anchor: .topLeading)
    }
}
