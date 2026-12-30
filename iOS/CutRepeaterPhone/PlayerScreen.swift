import AVFoundation
import AVKit
import SwiftUI

/// The study screen, after TrajectoryView: the picture or waveform reaching the edges with the subtitle over it
/// (as in a film), a thin progress bar, then a wide area that is either the gesture pad (the remote page's
/// gestures: tap = play/pause, double tap = V, swipe left / right = previous / next sentence, swipe up = again)
/// or the sentence list — two fingers swiped sideways switch between them — and a floating glass pill of
/// commands with the accent play button in the middle.
struct PlayerScreen: View {
    private var player: PhonePlayer { .shared }
    @Environment(\.dismiss) private var dismiss
    /// 0 = gesture pad, 1 = sentence list (UserDefaults `playerPage`).
    @AppStorage("playerPage") private var page = 0
    /// While two fingers drag sideways: how far.
    @State private var drag: CGFloat = 0
    /// When a two-finger swipe last started: the pad ignores the one-finger swipe it also sees.
    @State private var twoFingerStart = Date.distantPast
    /// Video items: 0 = the picture, 1 = the waveform (two fingers swiped sideways over the picture).
    @AppStorage("mediaPage") private var mediaPage = 0
    @State private var mediaDrag: CGFloat = 0
    @State private var mediaTwoFingerStart = Date.distantPast
    /// Pulled down from the media: how far the screen follows the finger (nil = not a pull, e.g. a scrub).
    @State private var pull: CGFloat = 0
    @State private var mediaGesture = MediaGesture.undecided
    /// Full screen, sideways (`LandscapePlayer`): turning the phone, unless rotation is locked.
    @State private var landscape = false
    @AppStorage("rotationLock") private var rotationLock = false
    enum MediaGesture: Equatable { case undecided, none, pull(CGFloat), page(CGFloat) }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                media
                ProgressBar().padding(.horizontal, 16).padding(.top, 12)
                pageIndicator
                pages
            }
            commands.padding(.horizontal, 16).padding(.bottom, 8)
        }
        .clipShape(RoundedRectangle(cornerRadius: pull > 0 ? 28 : 0))
        .offset(y: pull)
        .overlay(alignment: .top) {
            if let message = player.message {
                Toast(text: message).padding(.top, 56)
                    .onTapGesture { player.message = nil }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: player.message)
        .fullScreenCover(isPresented: $landscape) {
            LandscapePlayer(isPresented: $landscape).presentationBackground(.clear)  // fades away over the player
        }
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            #if DEBUG
            // -landscape YES: full screen sideways once loaded (the simulator cannot be turned from the command line).
            if UserDefaults.standard.bool(forKey: "landscape") {
                Task { try? await Task.sleep(for: .seconds(3)); enterLandscape() }
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if !rotationLock, !landscape, UIDevice.current.orientation.isLandscape { enterLandscape() }
        }
        #if DEBUG
        // -previewTV YES: the TV's screen over the top of the player, 16:9 (the simulator has no AirPlay).
        .overlay(alignment: .top) {
            if UserDefaults.standard.bool(forKey: "previewTV") {
                GeometryReader { geo in TVScreen().frame(width: geo.size.width, height: geo.size.width * 9 / 16) }
            }
        }
        #endif
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    /// Full screen without the cover's slide: the screen turning is the animation.
    private func enterLandscape() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { landscape = true }
    }

    private var header: some View {
        HStack(spacing: 10) {
            IconButton(systemImage: "chevron.down", label: tr("닫기", "Close"), size: 40, bordered: true) { dismiss() }
            VStack(spacing: 1) {
                Text(player.item?.title ?? "").font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(subtitleLine).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity)
            AirPlayButton().frame(width: 36, height: 40)
            RotationLockButton(size: 40)
            // The screen subtitle is a double tap on the pad; showing the whole list only matters with the list.
            if page == 1 {
                IconButton(systemImage: player.revealList ? "text.alignleft" : "text.redaction",
                           label: tr("문장 목록 모두 보기", "Show whole list"), on: player.revealList, size: 40) {
                    player.revealList.toggle()
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
    }

    private var subtitleLine: String {
        guard player.item != nil else { return "" }
        let kind: String
        switch player.item.flatMap({ MediaSource(string: $0.source) }) {
        case .youtube: kind = "YouTube"
        case .podcast: kind = tr("팟캐스트", "Podcast")
        case .file(let url): kind = url.pathExtension.uppercased()
        case nil: kind = ""
        }
        if let preparing = player.preparing { return kind + " · " + preparing + "…" }
        return kind + tr(" · 문장 \(player.currentSegment + 1) / \(player.cuts.count + 1)",
                         " · Sentence \(player.currentSegment + 1) of \(player.cuts.count + 1)")
    }

    private var showsWaveform: Bool { !player.showsVideo || mediaPage == 1 }

    /// The picture or the waveform reaching the edges, the subtitle over it as in a film. For a video the
    /// waveform is a page to its right (two fingers sideways); boundaries are edited on the waveform.
    private var media: some View {
        ZStack(alignment: .bottom) {
            Theme.media
            if player.showsVideo {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        VideoLayer(player: player.playback.player).frame(width: geo.size.width)
                        WaveformEditor(twoFingerStart: mediaTwoFingerStart).frame(width: geo.size.width)
                    }
                    .offset(x: -CGFloat(mediaPage) * geo.size.width + mediaDrag)
                    .animation(.snappy, value: mediaPage)
                }
                .clipped()
            } else {
                WaveformEditor(twoFingerStart: .distantPast)
            }
            subtitleBand.allowsHitTesting(false)
            if let loading = player.loading {
                VStack(spacing: 12) {
                    ProgressView().tint(Theme.accent).controlSize(.large)
                    Text(loading).font(.footnote).foregroundStyle(.white).shadow(color: .black, radius: 3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.ground.opacity(0.6))
            }
        }
        .overlay(alignment: .top) {
            if showsWaveform && player.loading == nil && !player.isDraft { CutEditBar().padding(.top, 8) }
        }
        .overlay(alignment: .topLeading) {
            if player.showsVideo {
                HStack(spacing: 4) {
                    ForEach(0..<2) { i in
                        Circle().fill(i == mediaPage ? Theme.accent : Color.white.opacity(0.35)).frame(width: 5, height: 5)
                    }
                }
                .padding(10)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            // Made in the background while it plays: what is being done now.
            if let preparing = player.preparing, player.loading == nil {
                PreparingChip(text: preparing).padding(.top, 8)
            }
        }
        .frame(height: player.showsVideo ? 230 : 200)
        .clipped()
        // One UIKit pan for both, decided by the fingers: one finger pulled down makes the screen follow it
        // (far enough or flicked, back to the playlists); two fingers sideways switch picture ↔ waveform.
        // (Two nested pans made SwiftUI hold each back for the other, so neither worked.)
        .gesture(MediaPan { phase, touches, t, velocity, width in
            switch phase {
            case .began, .changed:
                if mediaGesture == .undecided {
                    if touches >= 2 {
                        if player.showsVideo { mediaGesture = .page(t.width); mediaTwoFingerStart = Date() }
                        else { mediaGesture = .none }
                    } else if hypot(t.width, t.height) > 10 {
                        mediaGesture = t.height > 0 && t.height > 2 * abs(t.width) && !player.waveformPinching
                            ? .pull(t.height) : .none
                    }
                }
                switch mediaGesture {
                case .pull(let from): pull = max(0, t.height - from + 10)
                case .page(let from):
                    let dx = t.width - from
                    if !player.waveformPinching && abs(dx) > 24 { player.waveformSwiping = true }
                    mediaDrag = player.waveformPinching ? 0
                        : (mediaPage == 0 && dx > 0) || (mediaPage == 1 && dx < 0) ? dx / 4 : dx
                default: break
                }
            case .ended:
                defer { mediaGesture = .undecided }
                switch mediaGesture {
                case .pull:
                    // The way the finger is going when it lets go decides: moving up brings the screen back
                    // wherever it is, a flick down closes it; held still, how far it was pulled.
                    let closes = velocity < -150 ? false : velocity > 600 ? true : pull > 120
                    if closes { dismiss() } else { withAnimation(.snappy) { pull = 0 } }
                case .page(let from):
                    player.waveformSwiping = false
                    let dx = player.waveformPinching ? 0 : t.width - from
                    withAnimation(.snappy) {
                        if dx < -width / 5 { mediaPage = 1 } else if dx > width / 5 { mediaPage = 0 }
                        mediaDrag = 0
                    }
                    if mediaPage == 0 { player.selectedCut = nil }
                default: break
                }
            }
        })
    }

    private var subtitleBand: some View { SubtitleOverlay() }

    private var pageIndicator: some View {
        HStack(spacing: 6) {
            ForEach(0..<2) { i in
                Capsule().fill(i == page ? Theme.accent : Color.white.opacity(0.3))
                    .frame(width: i == page ? 18 : 6, height: 6)
            }
        }
        .padding(.vertical, 10)
        .animation(.snappy, value: page)
    }

    /// The pad and the list side by side; two fingers swiped sideways move between them.
    private var pages: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                GesturePad(twoFingerStart: twoFingerStart).frame(width: geo.size.width)
                SentenceList(twoFingerStart: twoFingerStart).frame(width: geo.size.width)
            }
            .offset(x: -CGFloat(page) * geo.size.width + drag)
            .animation(.snappy, value: page)
            .gesture(TwoFingerSwipe { phase, dx in
                switch phase {
                case .began:
                    twoFingerStart = Date()
                case .changed:
                    // Rubber band past either end.
                    let limit = geo.size.width
                    drag = (page == 0 && dx > 0) || (page == 1 && dx < 0) ? dx / 4 : max(-limit, min(limit, dx))
                case .ended:
                    let threshold = geo.size.width / 5
                    withAnimation(.snappy) {
                        if dx < -threshold { page = 1 } else if dx > threshold { page = 0 }
                        drag = 0
                    }
                }
            })
        }
        .clipped()
    }

    private var commands: some View {
        HStack {
            IconButton(systemImage: "backward.end.fill", label: tr("이전 문장", "Previous sentence")) { player.goToSegment(offset: -1) }
            Spacer(minLength: 0)
            IconButton(systemImage: "gobackward", label: tr("다시", "Again")) { player.replay() }
            Spacer(minLength: 0)
            PlayButton(playing: player.playback.isPlaying) { player.togglePlay() }
            Spacer(minLength: 0)
            IconButton(systemImage: "forward.end.fill", label: tr("다음 문장", "Next sentence")) { player.goToSegment(offset: 1) }
            Spacer(minLength: 0)
            IconButton(systemImage: player.repeatMode ? "repeat.1" : "arrow.right",
                       label: player.repeatMode ? tr("반복 재생", "Repeat") : tr("연속 재생", "Continuous"),
                       on: player.repeatMode) { player.toggleMode() }
            Spacer(minLength: 0)
            IconButton(systemImage: isBookmarked ? "bookmark.fill" : "bookmark", label: tr("북마크", "Bookmark"),
                       on: isBookmarked, tint: Theme.bookmark) { player.toggleBookmark() }
        }
        .padding(.horizontal, 10)
        .frame(height: 72)
        .liquidGlass(cornerRadius: 36)
    }

    private var isBookmarked: Bool {
        player.bookmarked.indices.contains(player.currentSegment) && player.bookmarked[player.currentSegment]
    }
}

/// A thin bar for the whole item with the time on either side; tap or drag to move the playhead.
struct ProgressBar: View {
    private var player: PhonePlayer { .shared }
    @State private var scrub: Double?

    var body: some View {
        let duration = max(player.playback.duration, 0.001)
        let fraction = min(max((scrub ?? player.playback.currentTime) / duration, 0), 1)
        VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14)).frame(height: 4)
                    Capsule().fill(Theme.accent).frame(width: geo.size.width * fraction, height: 4)
                    Circle().fill(.white).frame(width: 14, height: 14)
                        .offset(x: geo.size.width * fraction - 7)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { scrub = Double(min(max($0.location.x / geo.size.width, 0), 1)) * duration }
                    .onEnded { _ in
                        if let scrub { player.playback.seek(to: scrub) }
                        scrub = nil
                    })
            }
            .frame(height: 16)
            HStack {
                Text(EntryRow.time(scrub ?? player.playback.currentTime))
                Spacer()
                Text(EntryRow.time(player.playback.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Theme.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("재생 위치", "Position"))
        .accessibilityValue(EntryRow.time(player.playback.currentTime))
    }
}

/// The remote page's gestures over the whole area; what was done shows briefly in an accent ring.
struct GesturePad: View {
    let twoFingerStart: Date
    /// Landscape full screen: no hints, and a swipe down leaves it.
    var compact = false
    var onSwipeDown: (() -> Void)?
    /// A gesture was done (its icon shows).
    var onGesture: (() -> Void)?
    private var player: PhonePlayer { .shared }
    @State private var flash: String?

    var body: some View {
        VStack(spacing: 22) {
            ZStack {
                if let flash {
                    ZStack {
                        Circle().fill(Theme.accent.opacity(0.12))
                        Circle().strokeBorder(Theme.accent.opacity(0.45))
                        Image(systemName: flash)
                            .font(.system(size: 38, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .frame(width: 96, height: 96)
            .animation(.snappy(duration: 0.2), value: flash)
            if !compact { hints }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, compact ? 0 : 96)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 30).onEnded { value in
            // A two-finger swipe switches pages; it is not a sentence swipe too.
            guard Date().timeIntervalSince(twoFingerStart) > 1 else { return }
            let dx = value.translation.width, dy = value.translation.height
            if abs(dx) > abs(dy) {
                // As on the remote page: swipe left = D (next), right = A (previous), like turning a page.
                player.goToSegment(offset: dx < 0 ? 1 : -1)
                show(dx < 0 ? "forward.end.fill" : "backward.end.fill")
            } else if dy < 0 {
                player.replay()
                show("gobackward")
            } else if let onSwipeDown {
                onSwipeDown()
            }
        })
        .onTapGesture(count: 2) {
            player.showSubtitles.toggle()
            show(player.showSubtitles ? "captions.bubble.fill" : "captions.bubble")
        }
        .onTapGesture {
            player.togglePlay()
            show(player.playback.isPlaying ? "play.fill" : "pause.fill")
        }
    }

    private var hints: some View {
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 10) {
            GridRow { hint(tr("탭: 재생 / 정지", "Tap: play / pause")); hint(tr("두 번 탭: 자막", "Double tap: subtitle")) }
            GridRow { hint(tr("← 쓸기: 다음 문장", "Swipe ←: next")); hint(tr("→ 쓸기: 이전 문장", "Swipe →: previous")) }
            GridRow { hint(tr("↑ 쓸기: 다시", "Swipe ↑: again")); hint(tr("두 손가락 ←: 문장 목록", "Two fingers ←: sentences")) }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(Theme.muted).lineLimit(1).minimumScaleFactor(0.8)
    }

    private func show(_ symbol: String) {
        flash = symbol
        onGesture?()
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            if flash == symbol { flash = nil }
        }
    }
}

/// Every sentence, masked as in LangRepeater unless the whole list is shown; the current one in the middle.
/// Swipe right on a row to bookmark it, left to mark it X.
struct SentenceList: View {
    /// When a two-finger swipe last started: the rows' own swipe actions (UIKit) take two fingers too, so a
    /// page swipe would bookmark or mark the row under it.
    let twoFingerStart: Date
    private var player: PhonePlayer { .shared }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(texts.enumerated()), id: \.offset) { i, text in
                    row(i, text).id(i)
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(i == player.currentSegment ? Theme.selected : .clear)
                                .padding(.horizontal, 8)
                        )
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18))
                        .contentShape(Rectangle())
                        .onTapGesture { player.goToSegment(i) }
                        .swipeActions(edge: .leading) {
                            Button { if !paging { player.toggleBookmark(i) } } label: { Image(systemName: "bookmark") }.tint(Theme.bookmark)
                        }
                        .swipeActions(edge: .trailing) {
                            Button { if !paging { player.toggleSkip(i) } } label: { Image(systemName: "xmark") }.tint(.gray)
                        }
                }
                Color.clear.frame(height: 90).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onChange(of: player.currentSegment) { _, i in
                withAnimation { proxy.scrollTo(i, anchor: .center) }
            }
            .onChange(of: player.revealList) { proxy.scrollTo(player.currentSegment, anchor: .center) }
            .onAppear { proxy.scrollTo(player.currentSegment, anchor: .center) }
        }
    }

    private var paging: Bool { Date().timeIntervalSince(twoFingerStart) < 1.5 }

    private var texts: [String] {
        player.sentenceTexts.isEmpty ? Array(repeating: "", count: player.cuts.count + 1) : player.sentenceTexts
    }

    private func row(_ i: Int, _ text: String) -> some View {
        let skipped = player.skipped.indices.contains(i) && player.skipped[i]
        let bookmarked = player.bookmarked.indices.contains(i) && player.bookmarked[i]
        let current = i == player.currentSegment
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(i + 1)")
                .font(.caption.monospacedDigit().weight(bookmarked || current ? .semibold : .regular))
                .foregroundStyle(bookmarked ? Theme.bookmark : current ? Theme.accent : Color(white: 0.62))
                .frame(minWidth: 26, alignment: .trailing)
            Text(player.revealList || text.isEmpty ? text : SubtitleMask.masked(text, separator: player.separator))
                .font(.system(size: 15))
                .kerning(0.2)
                .strikethrough(skipped)
                .foregroundStyle(skipped ? Color(white: 0.55) : .white)
        }
    }
}

/// Picture from the shared AVPlayer.
struct VideoLayer: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.isUserInteractionEnabled = false  // the gestures over it are SwiftUI's
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        if UIApplication.shared.applicationState != .background { view.playerLayer.player = player }
    }

    /// In the background iOS pauses a player that shows its picture in a layer, so the layer lets go of the
    /// player there (the sound goes on, locked too) and takes it back on returning.
    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var detached: AVPlayer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.addObserver(self, selector: #selector(foreground), name: UIApplication.willEnterForegroundNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError() }

        @objc private func background() {
            detached = playerLayer.player
            playerLayer.player = nil
        }

        @objc private func foreground() {
            if let detached { playerLayer.player = detached }
            detached = nil
        }
    }
}


/// A few seconds of the waveform around the playhead, where boundaries are edited. Tap a boundary to select it
/// (edit mode); only the selected boundary can then be dragged. Press and hold to add one there; drag elsewhere
/// to move the playhead, tap to go there; pinch to zoom.
struct WaveformEditor: View {
    /// When a two-finger swipe last started: what one finger did just before it is undone.
    let twoFingerStart: Date
    /// Drawing scale (the TV draws everything larger, crisp); padding above and below the bars (nil: room for
    /// the edit bar and the subtitle, as on the phone).
    var scale: CGFloat = 1
    var insets: (top: CGFloat, bottom: CGFloat)?
    private var player: PhonePlayer { .shared }
    /// Seconds across the view (pinch), UserDefaults `waveformSpan`.
    @AppStorage("waveformSpan") private var span = 16.0
    /// How close (points) a touch must be to a boundary to take it.
    private let reach: CGFloat = 22
    /// A jump of the playhead (back to the sentence start, to another sentence) slides over this long.
    private static let jumpDuration = 0.28

    private enum Drag { case cut(Int, from: Double), scrub(from: Double), ignored }
    @State private var drag: Drag?
    @State private var pinchFrom: Double?
    @State private var pinchStart: CGFloat = 1
    /// The playhead jumped: the view slides from `from` to `to` (begun at `at`).
    @State private var jump: (from: Double, to: Double, at: Date)?

    var body: some View {
        GeometryReader { geo in
            // What the canvas draws, read here so a change (the waveform arriving, an edit, a seek while
            // paused) redraws it: reads inside the canvas's drawing are not observed.
            let _ = (player.envelope != nil, player.cuts, player.bookmarked, player.skipped, player.selectedCut,
                     player.playback.currentSegment, player.playback.currentTime, player.playback.duration)
            TimelineView(.animation(paused: !player.playback.isPlaying && jump == nil)) { timeline in
                Canvas { context, size in
                    var context = context
                    context.scaleBy(x: scale, y: scale)
                    draw(context, CGSize(width: size.width / scale, height: size.height / scale), now: shownTime(timeline.date))
                }
            }
            .padding(.top, insets?.top ?? 54)
            .padding(.bottom, insets?.bottom ?? (player.showSubtitles || player.selectedCut != nil ? 70 : 14))
            .overlay {
                if player.envelopeMissing {
                    Text(tr("파형이 없습니다. 맥에서 이 항목을 연 뒤 동기화하세요.", "No waveform yet. Open this item on the Mac, then sync."))
                        .font(.footnote).foregroundStyle(Theme.muted).multilineTextAlignment(.center).padding(.horizontal, 40)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap($0.location.x, width: geo.size.width) })
            .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { value in
                dragChanged(value, width: geo.size.width)
            }.onEnded { _ in drag = nil })
            .simultaneousGesture(MagnifyGesture().onChanged { value in
                if pinchFrom == nil {
                    // Two fingers moving together sideways switch to the picture; only fingers moving
                    // apart or together by a clear amount zoom.
                    guard !player.waveformSwiping, abs(log(value.magnification)) > 0.12 else { return }
                    pinchFrom = span
                    pinchStart = value.magnification
                    undoDrag()
                    player.waveformPinching = true
                }
                span = min(max(pinchFrom! * pinchStart / value.magnification, 3), 120)
            }.onEnded { _ in
                pinchFrom = nil
                Task { try? await Task.sleep(for: .milliseconds(300)); player.waveformPinching = false }
            })
            .gesture(LongPressAt { point in
                if player.addCut(at: time(at: point.x, width: geo.size.width)) {
                    player.playback.pause()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            })
        }
        .onChange(of: player.playback.currentTime) { old, new in
            // Not while a finger moves the playhead: that already follows the finger.
            guard abs(new - old) > 0.4, drag == nil else { return }
            let from = jump.map { shownTime(Date(), $0) } ?? old
            let started = Date()
            jump = (from, new, started)
            Task {
                try? await Task.sleep(for: .seconds(Self.jumpDuration))
                if jump?.at == started { jump = nil }
            }
        }
    }

    /// The time at the centre: the player's own clock while playing (smooth at the display's frame rate),
    /// sliding during a jump.
    private func shownTime(_ date: Date) -> Double {
        if let jump { return shownTime(date, jump) }
        let playback = player.playback
        if playback.isPlaying {
            let t = playback.player.currentTime().seconds
            if t.isFinite, abs(t - playback.currentTime) < 1 { return t }
        }
        return playback.currentTime
    }

    private func shownTime(_ date: Date, _ jump: (from: Double, to: Double, at: Date)) -> Double {
        let p = min(max(date.timeIntervalSince(jump.at) / Self.jumpDuration, 0), 1)
        let eased = 1 - pow(1 - p, 3)
        return jump.from + (jump.to - jump.from) * eased
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        player.playback.currentTime - span / 2 + Double(x / width) * span
    }

    private func x(of time: Double, width: CGFloat) -> CGFloat {
        CGFloat((time - player.playback.currentTime + span / 2) / span) * width
    }

    /// The boundary nearest to `x`, if within reach.
    private func cut(near x: CGFloat, width: CGFloat) -> Int? {
        let near = player.cuts.indices.min { abs(self.x(of: player.cuts[$0], width: width) - x) < abs(self.x(of: player.cuts[$1], width: width) - x) }
        guard let near, abs(self.x(of: player.cuts[near], width: width) - x) <= reach else { return nil }
        return near
    }

    private func tap(_ x: CGFloat, width: CGFloat) {
        if !player.isDraft, let i = cut(near: x, width: width) {  // boundaries are edited once they are made
            player.selectedCut = i
            player.playback.pause()
            player.playback.seek(to: player.cuts[i])
            UISelectionFeedbackGenerator().selectionChanged()
        } else if player.selectedCut != nil {
            player.selectedCut = nil
        } else {
            player.playback.seek(to: time(at: x, width: width))
        }
    }

    /// Puts back what one finger did once a second finger shows it was a pinch or a page swipe.
    private func undoDrag() {
        switch drag {
        case .cut(let i, let from): player.moveCut(i, to: from)
        case .scrub(let from): player.playback.seek(to: from)
        default: break
        }
        drag = .ignored
    }

    private func dragChanged(_ value: DragGesture.Value, width: CGFloat) {
        if pinchFrom != nil || Date().timeIntervalSince(twoFingerStart) < 1 {
            undoDrag()
            return
        }
        let dt = Double(value.translation.width / width) * span
        if drag == nil, abs(value.translation.height) > abs(value.translation.width) {
            drag = .ignored  // pulling down closes the player
            return
        }
        if drag == nil {
            // Only the selected boundary moves; anywhere else the finger moves the playhead.
            if let i = player.selectedCut, cut(near: value.startLocation.x, width: width) == i {
                player.playback.pause()
                drag = .cut(i, from: player.cuts[i])
            } else {
                drag = .scrub(from: player.playback.currentTime)
            }
        }
        switch drag {
        case .cut(let i, let from): player.moveCut(i, to: from + dt)
        case .scrub(let from): player.playback.seek(to: from - dt)
        default: break
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, now: Double) {
        let start = now - span / 2
        let mid = 20 + (size.height - 20) / 2
        let toX = { (t: Double) in CGFloat((t - start) / self.span) * size.width }
        if let env = player.envelope {
            // Bars on a fixed time grid, so they slide with the sound instead of shimmering as the time changes.
            let pitch: CGFloat = 3
            let bin = span * Double(pitch / size.width)
            var t = (start / bin).rounded(.down) * bin
            let hopsPerBin = max(Int((bin / env.hop).rounded()), 1)
            let scale = ((size.height - 20) / 2 - 2) / CGFloat(env.maxPeak)
            while t < start + span + bin {
                let a = Int((t / env.hop).rounded())
                if a >= 0, a < env.count {
                    var p: Float = 0
                    for i in a..<min(a + hopsPerBin, env.count) { p = max(p, env.peak[i]) }
                    let h = max(CGFloat(p) * scale, 1)
                    context.fill(Path(roundedRect: CGRect(x: toX(t), y: mid - h, width: 2, height: h * 2), cornerRadius: 1),
                                 with: .color(Theme.accent.opacity(t < now ? 0.9 : 0.4)))
                }
                t += bin
            }
        }
        let cuts = player.cuts
        // As on the Mac's timeline: bookmarked sentences tinted green below the number band (a line along its
        // top), X sentences darkened with a cross, the current one tinted, and each number in a capsule.
        let band: CGFloat = 20
        var i = cuts.firstIndex { $0 > start } ?? cuts.count
        while i <= cuts.count {
            let a = i == 0 ? 0 : cuts[i - 1]
            guard a < start + span else { break }
            let b = i < cuts.count ? cuts[i] : player.playback.duration
            let x0 = toX(max(a, start)), x1 = toX(min(b, start + span))
            defer { i += 1 }
            guard x1 > x0 else { continue }
            let bookmarked = player.bookmarked.indices.contains(i) && player.bookmarked[i]
            let skipped = player.skipped.indices.contains(i) && player.skipped[i]
            let current = i == player.currentSegment
            if bookmarked {
                context.fill(Path(CGRect(x: x0, y: band, width: x1 - x0, height: 3)), with: .color(.green))
                context.fill(Path(CGRect(x: x0, y: band + 3, width: x1 - x0, height: size.height - band - 3)), with: .color(.green.opacity(0.2)))
            }
            if skipped {
                context.fill(Path(CGRect(x: x0, y: band, width: x1 - x0, height: size.height - band)), with: .color(.black.opacity(0.65)))
                if x1 - x0 > 30 {
                    context.draw(Text(Image(systemName: "xmark")).font(.system(size: 18, weight: .bold)).foregroundStyle(.white.opacity(0.6)),
                                 at: CGPoint(x: (x0 + x1) / 2, y: band + (size.height - band) / 2))
                }
            }
            if current {
                context.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(.blue.opacity(0.18)))
            }
            guard x1 - x0 > 22 else { continue }
            let label = context.resolve(Text("\(i + 1)").font(.caption.monospacedDigit().weight(.semibold))
                .strikethrough(skipped)
                .foregroundStyle(current || bookmarked ? Color.white : skipped ? Color.secondary : Color.white))
            let textSize = label.measure(in: CGSize(width: 200, height: band))
            let capsule = CGRect(x: (x0 + x1) / 2 - textSize.width / 2 - 6, y: band / 2 - textSize.height / 2 - 1,
                                 width: textSize.width + 12, height: textSize.height + 2)
            let fill: Color = current ? (skipped ? .gray : .blue) : bookmarked ? .green : skipped ? .clear : .blue.opacity(0.25)
            context.fill(Path(roundedRect: capsule, cornerRadius: capsule.height / 2), with: .color(fill))
            if current && bookmarked {
                context.stroke(Path(roundedRect: capsule, cornerRadius: capsule.height / 2), with: .color(.green), lineWidth: 2)
            }
            context.draw(label, at: CGPoint(x: capsule.midX, y: capsule.midY))
        }
        for (i, cut) in cuts.enumerated() where cut > start && cut < start + span {
            let x = toX(cut)
            let line = Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height)) }
            // As on the Mac's timeline: red, the selected one orange and wider.
            let selected = i == player.selectedCut
            context.stroke(line, with: .color(selected ? .orange : .red), lineWidth: selected ? 3 : 2)
        }
        // The Mac's playhead: a thin yellow line with a triangular handle at the top.
        let px = size.width / 2
        context.fill(Path(CGRect(x: px - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.yellow))
        context.fill(Path { p in
            p.move(to: CGPoint(x: px - 6, y: 0)); p.addLine(to: CGPoint(x: px + 6, y: 0)); p.addLine(to: CGPoint(x: px, y: 9)); p.closeSubpath()
        }, with: .color(.yellow))
    }
}

/// The current sentence's subtitle, as in a film; while a boundary is selected, the end of the sentence before it
/// and the start of the one after, on two lines. Over the phone's media and on the TV (larger, `scale`).
struct SubtitleOverlay: View {
    var scale: CGFloat = 1
    private var player: PhonePlayer { .shared }

    var body: some View {
        if let context = player.selectedCutContext {
            // As on the Mac: the end of the sentence before the boundary over the start of the one after,
            // with the boundary's colour between them, as wide as the longer line.
            VStack(spacing: 10 * scale) {
                Text(context.before.isEmpty ? "—" : context.before)
                    .lineLimit(1).truncationMode(.head)
                    .foregroundStyle(.white.opacity(0.75))
                Text(context.after.isEmpty ? "—" : context.after)
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(.white)
            }
            .overlay { Rectangle().fill(Color.orange).frame(height: 2 * scale) }
            .font(.system(size: 15 * scale, weight: .semibold))
            .shadow(color: .black, radius: 2 * scale)
            .padding(.horizontal, 12 * scale).padding(.vertical, 6 * scale)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8 * scale))
            .padding(.horizontal, 12 * scale).padding(.bottom, 12 * scale)
        } else if player.showSubtitles, let text = player.currentSubtitle {
            Text(text)
                .font(.system(size: 18 * scale, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2 * scale, y: 1 * scale)
                .lineLimit(3)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12 * scale).padding(.vertical, 8 * scale)
                .background(RoundedRectangle(cornerRadius: 8 * scale).fill(.black.opacity(0.62)))
                .padding(.horizontal, 12 * scale).padding(.bottom, 12 * scale)
        }
    }
}

/// AirPlay: the picture (or the sound) to a TV or speaker, through the system's route menu.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = true
        view.tintColor = .white
        view.activeTintColor = UIColor(Theme.accent)
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// A small glass chip with a spinner: what the background preparation is doing.
struct PreparingChip: View {
    let text: String

    var body: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini).tint(Theme.accent)
            Text(text + "…").font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(.white).lineLimit(1)
        }
        .padding(.horizontal, 12).frame(height: 28)
        .glassPanel(cornerRadius: 14)
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}

/// Over the waveform: with a boundary selected, nudge it by 0.01 s, delete it or finish; otherwise add one at the playhead.
struct CutEditBar: View {
    private var player: PhonePlayer { .shared }

    var body: some View {
        if let i = player.selectedCut, player.cuts.indices.contains(i) {
            HStack(spacing: 6) {
                IconButton(systemImage: "chevron.left", label: tr("0.01초 앞으로", "0.01 s earlier"), size: 36) { player.nudgeCut(steps: -1) }
                Text(String(format: "%@.%02d", EntryRow.time(player.cuts[i]), Int((player.cuts[i] * 100).rounded()) % 100))
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .frame(minWidth: 64)
                IconButton(systemImage: "chevron.right", label: tr("0.01초 뒤로", "0.01 s later"), size: 36) { player.nudgeCut(steps: 1) }
                IconButton(systemImage: "trash", label: tr("구분선 삭제", "Delete boundary"), tint: Theme.warn, size: 36) {
                    player.removeCut(i)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                IconButton(systemImage: "checkmark", label: tr("완료", "Done"), on: true, size: 36) { player.selectedCut = nil }
            }
            .padding(.horizontal, 6)
            .frame(height: 44)
            .glassPanel(cornerRadius: 22)
        } else {
            HStack {
                Spacer()
                IconButton(systemImage: "scissors", label: tr("재생 위치에 구분선 추가", "Add a boundary at the playhead"), size: 36) {
                    if player.addCut(at: player.playback.currentTime) {
                        player.playback.pause()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                }
                .glassPanel(cornerRadius: 18)
            }
            .padding(.horizontal, 10)
        }
    }
}

/// Press and hold (UIKit, so the place is known): the point where it began.
struct LongPressAt: UIGestureRecognizerRepresentable {
    let action: (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let press = UILongPressGestureRecognizer()
        press.minimumPressDuration = 0.45
        press.allowableMovement = 8
        press.delegate = context.coordinator
        return press
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> TwoFingerSwipe.Coordinator { TwoFingerSwipe.Coordinator() }

    func handleUIGestureRecognizerAction(_ press: UILongPressGestureRecognizer, context: Context) {
        if press.state == .began { action(context.converter.localLocation) }
    }
}

/// One or two fingers moving over the media (in window space): the pull-down and the page swipe.
/// It never takes the touches from the waveform's own taps, drags and pinches.
struct MediaPan: UIGestureRecognizerRepresentable {
    enum Phase { case began, changed, ended }
    /// Phase, number of touches, translation, vertical velocity, width of the view.
    let action: (Phase, Int, CGSize, CGFloat, CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let t = pan.translation(in: nil)
        let size = CGSize(width: t.x, height: t.y)
        let width = pan.view?.bounds.width ?? 390
        switch pan.state {
        case .began: action(.began, pan.numberOfTouches, size, 0, width)
        case .changed: action(.changed, pan.numberOfTouches, size, 0, width)
        case .ended, .cancelled, .failed: action(.ended, pan.numberOfTouches, size, pan.velocity(in: nil).y, width)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// A sideways swipe with two fingers (UIKit, so it can run alongside the list's scrolling and the pad's taps).
struct TwoFingerSwipe: UIGestureRecognizerRepresentable {
    enum Phase { case began, changed, ended }
    let action: (Phase, CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = context.coordinator
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let t = pan.translation(in: pan.view)
        switch pan.state {
        case .began:
            context.coordinator.holdRowSwipes(in: pan.view?.window)
            action(.began, 0)
        case .changed: action(.changed, abs(t.x) > abs(t.y) ? t.x : 0)
        case .ended, .cancelled, .failed:
            context.coordinator.releaseRowSwipes()
            action(.ended, abs(t.x) > abs(t.y) ? t.x : 0)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        /// A list's row swipe (bookmark, X) takes two fingers too: switched off while the page swipe goes on
        /// (switching it off also cancels a swipe already begun, closing the row again).
        private var held: [UIGestureRecognizer] = []

        func holdRowSwipes(in root: UIView?) {
            guard let root else { return }
            var stack = [root]
            while let view = stack.popLast() {
                if view is UICollectionView || view is UITableView {
                    for g in view.gestureRecognizers ?? [] where g.isEnabled && String(describing: type(of: g)).contains("Swipe") {
                        g.isEnabled = false
                        held.append(g)
                    }
                }
                stack.append(contentsOf: view.subviews)
            }
            #if DEBUG
            print("two-finger swipe: holding", held.map { String(describing: type(of: $0)) })
            #endif
        }

        func releaseRowSwipes() {
            for g in held { g.isEnabled = true }
            held = []
        }
    }
}
