import SwiftUI
import UIKit

/// The TV's own screen while the phone mirrors to it (AirPlay screen mirroring): instead of a copy of the phone,
/// the picture large with the waveform below it (or, for sound only, the waveform large), and the subtitle as in
/// a film. The phone stays the remote: pad, sentence list, boundary edits. Nothing here takes touches.
struct TVScreen: View {
    /// On the phone itself (landscape full screen) rather than a TV: the safe area to keep the caption and
    /// subtitle out of, and whether the waveform strip is shown.
    var edges = EdgeInsets()
    var onPhone = false
    var showsWaveform = true
    var showsCaption = true
    private var player: PhonePlayer { .shared }

    var body: some View {
        GeometryReader { geo in
            // Laid out for 540 points high and drawn larger: crisp at the TV's size.
            let k = max(geo.size.height / 540, 1)
            ZStack {
                Color.black
                if player.item == nil {
                    idle(k)
                } else if player.showsVideo {
                    VStack(spacing: 0) {
                        ZStack(alignment: .bottom) {
                            VideoLayer(player: player.playback.player)
                            SubtitleOverlay(scale: k * 1.3).padding(.horizontal, max(edges.leading, edges.trailing))
                        }
                        if showsWaveform {
                            waveform(k).frame(height: geo.size.height * 0.2)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: showsWaveform)
                } else {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        waveform(k).frame(height: geo.size.height * 0.45)
                        SubtitleOverlay(scale: k * 1.5).frame(minHeight: geo.size.height * 0.3, alignment: .top)
                            .padding(.top, 16 * k)
                        Spacer(minLength: 0)
                    }
                }
                if player.item != nil && showsCaption { caption(k).transition(.opacity) }
                if let loading = player.loading {
                    VStack(spacing: 12 * k) {
                        ProgressView().tint(Theme.accent).scaleEffect(1.5 * k)
                        Text(loading).font(.system(size: 15 * k)).foregroundStyle(.white)
                    }
                }
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear { if !onPhone { player.tvConnected = true } }
        .onDisappear { if !onPhone { player.tvConnected = false } }
    }

    private func waveform(_ k: CGFloat) -> some View {
        WaveformEditor(twoFingerStart: .distantPast, scale: k, insets: (6 * k, 6 * k))
            .background(Theme.media)
            .allowsHitTesting(false)
    }

    /// The title and the sentence number, small in the top corner.
    private func caption(_ k: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2 * k) {
            Text(player.item?.title ?? "").font(.system(size: 13 * k, weight: .semibold)).lineLimit(1)
            Text(tr("문장 \(player.currentSegment + 1) / \(player.cuts.count + 1)",
                    "Sentence \(player.currentSegment + 1) of \(player.cuts.count + 1)") + (player.repeatMode ? " · " + tr("반복", "Repeat") : ""))
                .font(.system(size: 11 * k).monospacedDigit()).foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 10 * k).padding(.vertical, 6 * k)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8 * k))
        .padding(16 * k)
        .padding(.leading, edges.leading).padding(.top, edges.top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func idle(_ k: CGFloat) -> some View {
        VStack(spacing: 10 * k) {
            Image(systemName: "waveform").font(.system(size: 44 * k)).foregroundStyle(Theme.accent)
            Text("CutRepeater").font(.system(size: 26 * k, weight: .semibold)).foregroundStyle(.white)
            Text(tr("아이폰에서 항목을 고르세요", "Choose an item on the iPhone"))
                .font(.system(size: 15 * k)).foregroundStyle(.white.opacity(0.7))
        }
    }
}

/// Gives a connected external display (screen mirroring) its own window with `TVScreen`.
final class TVSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TVScreen())
        host.view.backgroundColor = .black
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
    }
}

/// The external display gets `TVSceneDelegate`; every other scene is SwiftUI's as before.
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Portrait, but landscape while the player is full screen (`Orientation`).
    static var orientations: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowExternalDisplayNonInteractive { configuration.delegateClass = TVSceneDelegate.self }
        return configuration
    }
}

/// Turns the app to landscape for the full-screen player and back to portrait after it.
@MainActor
enum Orientation {
    static func set(_ mask: UIInterfaceOrientationMask, prefer: UIInterfaceOrientationMask) {
        AppDelegate.orientations = mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes where scene.session.role == .windowApplication {
            for window in scene.windows {
                var controller = window.rootViewController
                while let c = controller {
                    c.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = c.presentedViewController
                }
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: prefer))
        }
    }

    /// Landscape, the side the phone is held (the screen turns the other way from the device).
    static func landscape() {
        let prefer: UIInterfaceOrientationMask = UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
        set(.landscape, prefer: prefer)
    }

    static func portrait() { set(.portrait, prefer: .portrait) }

    /// Waits (up to a second) until the screen is upright.
    static func waitForPortrait() async {
        for _ in 0..<20 {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene?.effectiveGeometry.interfaceOrientation.isPortrait == true { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// The player full screen and sideways: the picture as large as it goes (sharp on a mirrored TV too, where the
/// stream then plays at up to 1080p), the subtitle over it, optionally the waveform strip. The whole screen is the
/// gesture pad; swipe down to go back. Turning the phone upright goes back too, unless rotation
/// is locked.
struct LandscapePlayer: View {
    @Binding var isPresented: Bool
    @AppStorage("landscapeWaveform") private var showsWaveform = false
    @AppStorage("rotationLock") private var rotationLock = false
    /// The title, buttons and progress bar: shown by a gesture on the screen (with its icon), hidden 2 s after
    /// the last one.
    @State private var chrome = true
    @State private var lastTouch = Date()
    /// Fades in while the screen turns (and out before it turns back).
    @State private var shown = false
    @State private var closing = false
    /// Faded away at the end of closing, showing the player behind.
    @State private var faded = false
    private var player: PhonePlayer { .shared }

    var body: some View {
        GeometryReader { outer in
            ZStack {
                TVScreen(edges: outer.safeAreaInsets, onPhone: true, showsWaveform: showsWaveform, showsCaption: chrome)
                GesturePad(twoFingerStart: .distantPast, compact: true, onSwipeDown: close, onGesture: touched)
                if chrome {
                    HStack(spacing: 8) {
                        IconButton(systemImage: "waveform", label: tr("파형", "Waveform"), on: showsWaveform, size: 38) {
                            withAnimation(.easeOut(duration: 0.2)) { showsWaveform.toggle() }
                            touched()
                        }
                        RotationLockButton(size: 38, onToggle: touched)
                    }
                    .padding(4)
                    .background(.black.opacity(0.45), in: Capsule())  // seen over a bright picture too
                    .padding(.top, max(outer.safeAreaInsets.top, 10)).padding(.trailing, max(outer.safeAreaInsets.trailing, 12))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.opacity)
                    // Along the bottom, above the waveform strip when it shows under the picture.
                    let strip = showsWaveform && player.showsVideo
                    ProgressBar()
                        .padding(.horizontal, max(max(outer.safeAreaInsets.leading, outer.safeAreaInsets.trailing), 16))
                        .padding(.top, 18)
                        .padding(.bottom, strip ? 8 : max(outer.safeAreaInsets.bottom, 10) + 8)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in touched() })
                        .padding(.bottom, strip ? (outer.size.height + outer.safeAreaInsets.top + outer.safeAreaInsets.bottom) * 0.2 : 0)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .animation(.easeOut(duration: 0.2), value: strip)  // moves with the waveform strip
                        .transition(.opacity)
                }
            }
            .ignoresSafeArea()
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown ? 1 : 0.94)
        }
        .background(Color.black.ignoresSafeArea())
        .opacity(faded ? 0 : 1)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onAppear {
            Orientation.landscape()  // UIKit turns the screen with its own animation
            withAnimation(.easeOut(duration: 0.4)) { shown = true }
            touched()
            #if DEBUG
            // -landscapeClose YES: back to portrait 4 s later (the simulator cannot swipe).
            if UserDefaults.standard.bool(forKey: "landscapeClose") {
                Task { try? await Task.sleep(for: .seconds(4)); close() }
            }
            #endif
        }
        .onDisappear { Orientation.portrait() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if !rotationLock, UIDevice.current.orientation == .portrait { close() }
        }
        .task {
            // Hidden 2 s after the last gesture or touch on them, playing or not.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                if chrome, Date().timeIntervalSince(lastTouch) > 2 {
                    withAnimation(.easeInOut(duration: 0.3)) { chrome = false }
                }
            }
        }
    }

    private func touched() {
        lastTouch = Date()
        if !chrome { withAnimation(.easeOut(duration: 0.2)) { chrome = true } }
    }

    /// Back to portrait, as opening in reverse: the screen turns with the picture showing (laid out upright as it
    /// turns), and once it is upright the full screen fades away over the player, already upright behind it
    /// (the cover's background is clear, `PlayerScreen`), and goes without the slide.
    private func close() {
        guard !closing else { return }
        closing = true
        Orientation.portrait()
        Task {
            await Orientation.waitForPortrait()
            try? await Task.sleep(for: .milliseconds(300))  // the turn's own animation
            withAnimation(.easeOut(duration: 0.25)) { faded = true }
            try? await Task.sleep(for: .milliseconds(250))
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { isPresented = false }
        }
    }
}

/// Rotation lock: turning the phone does not switch between the portrait screen and landscape full screen.
struct RotationLockButton: View {
    var size: CGFloat = 32
    var onToggle: (() -> Void)?
    @AppStorage("rotationLock") private var rotationLock = false

    var body: some View {
        IconButton(systemImage: rotationLock ? "lock.rotation" : "lock.rotation.open",
                   label: tr("회전 잠금", "Rotation lock"), on: rotationLock, size: size) {
            rotationLock.toggle()
            onToggle?()
        }
    }
}
