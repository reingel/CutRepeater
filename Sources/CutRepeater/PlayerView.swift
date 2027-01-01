import AppKit
import AVFoundation
import SwiftUI

/// Bare video surface (no transport controls); playback is driven by PlaybackController.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

/// Hides the mouse pointer once it has rested over the view for `delay`; any movement shows it again.
struct HidesIdleCursor: ViewModifier {
    /// Also how long the playback area's progress bar stays after the pointer last moved.
    static let idleDelay: Duration = .seconds(5)
    let delay: Duration
    @ViewState private var timer: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                timer?.cancel()
                guard case .active = phase else { timer = nil; return }
                timer = Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, NSApp.isActive else { return }
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
            }
            .onDisappear { timer?.cancel() }
    }
}

extension View {
    func hidesIdleCursor(after delay: Duration = HidesIdleCursor.idleDelay) -> some View {
        modifier(HidesIdleCursor(delay: delay))
    }
}
