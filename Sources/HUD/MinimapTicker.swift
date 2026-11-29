import Observation
import QuartzCore
import UIKit

/// Drives the minimap's redraws. A display link (15–30 Hz) on the main run
/// loop checks `MinimapFeed.generation`; when the game loop has written a new
/// frame it bumps `tick`, an observed value that `MinimapView` reads in its
/// body and inside its Canvas, so SwiftUI is guaranteed to redraw it.
///
/// (The previous version polled the feed from inside a `TimelineView` whose
/// content ignored the timeline date. SwiftUI could treat that Canvas as
/// unchanged and skip redrawing it, which froze the map.)
@MainActor
@Observable
final class MinimapTicker {
    private(set) var tick: UInt64 = 0

    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var proxy: DisplayLinkProxy?
    @ObservationIgnored private var feed: MinimapFeed?
    @ObservationIgnored private var lastGeneration: UInt64 = 0

    func start(feed: MinimapFeed) {
        self.feed = feed
        guard link == nil else { return }
        let proxy = DisplayLinkProxy { [weak self] in self?.step() }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.fire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        self.proxy = proxy
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        proxy = nil
    }

    private func step() {
        guard let feed else { return }
        let generation = feed.generation
        guard generation != lastGeneration else { return }
        lastGeneration = generation
        tick &+= 1
    }
}

/// CADisplayLink needs an Objective-C target.
private final class DisplayLinkProxy: NSObject {
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    @objc func fire() {
        MainActor.assumeIsolated { action() }
    }
}

/// Reused read buffer for the minimap (a reference, so the Canvas closure can
/// refill it in place every redraw without allocating).
final class MinimapScratch {
    var snapshot = MinimapFeed.Snapshot()

    init() {
        snapshot.blips.reserveCapacity(MinimapFeed.capacity)
    }
}
