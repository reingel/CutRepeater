import AppKit
import SwiftUI

/// Where the playlist is shown: its own floating window, or docked at an edge of the main window.
/// Dragging the floating window to an edge of the main window shows where it would go and docks it
/// there when let go; the docked panel's header drags to another edge, or away to float again.
@MainActor @Observable
final class PlaylistDock {
    static let shared = PlaylistDock()

    enum Edge: String, CaseIterable, Identifiable {
        case floating, left, right, top, bottom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .floating: tr("떠 있는 창", "Floating Window")
            case .left: tr("왼쪽", "Left")
            case .right: tr("오른쪽", "Right")
            case .top: tr("위", "Top")
            case .bottom: tr("아래", "Bottom")
            }
        }
        var isSide: Bool { self == .left || self == .right }
    }

    private let defaults = UserDefaults.standard

    /// UserDefaults `playlistDock`.
    var edge: Edge { didSet { defaults.set(edge.rawValue, forKey: "playlistDock") } }
    /// The docked panel is shown (⌘L shows and hides it), UserDefaults `playlistDockShown`.
    var shown: Bool { didSet { defaults.set(shown, forKey: "playlistDockShown") } }
    /// Docked at the left or right: its width; at the top or bottom: its height
    /// (UserDefaults `playlistDockWidth`, `playlistDockHeight`).
    var width: Double { didSet { defaults.set(width, forKey: "playlistDockWidth") } }
    var height: Double { didSet { defaults.set(height, forKey: "playlistDockHeight") } }
    /// While the playlist window (or the docked panel's header) is dragged: where it would dock if let go.
    var preview: Edge?
    /// Undocked by dragging the header away: the floating window opens with its title bar here (screen point).
    @ObservationIgnored var floatAt: NSPoint?
    /// The main panel's width (with its edge): the playlist docks beside it, so the edges are measured from there.
    @ObservationIgnored var leadingInset: CGFloat = 0

    var isDocked: Bool { edge != .floating }
    func isShown(at edge: Edge) -> Bool { self.edge == edge && shown }

    private init() {
        edge = Edge(rawValue: UserDefaults.standard.string(forKey: "playlistDock") ?? "") ?? .floating
        shown = UserDefaults.standard.object(forKey: "playlistDockShown") as? Bool ?? true
        width = UserDefaults.standard.object(forKey: "playlistDockWidth") as? Double ?? 700
        height = UserDefaults.standard.object(forKey: "playlistDockHeight") as? Double ?? 300
    }

    /// ⌘L, the Playlist button: docked, show or hide the panel; floating, open the window.
    func show(_ openWindow: OpenWindowAction) {
        if isDocked {
            withAnimation(.snappy(duration: 0.2)) { shown.toggle() }
        } else {
            openWindow(id: PlaylistView.windowID)
        }
    }

    /// Playlist ▸ Position: dock at an edge, or float in its own window.
    func move(to new: Edge, _ openWindow: OpenWindowAction) {
        withAnimation(.snappy(duration: 0.2)) {
            edge = new
            shown = true
        }
        if new == .floating {
            openWindow(id: PlaylistView.windowID)
        } else {
            Self.floatingWindow?.close()
        }
    }

    /// The edge of the main window's content the pointer (a screen point) is near: the nearest edge within
    /// a band of about a fifth of the window; nil when the pointer is not over the main window or is in its middle.
    func edge(at point: NSPoint) -> Edge? {
        guard let main = MainWindowReporter.window, main.isVisible else { return nil }
        var r = main.convertToScreen(main.contentLayoutRect)
        r.origin.x += leadingInset
        r.size.width = max(r.width - leadingInset, 1)
        guard r.contains(point) else { return nil }
        let bandX = min(160, r.width * 0.22), bandY = min(140, r.height * 0.22)
        let near: [(Edge, CGFloat, CGFloat)] = [
            (.left, point.x - r.minX, bandX), (.right, r.maxX - point.x, bandX),
            (.top, r.maxY - point.y, bandY), (.bottom, point.y - r.minY, bandY),
        ]
        return near.filter { $0.1 <= $0.2 }.min { $0.1 / $0.2 < $1.1 / $1.2 }?.0
    }

    func setPreview(_ new: Edge?) {
        if preview != new { withAnimation(.snappy(duration: 0.15)) { preview = new } }
    }

    /// Let go over an edge: docked there and shown.
    func dock(at new: Edge) {
        withAnimation(.snappy(duration: 0.22)) {
            preview = nil
            edge = new
            shown = true
        }
    }

    /// The playlist's own window, while it is open.
    static weak var floatingWindow: NSWindow?
}

// MARK: - The docked panel

/// The playlist docked in the main window: a header (drag it to another edge, or away to float; float and
/// hide buttons) over the playlist itself.
struct DockedPlaylist: View {
    let model: ProjectModel
    @Bindable private var dock = PlaylistDock.shared
    @Environment(\.openWindow) private var openWindow
    @ViewState private var dragging = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            PlaylistView(model: model, docked: true)
        }
        .background(.background.secondary)
        .opacity(dragging ? 0.6 : 1)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet").foregroundStyle(.secondary)
            Text(tr("재생 목록", "Playlist")).font(.callout.weight(.medium))
            Spacer()
            Menu {
                ForEach(PlaylistDock.Edge.allCases) { edge in
                    Button {
                        dock.move(to: edge, openWindow)
                    } label: {
                        if edge == dock.edge { Label(edge.title, systemImage: "checkmark") } else { Text(edge.title) }
                    }
                }
            } label: {
                Image(systemName: "rectangle.3.group")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(tr("재생 목록 위치", "Playlist position"))
            Button { dock.move(to: .floating, openWindow) } label: {
                Image(systemName: "macwindow.on.rectangle")
            }
            .buttonStyle(.borderless)
            .help(tr("떠 있는 창으로 분리", "Float in its own window"))
            Button { withAnimation(.snappy(duration: 0.2)) { dock.shown = false } } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(tr("감추기 (⌘L)", "Hide (⌘L)"))
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .contentShape(Rectangle())
        .help(tr("끌어서 다른 가장자리로 옮기거나 밖으로 꺼내 떠 있는 창으로", "Drag to another edge, or away to float"))
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { _ in
                    dragging = true
                    dock.setPreview(dock.edge(at: NSEvent.mouseLocation))
                }
                .onEnded { _ in
                    dragging = false
                    let point = NSEvent.mouseLocation
                    if let edge = dock.edge(at: point) {
                        dock.dock(at: edge)
                    } else {
                        dock.preview = nil
                        dock.floatAt = point
                        dock.move(to: .floating, openWindow)
                    }
                }
        )
    }
}

/// The bar between a docked panel and the rest: drag it to resize the panel.
struct DockDivider: View {
    let edge: PlaylistDock.Edge
    /// The largest size the window leaves the panel now.
    let limit: CGFloat
    @Bindable private var dock = PlaylistDock.shared
    @ViewState private var start: Double?

    init(_ edge: PlaylistDock.Edge, limit: CGFloat) {
        self.edge = edge
        self.limit = limit
    }

    var body: some View {
        Divider()
            .frame(width: edge.isSide ? 7 : nil, height: edge.isSide ? nil : 7)
            .frame(maxWidth: edge.isSide ? nil : .infinity, maxHeight: edge.isSide ? .infinity : nil)
            .contentShape(Rectangle())
            .pointerStyle(edge.isSide ? .columnResize : .rowResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let current = edge.isSide ? dock.width : dock.height
                        let s = start ?? min(current, Double(limit))
                        start = s
                        let delta: Double = switch edge {
                        case .left: value.translation.width
                        case .right: -value.translation.width
                        case .top: value.translation.height
                        default: -value.translation.height
                        }
                        let size = min(max(s + delta, PlaylistDock.minSize), max(Double(limit), PlaylistDock.minSize))
                        if edge.isSide { dock.width = size } else { dock.height = size }
                    }
                    .onEnded { _ in start = nil }
            )
    }
}

extension PlaylistDock {
    static let minSize: Double = 160
}

/// Over the main window while the playlist is dragged near an edge: where it will dock.
struct DockPreview: View {
    let dock: PlaylistDock
    /// The size it would take there.
    let size: CGSize
    /// The main panel's width (with its edge): the playlist docks beside it, so the place is shown beside it too.
    var leading: CGFloat = 0

    var body: some View {
        GeometryReader { full in
            if let edge = dock.preview {
                let geo = (size: CGSize(width: max(full.size.width - leading, 0), height: full.size.height), x: leading)
                let w = min(size.width, geo.size.width * 0.6), h = min(size.height, geo.size.height * 0.6)
                let rect: CGRect = switch edge {
                case .left: CGRect(x: 0, y: 0, width: w, height: geo.size.height)
                case .right: CGRect(x: geo.size.width - w, y: 0, width: w, height: geo.size.height)
                case .top: CGRect(x: 0, y: 0, width: geo.size.width, height: h)
                default: CGRect(x: 0, y: geo.size.height - h, width: geo.size.width, height: h)
                }
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2))
                    .frame(width: rect.width - 8, height: rect.height - 8)
                    .position(x: geo.x + rect.midX, y: rect.midY)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Dragging the floating window

/// Watches the playlist window while it is dragged by its title bar: near an edge of the main window the
/// place is shown there (and the window turns see-through); let go there, it docks and the window closes.
@MainActor
final class DockDragWatch {
    private var timer: Timer?

    func start(_ window: NSWindow) {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak window] _ in
            MainActor.assumeIsolated { self?.tick(window) }
        }
        RunLoop.main.add(timer, forMode: .common)  // the window is dragged in an event-tracking loop
        self.timer = timer
    }

    private func tick(_ window: NSWindow?) {
        let dock = PlaylistDock.shared
        guard let window else { stop(); return }
        if NSEvent.pressedMouseButtons & 1 == 0 {  // let go
            stop()
            window.alphaValue = 1
            if let edge = dock.preview {
                dock.dock(at: edge)
                window.close()
            }
            return
        }
        let edge = dock.edge(at: NSEvent.mouseLocation)
        dock.setPreview(edge)
        window.alphaValue = edge == nil ? 1 : 0.55
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }
}
