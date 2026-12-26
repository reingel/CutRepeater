import AppKit
import SwiftUI

extension View {
    /// The window's background as the system alerts draw theirs (the Split confirmation, for
    /// one): Liquid Glass on macOS 26 and later, a material before. For the side windows
    /// (playlist, keyboard shortcuts).
    @ViewBuilder
    func glassWindowBackground() -> some View {
        if #available(macOS 26, *) {
            self
                .scrollContentBackground(.hidden)
                .containerBackground(.clear, for: .window)
                .background { GlassBackdrop().ignoresSafeArea() }
        } else {
            self
                .scrollContentBackground(.hidden)
                .containerBackground(.regularMaterial, for: .window)
        }
    }
}

/// An `NSGlassEffectView` filling the window, which is made see-through so the glass shows what
/// is behind it.
@available(macOS 26, *)
private struct GlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> GlassView { GlassView() }
    func updateNSView(_ view: GlassView, context: Context) {}

    final class GlassView: NSGlassEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }  // never takes mouse events
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true  // one sheet of glass, title bar included
        }
    }
}
