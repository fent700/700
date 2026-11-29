import SwiftUI
import simd

/// GTA-style radar: rounded square, heading-up (the camera's view direction
/// points up), with the road grid, beach and ocean, the player arrow in the
/// centre, AI traffic (amber car-shaped blips pointing the way they drive,
/// fading toward the rim) and parked-car blips, and a north marker on the rim.
/// Zooms out with speed.
///
/// Redraws at up to 30 Hz, whenever the game loop has written a new frame:
/// `MinimapTicker` bumps an observed `tick`, which this view reads, so only the
/// map's Canvas is invalidated. Reads go into a reused buffer (no allocation).
struct MinimapView: View {
    let feed: MinimapFeed
    var size: CGFloat = 150

    @State private var ticker = MinimapTicker()
    @State private var scratch = MinimapScratch()

    private static let land = Color(red: 0.13, green: 0.16, blue: 0.17)
    private static let block = Color(red: 0.17, green: 0.2, blue: 0.21)
    private static let road = Color(red: 0.62, green: 0.65, blue: 0.68)
    private static let sand = Color(red: 0.62, green: 0.55, blue: 0.38)
    private static let sea = Color(red: 0.16, green: 0.36, blue: 0.55)

    var body: some View {
        let tick = ticker.tick
        Canvas { context, canvasSize in
            _ = tick   // the redraw dependency
            feed.read(into: &scratch.snapshot)
            draw(scratch.snapshot, roads: feed.roads, in: &context, size: canvasSize)
        }
        .onAppear { ticker.start(feed: feed) }
        .onDisappear { ticker.stop() }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.black.opacity(0.55), lineWidth: 3)
        )
        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
    }

    private func draw(_ snapshot: MinimapFeed.Snapshot, roads: RoadNetwork?,
                      in context: inout GraphicsContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        context.fill(Path(rect), with: .color(MinimapView.land))
        guard snapshot.isLive else { return }

        // Metres visible from the centre to the edge: 85 m standing, up to 170 m at speed.
        let radius = CGFloat(85 + min(max(snapshot.speedKmh, 0), 170) * 0.5)
        let scale = (size.width / 2) / radius
        let forward = snapshot.cameraForward
        // World x → canvas x, world z → canvas y is an unmirrored top-down view;
        // rotate so the camera's forward ends up pointing up the screen.
        let rotation = -Double.pi / 2 - Double(atan2(forward.y, forward.x))

        var world = context
        world.translateBy(x: size.width / 2, y: size.height / 2)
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
            world.stroke(grid, with: .color(MinimapView.road), lineWidth: CGFloat(roads.roadWidth) * 0.8)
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
            return CGPoint(x: Double(size.width) / 2 + (dx * c - dz * s) * Double(scale),
                           y: Double(size.height) / 2 + (dx * s + dz * c) * Double(scale))
        }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let edge = Double(size.width) / 2
        for blip in snapshot.blips {
            let p = toScreen(blip.x, blip.z)
            guard rect.insetBy(dx: -4, dy: -4).contains(p) else { continue }
            switch blip.kind {
            case .traffic:
                // A small car pointing the way it drives; amber so it reads on the grey roads.
                let reach = hypot(Double(p.x - center.x), Double(p.y - center.y)) / edge
                let opacity = 1 - 0.45 * min(max((reach - 0.55) / 0.45, 0), 1)
                let angle = Double(atan2(blip.hz, blip.hx)) + rotation
                var car = Path()
                car.move(to: CGPoint(x: 5, y: 0))
                car.addLine(to: CGPoint(x: 2, y: -2.8))
                car.addLine(to: CGPoint(x: -4, y: -2.8))
                car.addLine(to: CGPoint(x: -4, y: 2.8))
                car.addLine(to: CGPoint(x: 2, y: 2.8))
                car.closeSubpath()
                var marker = context
                marker.translateBy(x: p.x, y: p.y)
                marker.rotate(by: .radians(angle))
                marker.fill(car, with: .color(Color(red: 1.0, green: 0.72, blue: 0.2).opacity(opacity)))
                marker.stroke(car, with: .color(.black.opacity(0.75 * opacity)), lineWidth: 1)
            case .parkedCar:
                let square = Path(roundedRect: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8), cornerRadius: 2)
                context.fill(square, with: .color(Color(red: 0.3, green: 0.6, blue: 1)))
                context.stroke(square, with: .color(.black.opacity(0.6)), lineWidth: 1)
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

        // North marker on the rim (world north = -z).
        let northAngle = rotation - Double.pi / 2      // direction of world (0, -1) on screen
        let rimRadius = Double(size.width) / 2 - 12
        let n = CGPoint(x: Double(size.width) / 2 + cos(northAngle) * rimRadius,
                        y: Double(size.height) / 2 + sin(northAngle) * rimRadius)
        context.fill(Path(ellipseIn: CGRect(x: n.x - 8, y: n.y - 8, width: 16, height: 16)),
                     with: .color(.black.opacity(0.65)))
        context.draw(Text("N").font(.system(size: 10, weight: .heavy)).foregroundColor(.white), at: n)

        // Player arrow: the (smoothed) direction of travel, relative to the camera.
        let heading = snapshot.heading
        let arrowAngle = Double(atan2(heading.y, heading.x)) + rotation
        var arrow = Path()
        arrow.move(to: CGPoint(x: 9, y: 0))
        arrow.addLine(to: CGPoint(x: -6, y: -6))
        arrow.addLine(to: CGPoint(x: -3, y: 0))
        arrow.addLine(to: CGPoint(x: -6, y: 6))
        arrow.closeSubpath()
        var marker = context
        marker.translateBy(x: size.width / 2, y: size.height / 2)
        marker.rotate(by: .radians(arrowAngle))
        marker.fill(arrow, with: .color(.white))
        marker.stroke(arrow, with: .color(.black.opacity(0.7)), lineWidth: 1.2)
    }
}
