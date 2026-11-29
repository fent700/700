import UIKit
import SceneKit

/// Hosts the Metal-backed SceneKit viewport: landscape only, capped at 30 FPS.
/// Touch input comes from the SwiftUI HUD layered on top (see `HUDView`).
///
/// Render backends (`RenderSettings.upscaling`):
/// - `.metalFX`: `SCNRenderer` into an offscreen target at `renderScale`,
///   upscaled by MetalFX into an `MTKView` (falls back to `.systemScale`
///   automatically if MetalFX is unavailable or its health check fails)
/// - `.systemScale`: `SCNView` with a reduced `contentScaleFactor`; Core
///   Animation stretches the image (bilinear)
/// - `.native`: `SCNView` at full resolution
///
/// Startup: the view appears immediately with the HUD's loading screen, assets
/// load on a background task (`AssetLoader`), the world is built from them,
/// GPU resources are pre-uploaded with `prepare`, then play begins.
final class GameViewController: UIViewController {

    private let session: GameSession
    private let settings = RenderSettings.current

    /// Whatever is currently drawing the scene (SCNView or SCNRenderer).
    private var sceneRenderer: (any SCNSceneRenderer)!
    private var backendView: UIView?
    private var scnView: SCNView?
    private var metalFX: MetalFXRenderBackend?
    /// contentScaleFactor multiplier for the SCNView backends.
    private var viewScale: CGFloat = 1

    private var world: GameWorld?
    private var player: PlayerController?
    /// Strong reference: renderers only hold their delegate weakly.
    private let gameLoop = GameLoop()
    private let governor = PerformanceGovernor(settings: RenderSettings.current)
    private var loadTask: Task<Void, Never>?
    private var lifecycleObservers: [NSObjectProtocol] = []

    init(session: GameSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("GameViewController is created in code; init(coder:) is not supported")
    }

    // MARK: - View lifecycle

    override func loadView() {
        let container = UIView(frame: .zero)
        container.backgroundColor = .black
        view = container

        switch settings.upscaling {
        case .metalFX:
            if !installMetalFX() {
                installSCNView(scale: CGFloat(settings.renderScale), label: "Scaled")
            }
        case .systemScale:
            installSCNView(scale: CGFloat(settings.renderScale), label: "Scaled")
        case .native:
            installSCNView(scale: 1, label: "Native")
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        gameLoop.input = session.input
        gameLoop.hud = session.hud
        gameLoop.minimap = session.minimap
        gameLoop.governor = governor
        gameLoop.onRenderScaleChange = { [weak self] scale in
            DispatchQueue.main.async { self?.applyRenderScale(scale) }
        }
        gameLoop.onReflectionsChange = { [weak self] enabled in
            DispatchQueue.main.async { self?.applyReflections(enabled) }
        }
        observeLifecycle()

        let hud = session.hud
        hud.setLoading(LoadingStatus(progress: 0, message: "Loading assets…"))
        let loader = AssetLoader(manifest: .current)

        loadTask = Task { [weak self] in
            let assets = await loader.loadAll { fraction, message in
                hud.setLoading(LoadingStatus(progress: fraction * 0.9, message: message))
            }
            guard !Task.isCancelled else { return }
            await self?.startGame(with: assets)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backendView?.frame = view.bounds
        if let scnView {
            // Set after layout too: UIKit resets the scale when a view moves to a window.
            let scale = traitCollection.displayScale * viewScale
            if abs(scnView.contentScaleFactor - scale) > 0.001 { scnView.contentScaleFactor = scale }
        }
    }

    /// Builds the world from loaded assets and starts rendering it.
    private func startGame(with assets: GameAssets) async {
        session.hud.setLoading(LoadingStatus(progress: 0.92, message: "Building world…"))

        let world = GameWorld(assets: assets)
        let player = PlayerController(world: world, spawnPoint: world.playerSpawnPoint,
                                      character: assets.character, pistol: assets.pistol, knife: assets.knife)
        self.world = world
        self.player = player

        // Upload textures and compile shaders before the first visible frame.
        session.hud.setLoading(LoadingStatus(progress: 0.96, message: "Preparing GPU resources…"))
        let scene = world.scene
        let renderer: any SCNSceneRenderer = sceneRenderer
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            renderer.prepare([scene]) { _ in
                continuation.resume()
            }
        }

        session.minimap.roads = world.roads
        attachScene()
        gameLoop.world = world
        gameLoop.player = player
        if ScreenshotTour.isRequested { gameLoop.tour = ScreenshotTour() }
        session.hud.setLoading(nil)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    // MARK: - Thermal budget & lifecycle

    /// Internal resolution from `PerformanceGovernor` (e.g. 80 % → 72 % when the phone is hot).
    private func applyRenderScale(_ scale: Float) {
        if let metalFX {
            metalFX.setRenderScale(scale)
            session.hud.setRenderLabel(metalFX.statusText)
        } else if scnView != nil {
            viewScale = CGFloat(min(max(scale, 0.5), 1))
            view.setNeedsLayout()
            session.hud.setRenderLabel("Scaled \(Int((viewScale * 100).rounded()))% (SCNView)")
        }
    }

    /// Stop rendering entirely in the background (no wasted heat or battery).
    private func observeLifecycle() {
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(forName: UIApplication.willResignActiveNotification,
                                                     object: nil, queue: .main) { [weak self] _ in
            self?.setRendering(paused: true)
        })
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                     object: nil, queue: .main) { [weak self] _ in
            self?.setRendering(paused: false)
        })
    }

    private func setRendering(paused: Bool) {
        metalFX?.view.isPaused = paused
        scnView?.isPlaying = !paused
        if world != nil { UIApplication.shared.isIdleTimerDisabled = !paused }
    }

    /// Points the active renderer at the world (also used after a backend switch).
    private func attachScene() {
        guard let world, let player else { return }
        sceneRenderer.scene = world.scene
        sceneRenderer.pointOfView = player.cameraRig.cameraNode
        applyReflections(reflectionsEnabled)
    }

    /// Screen-space reflections in the puddles (dropped in the minimal budget tier).
    private var reflectionsEnabled = true
    private func applyReflections(_ enabled: Bool) {
        reflectionsEnabled = enabled
        guard let renderer = sceneRenderer as? SCNTechniqueSupport else { return }
        let technique = enabled ? WetReflections.shared : nil
        if renderer.technique !== technique { renderer.technique = technique }
    }

    // MARK: - Backends

    private func installMetalFX() -> Bool {
        guard let backend = MetalFXRenderBackend(renderScale: settings.renderScale,
                                                 antialiasing: settings.antialiasing) else { return false }
        backend.renderer.delegate = gameLoop
        backend.renderer.showsStatistics = GameConfig.showsStatistics
        let loop = gameLoop
        backend.physicsHeartbeat = { loop.physicsTicks }
        let hud = session.hud
        backend.onStatusChange = { hud.setRenderLabel($0) }
        backend.onFailure = { [weak self] _ in
            // MetalFX path didn't work on this device: use a scaled SCNView instead.
            guard let self else { return }
            self.installSCNView(scale: CGFloat(self.settings.renderScale), label: "Scaled (MetalFX off)")
            self.attachScene()
        }

        install(backend.view)
        metalFX = backend
        sceneRenderer = backend.renderer
        hud.setRenderLabel(backend.statusText)
        return true
    }

    private func installSCNView(scale: CGFloat, label: String) {
        let options: [String: Any] = [
            SCNView.Option.preferredRenderingAPI.rawValue: NSNumber(value: SCNRenderingAPI.metal.rawValue)
        ]
        let scnView = SCNView(frame: view.bounds, options: options)
        scnView.preferredFramesPerSecond = GameConfig.targetFramesPerSecond
        scnView.rendersContinuously = true
        scnView.isPlaying = true
        scnView.antialiasingMode = settings.antialiasing
        scnView.showsStatistics = GameConfig.showsStatistics
        scnView.backgroundColor = .black
        scnView.delegate = gameLoop

        #if DEBUG
        assert(scnView.renderingAPI == .metal, "SceneKit is expected to render with Metal")
        #endif

        if let old = metalFX {
            old.renderer.delegate = nil
            metalFX = nil
        }
        viewScale = min(max(scale, 0.5), 1)
        install(scnView)
        self.scnView = scnView
        sceneRenderer = scnView
        view.setNeedsLayout()

        let percent = Int((viewScale * 100).rounded())
        session.hud.setRenderLabel(viewScale < 1 ? "\(label) \(percent)% (SCNView)" : "\(label) (SCNView)")
    }

    private func install(_ newView: UIView) {
        backendView?.removeFromSuperview()
        newView.frame = view.bounds
        newView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(newView)
        backendView = newView
    }

    // MARK: - Orientation & system UI

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
}
