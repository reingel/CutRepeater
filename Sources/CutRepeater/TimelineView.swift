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
    /// Rows on screen, from the panel's height (dragged in ContentView). When the file needs
    /// fewer rows, it is spread over this many, so the panel is always full.
    let visibleRows: Int

    @ViewState private var width: CGFloat = 0
    @ViewState private var drag: DragMode?
    /// Multi-row scrolling, all through SwiftUI (an AppKit snap fought its offsets and jittered).
    @ViewState private var scrollPosition = ScrollPosition()
    @ViewState private var scrollState = ScrollState(offset: 0, maxOffset: 0)
    @ViewState private var scrollPhase: ScrollPhase = .idle
    @ViewState private var snapTask: Task<Void, Never>?

    struct ScrollState: Equatable {
        var offset: CGFloat
        var maxOffset: CGFloat
    }

    /// Once a scroll has come to rest (a mouse wheel reports no end, so: no change for a moment),
    /// lines the rows up with the top, so none is left cut in half.
    private func scheduleSnap(pitch: CGFloat) {
        snapTask?.cancel()
        snapTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, scrollPhase == .idle, drag == nil, NSEvent.pressedMouseButtons == 0,
                  pitch > 0 else { return }
            let y = scrollState.offset
            let target = min(max((y / pitch).rounded() * pitch, 0), scrollState.maxOffset)
            guard abs(target - y) > 0.5 else { return }
            withAnimation(.easeOut(duration: 0.12)) { scrollPosition.scrollTo(y: target) }
        }
    }

    private enum DragMode {
        case scrub
        /// Grabbed a boundary; it moves once the pointer has travelled a few points (a click only selects).
        case cut(index: Int, origin: Double, startTime: Double, moved: Bool)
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
    /// Rows on screen until the panel is resized (UserDefaults `timelineRowsAudio` / `timelineRowsVideo`).
    static let defaultVisibleRows = 5
    static let defaultVisibleRowsVideo = 3  // leave room for the picture
    static let maxRows = 1000
    static let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    private let hitSlop: CGFloat = 6

    private var duration: Double { max(model.duration, 0.001) }

    private var layout: Layout {
        let visible = min(max(visibleRows, 1), Self.maxRows)
        var rows = visible
        if width > 0 {
            // Room for the numbers of all but the shortest few sentences (one stray tiny sentence
            // must not multiply the row count).
            let needed = max(width, Self.minSegmentWidth * CGFloat(duration / model.shortSentence))
            rows = min(max(Int((needed * zoom / width).rounded(.up)), visible), Self.maxRows)
        }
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
                    .equatable()
                    .frame(width: layout.rowWidth, height: layout.rowHeight)
                    .id(r)
            }
        }
        .frame(width: layout.rowWidth, alignment: .leading)
        .overlay {
            // Right-click (or ⌃-click): on a boundary, select it and offer to delete it; anywhere,
            // offer to delete every boundary after the playhead.
            ContextMenuCatcher { p in
                var items: [(String, () -> Void)] = []
                if let c = cutNear(p, layout) {
                    model.selectedCut = c
                    items.append((tr("구분선 삭제", "Delete Boundary"), { model.removeCut(c) }))
                }
                // The sentence under the pointer: X mark and bookmark (as X / B do at the playhead).
                let i = model.segmentIndex(at: locate(p, layout).time)
                if model.skipped.indices.contains(i), model.bookmarked.indices.contains(i) {
                    items.append((model.skipped[i] ? tr("\(i + 1)번 문장 미재생 표시 해제 (X)", "Unmark Sentence \(i + 1) as Skipped (X)")
                                                   : tr("\(i + 1)번 문장 미재생 표시 (X)", "Mark Sentence \(i + 1) as Skipped (X)"),
                                  { model.toggleSkip(i) }))
                    items.append((model.bookmarked[i] ? tr("\(i + 1)번 문장 북마크 해제 (B)", "Remove Bookmark from Sentence \(i + 1) (B)")
                                                      : tr("\(i + 1)번 문장 북마크 (B)", "Bookmark Sentence \(i + 1) (B)"),
                                  { model.toggleBookmark(i) }))
                }
                let t = model.playback.currentTime + 0.01  // a boundary at the playhead stays
                let after = model.cuts.count - (model.cuts.firstIndex(where: { $0 > t }) ?? model.cuts.count)
                if after > 0 {
                    items.append((tr("재생 위치(\(formatTime(t))) 이후 구분선 모두 삭제 (\(after)개)",
                                     "Delete All \(after) Boundaries After the Playhead (\(formatTime(t)))"),
                                  { Self.confirmRemoving(after, at: t, model: model) }))
                }
                return items
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            // Over a boundary (outside the number strip) the pointer turns into ↔: dragging moves it.
            if case .active(let p) = phase, drag == nil {
                if !locate(p, layout).inLabels, cutNear(p, layout) != nil {
                    NSCursor.resizeLeftRight.set()
                } else {
                    NSCursor.arrow.set()
                }
            } else if drag == nil {
                NSCursor.arrow.set()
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
                        let pitch = layout.rowHeight + Self.rowSpacing
                        ScrollView(.vertical) {
                            content.background(AlwaysShowScroller())
                        }
                        .scrollPosition($scrollPosition)
                        .onScrollGeometryChange(for: ScrollState.self, of: {
                            ScrollState(offset: $0.contentOffset.y,
                                        maxOffset: max(0, $0.contentSize.height - $0.containerSize.height))
                        }) { _, state in
                            scrollState = state
                            scheduleSnap(pitch: pitch)
                        }
                        .onScrollPhaseChange { _, phase in
                            scrollPhase = phase
                            if phase == .idle { scheduleSnap(pitch: pitch) }
                        }
                        .background(
                            RowFollower(playback: model.playback, model: model,
                                        rowDuration: layout.rowDuration, rows: layout.rows,
                                        visibleRows: layout.visible, enabled: drag == nil,
                                        scrollToRow: { row, animated in
                                            // Exactly at the row's top (pixel offset), so the snap
                                            // below has nothing to correct.
                                            let y = min(CGFloat(row) * pitch, scrollState.maxOffset > 0 ? scrollState.maxOffset : .greatestFiniteMagnitude)
                                            if animated {
                                                withAnimation(.easeOut(duration: 0.18)) { scrollPosition.scrollTo(y: y) }
                                            } else {
                                                scrollPosition.scrollTo(y: y)
                                            }
                                        },
                                        ready: model.envelope != nil)
                        )
                    } else {
                        content
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .clipped()
            }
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

    @MainActor
    private static func confirmRemoving(_ count: Int, at time: Double, model: ProjectModel) {
        let alert = NSAlert()
        alert.messageText = tr("구분선 \(count)개를 삭제할까요?", "Delete \(count) boundaries?")
        alert.informativeText = tr("\(formatTime(time)) 이후가 한 문장이 됩니다. 되돌릴 수 없습니다.",
                                   "Everything after \(formatTime(time)) becomes one sentence. This can't be undone.")
        alert.addButton(withTitle: tr("삭제", "Delete"))
        alert.addButton(withTitle: tr("취소", "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn { model.removeCuts(after: time) }
    }

    private func dragGesture(_ layout: Layout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let hit = locate(value.location, layout)
                if drag == nil {
                    let start = locate(value.startLocation, layout)
                    let nearCut = cutNear(value.startLocation, layout)
                    if let c = nearCut, !start.inLabels || NSEvent.modifierFlags.contains(.option) {
                        // On a boundary: select it, and drag it if the pointer moves.
                        model.playback.pause()
                        drag = .cut(index: c, origin: model.cuts[c], startTime: start.time, moved: false)
                        model.selectedCut = c
                        model.editingCut = true
                    } else if start.inLabels {
                        drag = .label(startTime: start.time)
                    } else {
                        model.playback.pause()
                        drag = .scrub
                        model.selectedCut = nil
                        model.playback.seek(to: hit.time)
                    }
                    return
                }
                switch drag {
                case .cut(let i, let origin, let startTime, let moved):
                    guard moved || abs(value.translation.width) > 2 || abs(value.translation.height) > 2 else { return }
                    if !moved { drag = .cut(index: i, origin: origin, startTime: startTime, moved: true) }
                    // Move by the pointer's travel, in whole steps (frames / 10 ms), so the line
                    // doesn't jump to the pointer when it was grabbed a few points off.
                    let step = model.stepDuration
                    let steps = ((hit.time - startTime) / step).rounded()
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
                } else if case .cut(let i, _, _, false) = drag, model.cuts.indices.contains(i) {
                    model.playback.seek(to: model.cuts[i])  // a click on a line: select it, playhead on it
                }
                drag = nil
            }
    }
}

/// Forces the enclosing NSScrollView to show a permanent (legacy-style) vertical scrollbar instead
/// of the overlay scroller that only appears while scrolling.
private struct AlwaysShowScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ConfiguringView() }

    func updateNSView(_ view: NSView, context: Context) {}

    /// Configures the scroll view once it is inside one (not on every SwiftUI update).
    private final class ConfiguringView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .legacy
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = false
        }
    }
}

/// A transparent AppKit layer that takes only right-clicks (and ⌃-clicks) and shows the menu
/// `items` gives for that point (top-left origin); every other mouse event passes through.
private struct ContextMenuCatcher: NSViewRepresentable {
    let items: (CGPoint) -> [(String, () -> Void)]?

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) { view.items = items }

    final class CatcherView: NSView {
        var items: ((CGPoint) -> [(String, () -> Void)]?)?
        private var actions: [() -> Void] = []

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let secondary = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return secondary ? super.hitTest(point) : nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let p = convert(event.locationInWindow, from: nil)
            guard let entries = items?(p), !entries.isEmpty else { return nil }
            let menu = NSMenu()
            actions = entries.map(\.1)
            for (i, entry) in entries.enumerated() {
                let item = NSMenuItem(title: entry.0, action: #selector(run(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                menu.addItem(item)
            }
            return menu
        }

        @objc private func run(_ sender: NSMenuItem) {
            if actions.indices.contains(sender.tag) { actions[sender.tag]() }
        }
    }
}

/// Small rounded time label used for the moving playhead.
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

private struct TimelineRow: View, Equatable {
    let model: ProjectModel
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat
    let isLast: Bool

    private func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / (t1 - t0)) * width }

    /// Indices of the cuts that can fall in this row (those between its sentences).
    private var cutRange: Range<Int> {
        let segs = model.segments(in: t0, t1)
        return max(0, segs.lowerBound - 1)..<min(model.cuts.count, segs.upperBound)
    }

    static func == (a: TimelineRow, b: TimelineRow) -> Bool {
        a.model === b.model && a.t0 == b.t0 && a.t1 == b.t1 && a.width == b.width
            && a.height == b.height && a.isLast == b.isLast
    }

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

            bookmarkOverlay
            skipOverlay

            SegmentLabels(model: model, playback: model.playback, t0: t0, t1: t1, width: width, height: height)

            // Boundaries in this row: cut i is the start of sentence i + 1.
            let cuts = model.cuts
            ForEach(cutRange, id: \.self) { i in
                let t = cuts[i]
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
    /// Tints bookmarked sentences (B) green below the number band, with a line along the top.
    fileprivate var bookmarkOverlay: some View {
        let bounds = model.bounds
        let marks = model.bookmarked
        let range = model.segments(in: t0, t1).clamped(to: 0..<min(marks.count, bounds.count - 1))
        return ZStack(alignment: .topLeading) {
            ForEach(range, id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if marks[i], b > a {
                    let x0 = CGFloat((a - t0) / (t1 - t0)) * width
                    let x1 = CGFloat((b - t0) / (t1 - t0)) * width
                    VStack(spacing: 0) {
                        Color.green.frame(height: 3)
                        Color.green.opacity(0.2)
                    }
                    .frame(width: max(0, x1 - x0), height: height - TimelineView.labelHeight)
                    .offset(x: x0, y: TimelineView.labelHeight)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }

    /// Darkens sentences marked with X (below the number band).
    fileprivate var skipOverlay: some View {
        let bounds = model.bounds
        let skipped = model.skipped
        let range = model.segments(in: t0, t1).clamped(to: 0..<min(skipped.count, bounds.count - 1))
        return ZStack(alignment: .topLeading) {
            ForEach(range, id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if skipped[i], b > a {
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

/// Sentence numbers in the top band. Sentences marked with X show a struck-through grey number,
/// bookmarked ones a green capsule.
/// The sentence under the playhead is drawn by `CurrentSentenceMark`, so a change of sentence
/// redraws only that, not every number.
private struct SegmentLabels: View {
    let model: ProjectModel
    let playback: PlaybackController
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let bounds = model.bounds
        let skipped = model.skipped
        let bookmarked = model.bookmarked
        let range = model.segments(in: t0, t1).clamped(to: 0..<(bounds.count - 1))
        ZStack(alignment: .topLeading) {
            ForEach(range, id: \.self) { i in
                SegmentLabel(index: i, bounds: bounds, t0: t0, t1: t1, width: width, height: height,
                             isCurrent: false, isSkipped: skipped.indices.contains(i) && skipped[i],
                             isBookmarked: bookmarked.indices.contains(i) && bookmarked[i])
            }
            CurrentSentenceMark(playback: playback, range: range, bounds: bounds, skipped: skipped,
                                bookmarked: bookmarked, t0: t0, t1: t1, width: width, height: height)
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }
}

/// Highlight and number of the sentence under the playhead, when it lies in this row.
private struct CurrentSentenceMark: View {
    let playback: PlaybackController
    let range: Range<Int>
    let bounds: [Double]
    let skipped: [Bool]
    let bookmarked: [Bool]
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let i = playback.currentSegment
        if range.contains(i) {
            SegmentLabel(index: i, bounds: bounds, t0: t0, t1: t1, width: width, height: height,
                         isCurrent: true, isSkipped: skipped.indices.contains(i) && skipped[i],
                         isBookmarked: bookmarked.indices.contains(i) && bookmarked[i])
        }
    }
}

/// One sentence's number (and, when current, its tinted background) within a row.
private struct SegmentLabel: View {
    let index: Int
    let bounds: [Double]
    let t0: Double
    let t1: Double
    let width: CGFloat
    let height: CGFloat
    let isCurrent: Bool
    let isSkipped: Bool
    let isBookmarked: Bool

    private func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / (t1 - t0)) * width }

    var body: some View {
        let a = max(bounds[index], t0), b = min(bounds[index + 1], t1)
        if b > a {
            let x0 = x(a), x1 = x(b)
            ZStack(alignment: .top) {
                if isCurrent {
                    Color.accentColor.opacity(0.18)
                }
                Text("\(index + 1)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .strikethrough(isSkipped)
                    .foregroundStyle(isCurrent ? Color.white
                                     : isBookmarked ? Color.white : (isSkipped ? Color.secondary : Color.primary))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(isCurrent ? (isSkipped ? Color.gray : Color.accentColor)
                                          : isBookmarked ? Color.green
                                          : (isSkipped ? Color.clear : Color.accentColor.opacity(0.25)),
                                in: Capsule())
                    // The current sentence's capsule takes the accent colour; keep a green ring for its bookmark.
                    .overlay { if isCurrent && isBookmarked { Capsule().stroke(Color.green, lineWidth: 2) } }
                    .fixedSize()
                    .frame(height: TimelineView.labelHeight)
                    .opacity(x1 - x0 > 22 ? 1 : 0)
            }
            .frame(width: max(0, x1 - x0), height: height, alignment: .top)
            .offset(x: x0)
        }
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

/// Keeps the playhead in view when the timeline has more rows than fit.
/// - When the sentence changes (next sentence, ↑/↓, number click, ...) the row where it starts is
///   brought to the middle with a quick animation.
/// - Within a sentence nothing scrolls, so one spanning two rows does not jump twice; only if the
///   playhead leaves the rows on screen is its row brought to the middle.
private struct RowFollower: View {
    let playback: PlaybackController
    let model: ProjectModel
    let rowDuration: Double
    let rows: Int
    let visibleRows: Int
    let enabled: Bool
    /// Scrolls so `row` is the top one (animated or not).
    let scrollToRow: (Int, Bool) -> Void
    var ready = true

    /// The row last put in the middle (an estimate of what is on screen).
    @ViewState private var centered = 0

    private func row(at t: Double) -> Int { min(rows - 1, max(0, Int(t / max(rowDuration, 0.001)))) }

    private func center(_ r: Int, animated: Bool) {
        // Where the view actually ends up: the first and last rows stop at the edges.
        let half = visibleRows / 2
        centered = min(max(r, half), max(half, rows - 1 - (visibleRows - 1 - half)))
        if ProcessInfo.processInfo.environment["CUTREPEATER_DEBUG"] != nil {
            print(String(format: "scroll: row %d at %.2f s%@", r, playback.currentTime, animated ? " (animated)" : ""))
            fflush(stdout)
        }
        // The top row of that view, at the top: whole rows, also when an even number fit.
        let top = max(0, centered - half)
        scrollToRow(top, animated)
    }

    var body: some View {
        let row = row(at: playback.currentTime)
        let segment = playback.currentSegment
        Color.clear
            .onChange(of: segment) { _, s in
                guard enabled else { return }
                let start = model.bounds.indices.contains(s) ? model.bounds[s] : playback.currentTime
                center(self.row(at: start), animated: true)
            }
            .onChange(of: row) { _, r in
                guard enabled else { return }
                let half = visibleRows / 2
                if r < centered - half || r > centered + (visibleRows - 1 - half) {
                    center(r, animated: true)
                }
            }
            .onChange(of: rows) { center(row, animated: false) }  // zoom changed
            .onChange(of: visibleRows) { center(row, animated: false) }  // the panel resized
            .onAppear { center(row, animated: false) }
            .task(id: ready) {
                // Dev: CUTREPEATER_SCROLLTEST=1 scrolls through every row once, prints the time, quits.
                guard ready, ProcessInfo.processInfo.environment["CUTREPEATER_SCROLLTEST"] != nil else { return }
                try? await Task.sleep(for: .seconds(1))
                let start = Date()
                for r in 0..<rows {
                    scrollToRow(r, false)
                    try? await Task.sleep(for: .milliseconds(1))
                }
                let total = Date().timeIntervalSince(start)
                print(String(format: "scrolltest: %d rows in %.2f s (%.1f ms/row)", rows, total, total / Double(rows) * 1000))
                fflush(stdout)
                exit(0)
            }
    }
}
