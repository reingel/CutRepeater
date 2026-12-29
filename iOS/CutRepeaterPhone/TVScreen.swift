import SwiftUI
import UIKit

/// The TV's own screen while the phone mirrors to it (AirPlay screen mirroring): instead of a copy of the phone,
/// the picture large with the waveform below it (or, for sound only, the waveform large), and the subtitle as in
/// a film. The phone stays the remote: pad, sentence list, boundary edits. Nothing here takes touches.
struct TVScreen: View {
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
                            SubtitleOverlay(scale: k * 1.3)
                        }
                        waveform(k).frame(height: geo.size.height * 0.2)
                    }
                } else {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        waveform(k).frame(height: geo.size.height * 0.45)
                        SubtitleOverlay(scale: k * 1.5).frame(minHeight: geo.size.height * 0.3, alignment: .top)
                            .padding(.top, 16 * k)
                        Spacer(minLength: 0)
                    }
                }
                if player.item != nil { caption(k) }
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
        .onAppear { player.tvConnected = true }
        .onDisappear { player.tvConnected = false }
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
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowExternalDisplayNonInteractive { configuration.delegateClass = TVSceneDelegate.self }
        return configuration
    }
}
