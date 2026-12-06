import AppKit
import SwiftUI

/// Multi-row timeline. The whole file is laid out over as many rows as needed so that even the
/// shortest sentence has room for its number; each row covers an equal slice of time.
/// A row is a number band, film strip (video only) and waveform.
///
/// Mouse: drag = move the playhead; click a number = play that sentence; ⌥-drag on a boundary =
/// move it; click a boundary = select it; double-click = add a boundary.
struct TimelineView: View {
    let model: ProjectModel
    let zoom: Double

    @ViewState private var width: CGFloat = 0
    @ViewState private var drag: DragMode?
    @ViewState private var hover: CGPoint?

    private enum DragMode {
        case scrub
        case cut(index: Int, origin: Double)
        case label(startTime: Double)
    }

    /// Row geometry derived once per render.
    private struct Layout {
        var rows: Int
        var visible: Int
        var rowDuration: Double
        var rowWidth: CGFloat      // width of a row (less the scrollbar when scrolling)
        var rowHeight: CGFloat
        var scrolls: Bool { rows > visible }
    }

    static let labelHeight: CGFloat = 20
    static let filmHeight: CGFloat = 36
    static let waveHeight: CGFloat = 52
    static let rowSpacing: CGFloat = 6
    static func rowHeight(video: Bool) -> CGFloat { labelHeight + (video ? filmHeight : 0) + waveHeight }
    /// Space a sentence needs so its number fits comfortably.
    static let minSegmentWidth: CGFloat = 30
    static let maxVisibleRows = 5
    static let maxVisibleRowsVideo = 3  // leave room for the picture
    static let maxRows = 1000
    static let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    private let hitSlop: CGFloat = 6

    private var duration: Double { max(model.duration, 0.001) }

    private var layout: Layout {
        var rows = 1
        if width > 0 {
            let bounds = [0.0] + model.cuts + [duration]
            // Room for the numbers of all but the shortest few sentences (one stray tiny sentence
            // must not multiply the row count).
            let lengths = zip(bounds, bounds.dropFirst()).map { $1 - $0 }.sorted()
            let short = lengths.isEmpty ? duration : lengths[lengths.count / 20]
            let needed = max(width, Self.minSegmentWidth * CGFloat(duration / max(short, 1.0)))
            rows = min(max(Int((needed * zoom / width).rounded(.up)), 1), Self.maxRows)
        }
        let visible = min(rows, model.hasVideo ? Self.maxVisibleRowsVideo : Self.maxVisibleRows)
        let rowWidth = max(1, rows > visible ? width - Self.scrollerWidth : width)
        return Layout(rows: rows, visible: visible, rowDuration: duration / Double(rows), rowWidth: rowWidth,
                      rowHeight: Self.rowHeight(video: model.hasVideo))
    }

    var body: some View {
        let layout = layout
        // Lazy, so only the rows on screen are rebuilt when thumbnails arrive or the playhead moves.
        let content = LazyVStack(spacing: Self.rowSpacing) {
            ForEach(0..<layout.rows, id: \.self) { r in
                TimelineRow(model: model, t0: Double(r) * layout.rowDuration,
                            t1: Double(r + 1) * layout.rowDuration, width: layout.rowWidth,
                            height: layout.rowHeight, isLast: r == layout.rows - 1)
                    .frame(width: layout.rowWidth, height: layout.rowHeight)
                    .id(r)
            }
        }
        .frame(width: layout.rowWidth, alignment: .leading)
        .overlay(alignment: .topLeading) { hoverIndicator(layout) }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hover = p
            case .ended: hover = nil
            }
        }
        .gesture(dragGesture(layout))
        .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { value in
                let hit = locate(value.location, layout)
                guard !hit.inLabels else { return }
                if model.addCut(at: hit.time) != nil { model.playback.seek(to: hit.time) }
            }
        )
        let height = CGFloat(layout.visible) * layout.rowHeight + CGFloat(layout.visible - 1) * Self.rowSpacing
        // Measure the space offered on an empty view and draw the rows on top of it, so the rows'
        // own size can never feed back into the measured width.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
            .overlay(alignment: .topLeading) {
                Group {
                    if layout.scrolls {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical) {
                                content.background(AlwaysShowScroller())
                            }
                            .background(
                                RowFollower(playback: model.playback, rowDuration: layout.rowDuration,
                                            rows: layout.rows, enabled: drag == nil, proxy: proxy)
                            )
                        }
                    } else {
                        content
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .clipped()
            }
    }

    // MARK: Hover

    /// A faint line and time badge under the mouse pointer.
    @ViewBuilder
    private func hoverIndicator(_ layout: Layout) -> some View {
        if let p = hover, drag == nil {
            let hit = locate(p, layout)
            let top = CGFloat(hit.row) * (layout.rowHeight + Self.rowSpacing)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 1, height: layout.rowHeight)
                    .offset(x: hit.xInRow, y: top)
                TimeBadge(time: hit.time, color: Color(white: 0.15), textColor: .white)
                    .offset(x: badgeX(hit.xInRow, layout), y: top + Self.labelHeight + 2)
            }
            .allowsHitTesting(false)
        }
    }

    private func badgeX(_ x: CGFloat, _ layout: Layout) -> CGFloat {
        let badgeWidth: CGFloat = 70
        return x + 6 + badgeWidth > layout.rowWidth ? x - 6 - badgeWidth : x + 6
    }

    // MARK: Hit testing

    private func locate(_ p: CGPoint, _ layout: Layout)
        -> (row: Int, time: Double, xInRow: CGFloat, inLabels: Bool) {
        let pitch = layout.rowHeight + Self.rowSpacing
        let row = min(max(Int(p.y / pitch), 0), layout.rows - 1)
        let x = min(max(p.x, 0), layout.rowWidth)
        let t = (Double(row) + Double(x / layout.rowWidth)) * layout.rowDuration
        return (row, min(t, duration), x, p.y - CGFloat(row) * pitch < Self.labelHeight)
    }

    /// The boundary under the pointer (same row, within a few points), if any.
    private func cutNear(_ p: CGPoint, _ layout: Layout) -> Int? {
        let hit = locate(p, layout)
        let t0 = Double(hit.row) * layout.rowDuration
        return model.cuts.enumerated()
            .filter { $0.element >= t0 && $0.element <= t0 + layout.rowDuration }
            .map { ($0.offset, abs(CGFloat(($0.element - t0) / layout.rowDuration) * layout.rowWidth - hit.xInRow)) }
            .filter { $0.1 <= hitSlop }
            .min { $0.1 < $1.1 }?.0
    }

    // MARK: Gestures

    private func dragGesture(_ layout: Layout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let hit = locate(value.location, layout)
                if drag == nil {
                    let start = locate(value.startLocation, layout)
                    let nearCut = cutNear(value.startLocation, layout)
                    if NSEvent.modifierFlags.contains(.option), let c = nearCut {
                        model.playback.pause()
                        drag = .cut(index: c, origin: model.cuts[c])
                        model.selectedCut = c
                    } else if start.inLabels {
                        drag = .label(startTime: start.time)
                    } else {
                        model.playback.pause()
                        drag = .scrub
                        model.selectedCut = nearCut  // clicking a line selects it (for ⌥←/→, Delete)
                        model.playback.seek(to: hit.time)
                    }
                    return
                }
                switch drag {
                case .cut(let i, let origin):
                    // Move in whole steps (frames / 10 ms) relative to where the line started.
                    let step = model.stepDuration
                    let steps = ((hit.time - origin) / step).rounded()
                    model.moveCut(i, to: origin + steps * step)
                    model.playback.seek(to: model.cuts[i])
                case .label:
                    if abs(value.translation.width) > 3 || abs(value.translation.height) > 3 {
                        model.playback.pause()
                        drag = .scrub
                        model.playback.seek(to: hit.time)
                    }
                case .scrub:
                    model.playback.seek(to: hit.time)
                case nil:
                    break
                }
            }
            .onEnded { _ in
                if case .label(let t) = drag {
                    model.goToSegment(model.segmentIndex(at: t))  // plays from its start
                }
                drag = nil
            }
    }
}

/// Forces the enclosing NSScrollView to show a permanent (legacy-style) vertical scrollbar instead
/// of the overlay scroller that only appears while scrolling.
private struct AlwaysShowScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { Self.configure(view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { Self.configure(view) }
    }

    private static func configure(_ view: NSView) {
        guard let scrollView = view.enclosingScrollView else { return }
        scrollView.scrollerStyle = .legacy
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
    }
}

/// Small rounded time label used for the hover position and the moving playhead.
struct TimeBadge: View {
    let time: Double
    var color: Color = .yellow
    var textColor: Color = .black

    var body: some View {
        Text(formatTime(time))
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(textColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

/// mm:ss.ff (hundredths), or h:mm:ss.ff past an hour.
func formatTime(_ t: Double) -> String {
    let total = max(0, t)
    let h = Int(total) / 3600
    let m = Int(total) / 60 % 60
    let s = Int(total) % 60
    let cs = min(99, Int(((total - floor(total)) * 100).rounded(.down)))
    return h > 0 ? String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
                 : String(format: "%02d:%02d.%02d", m, s, cs)
}

// MARK: - Row

private struct TimelineRow: View {
    let model: ProjectModel
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat
    let isLast: Bool

    private func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / (t1 - t0)) * width }

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Color(nsColor: .windowBackgroundColor)
                    .frame(height: TimelineView.labelHeight)
                if model.hasVideo {
                    FilmStrip(frames: model.frames, aspect: model.info?.aspect ?? 16.0 / 9.0, t0: t0, t1: t1)
                        .equatable()
                        .frame(width: width, height: TimelineView.filmHeight)
                }
                WaveformStrip(envelope: model.envelope, t0: t0, t1: t1, threshold: model.silenceThreshold)
                    .equatable()
                    .frame(width: width, height: TimelineView.waveHeight)
            }

            skipOverlay

            SegmentLabels(model: model, playback: model.playback, t0: t0, t1: t1, width: width, height: height)

            ForEach(Array(model.cuts.enumerated()), id: \.offset) { i, t in
                if t >= t0 && t <= t1 {
                    let selected = model.selectedCut == i
                    Rectangle()
                        .fill(selected ? Color.orange : Color.red)
                        .frame(width: selected ? 3 : 2, height: height)
                        .offset(x: x(t) - (selected ? 1.5 : 1))
                }
            }

            Playhead(playback: model.playback, t0: t0, t1: t1, width: width, height: height, isLast: isLast)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(false)
    }
}

extension TimelineRow {
    /// Darkens sentences marked with X (below the number band).
    fileprivate var skipOverlay: some View {
        let bounds = [0.0] + model.cuts + [max(model.duration, 0.001)]
        return ZStack(alignment: .topLeading) {
            ForEach(0..<min(model.skipped.count, bounds.count - 1), id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if model.skipped[i], b > a {
                    let x0 = CGFloat((a - t0) / (t1 - t0)) * width
                    let x1 = CGFloat((b - t0) / (t1 - t0)) * width
                    ZStack {
                        Color.black.opacity(0.65)
                        Image(systemName: "xmark")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                            .opacity(x1 - x0 > 30 ? 1 : 0)
                    }
                    .frame(width: max(0, x1 - x0), height: height - TimelineView.labelHeight)
                    .offset(x: x0, y: TimelineView.labelHeight)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }
}

/// Sentence numbers in the top band, with the sentence under the playhead highlighted.
/// Sentences marked with X show a struck-through grey number.
private struct SegmentLabels: View {
    let model: ProjectModel
    let playback: PlaybackController
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat

    private func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / (t1 - t0)) * width }

    var body: some View {
        let bounds = [0.0] + model.cuts + [max(model.duration, 0.001)]
        let current = playback.currentSegment
        ZStack(alignment: .topLeading) {
            ForEach(0..<(bounds.count - 1), id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if b > a {
                    let x0 = x(a), x1 = x(b)
                    let isCurrent = i == current
                    let isSkipped = model.skipped.indices.contains(i) && model.skipped[i]
                    ZStack(alignment: .top) {
                        if isCurrent {
                            Color.accentColor.opacity(0.18)
                        }
                        Text("\(i + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .strikethrough(isSkipped)
                            .foregroundStyle(isCurrent ? Color.white : (isSkipped ? Color.secondary : Color.primary))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(isCurrent ? (isSkipped ? Color.gray : Color.accentColor)
                                                  : (isSkipped ? Color.clear : Color.accentColor.opacity(0.25)),
                                        in: Capsule())
                            .fixedSize()
                            .frame(height: TimelineView.labelHeight)
                            .opacity(x1 - x0 > 22 ? 1 : 0)
                    }
                    .frame(width: max(0, x1 - x0), height: height, alignment: .top)
                    .offset(x: x0)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }
}

/// Video thumbnails for one row's time slice, evenly spaced. Equatable so playhead updates skip it.
private struct FilmStrip: View, Equatable {
    let frames: [TimedFrame]
    let aspect: Double
    let t0: Double
    let t1: Double

    static func == (a: FilmStrip, b: FilmStrip) -> Bool {
        a.aspect == b.aspect && a.t0 == b.t0 && a.t1 == b.t1 && a.frames.count == b.frames.count
            && zip(a.frames, b.frames).allSatisfy { $0.time == $1.time && $0.image === $1.image }
    }

    private func image(near t: Double) -> NSImage? {
        frames.filter { $0.image != nil }.min { abs($0.time - t) < abs($1.time - t) }?.image
    }

    var body: some View {
        GeometryReader { geo in
            let cells = max(1, Int((geo.size.width / (geo.size.height * aspect)).rounded()))
            let cellWidth = geo.size.width / CGFloat(cells)
            HStack(spacing: 0) {
                ForEach(0..<cells, id: \.self) { c in
                    let t = t0 + (Double(c) + 0.5) / Double(cells) * (t1 - t0)
                    Group {
                        if let image = image(near: t) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Color.gray.opacity(0.25)
                        }
                    }
                    .frame(width: cellWidth, height: geo.size.height)
                    .clipped()
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(.black.opacity(0.5)).frame(width: 1)
                    }
                }
            }
        }
        .background(Color.black)
    }
}

/// The playback crosshair: a yellow line with a triangular handle, drawn in the row it falls in.
/// While the playhead is being moved (drag, keys) it also shows the current time.
private struct Playhead: View {
    let playback: PlaybackController
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat
    let isLast: Bool

    var body: some View {
        let t = playback.currentTime
        if t >= t0 && (t < t1 || (isLast && t <= t1 + 0.001)) {
            let x = CGFloat((t - t0) / (t1 - t0)) * width
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: 1.5, height: height)
                    Triangle()
                        .fill(Color.yellow)
                        .frame(width: 12, height: 9)
                }
                .frame(width: 12)
                .offset(x: x - 6)
                if playback.isMoving {
                    TimeBadge(time: t)
                        .offset(x: x + 76 > width ? x - 76 : x + 8, y: TimelineView.labelHeight + 2)
                }
            }
        }
    }
}

struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

/// Scrolls the row containing the playhead into view when the timeline has more rows than fit.
private struct RowFollower: View {
    let playback: PlaybackController
    let rowDuration: Double
    let rows: Int
    let enabled: Bool
    let proxy: ScrollViewProxy

    var body: some View {
        let row = min(rows - 1, max(0, Int(playback.currentTime / max(rowDuration, 0.001))))
        // Keep the playhead's row in the middle of the visible rows (the first and last rows
        // stop at the edges, since the scroll view cannot go further).
        Color.clear
            .onChange(of: row) { _, r in
                guard enabled else { return }
                proxy.scrollTo(r, anchor: .center)
            }
            .onChange(of: rows) { proxy.scrollTo(row, anchor: .center) }  // zoom changed
            .onAppear { proxy.scrollTo(row, anchor: .center) }
    }
}
