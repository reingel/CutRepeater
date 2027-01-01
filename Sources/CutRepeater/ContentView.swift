import AppKit
import SwiftUI

struct ContentView: View {
    /// Owned by the app, so the menu commands (Open, Open Recent, YouTube) can reach it.
    @Bindable var model: ProjectModel
    private let recent = RecentStore.shared
    @Bindable private var remote = RemoteServer.shared
    @Environment(\.openWindow) private var openWindow
    @ViewState private var keyMonitor: Any?
    @ViewState private var wheelMonitor: Any?
    /// Timeline rows on screen, set by dragging the bar above the timeline (audio and video
    /// rows differ in height, so each keeps its own).
    @AppStorage("timelineRowsAudio") private var timelineRowsAudio = TimelineView.defaultVisibleRows
    @AppStorage("timelineRowsVideo") private var timelineRowsVideo = TimelineView.defaultVisibleRowsVideo
    @ViewState private var columnHeight: CGFloat = 0
    @ViewState private var resizeStartRows: Int?
    /// The left panel (buttons, mode, sentence list), ⌘B or the toolbar button, UserDefaults `showSidePanel`.
    @AppStorage("showSidePanel") private var showSidePanel = true
    /// The pointer moved over the playback area lately: its progress bar shows.
    @ViewState private var pointerActive = false
    @ViewState private var pointerTimer: Task<Void, Never>?
    private let dock = PlaylistDock.shared
    /// The window's content size (the docked playlist may take what the main area leaves).
    @ViewState private var contentSize: CGSize = .zero

    /// The main panel's width, dragged at its right edge (UserDefaults `sidePanelWidth`).
    @AppStorage("sidePanelWidth") private var storedPanelWidth: Double = 240
    @ViewState private var panelResizeStart: Double?
    private static let panelWidthRange: ClosedRange<Double> = 200...480

    /// As dragged, narrower when the window leaves less (the main area keeps its minimum width, and a playlist
    /// docked at the side its own).
    private var sidePanelWidth: CGFloat {
        let sideDock = dock.isShown(at: .left) || dock.isShown(at: .right) ? PlaylistDock.minSize : 0
        let room = contentSize.width > 0 ? Double(contentSize.width) - Self.minMainWidth - sideDock - 8 : storedPanelWidth
        return CGFloat(max(Self.panelWidthRange.lowerBound, min(storedPanelWidth, room)))
    }
    /// What the main column keeps beside a playlist docked at the left or right.
    private static let minMainWidth: CGFloat = 480

    /// The widest a playlist docked at the side may be now.
    private var dockWidthLimit: CGFloat {
        max(CGFloat(PlaylistDock.minSize), contentSize.width - (showSidePanel ? sidePanelWidth : 0) - Self.minMainWidth)
    }

    /// The tallest a playlist docked at the top or bottom may be now (the main area and a timeline row stay).
    private var dockHeightLimit: CGFloat {
        max(CGFloat(PlaylistDock.minSize), contentSize.height - Self.minMainHeight - Self.timelineChrome - timelinePitch - 20)
    }

    /// Where a docked playlist's area starts: beside the main panel.
    private var dockLeading: CGFloat { showSidePanel ? sidePanelWidth + 7 : 0 }

    private var dockWidth: CGFloat { min(CGFloat(dock.width), dockWidthLimit) }
    private var dockHeight: CGFloat { min(CGFloat(dock.height), dockHeightLimit) }

    var body: some View {
        chrome(VStack(spacing: 0) {
            layout
            Divider()
            statusBar
        })
    }

    /// The left panel, the main column and the docked playlist.
    private var layout: some View {
        HStack(spacing: 0) {
            if showSidePanel {
                sidePanel
                    .frame(width: sidePanelWidth)
                    .transition(.move(edge: .leading))
                panelDivider
            }
            if dock.isShown(at: .left) {
                DockedPlaylist(model: model).frame(width: dockWidth)
                DockDivider(.left, limit: dockWidthLimit)
            }
            VStack(spacing: 0) {
                if dock.isShown(at: .top) {
                    DockedPlaylist(model: model).frame(height: dockHeight)
                    DockDivider(.top, limit: dockHeightLimit)
                }
                mainColumn
                if dock.isShown(at: .bottom) {
                    DockDivider(.bottom, limit: dockHeightLimit)
                    DockedPlaylist(model: model).frame(height: dockHeight)
                }
            }
            if dock.isShown(at: .right) {
                DockDivider(.right, limit: dockWidthLimit)
                DockedPlaylist(model: model).frame(width: dockWidth)
            }
        }
        .overlay {
            DockPreview(dock: dock, size: CGSize(width: min(CGFloat(dock.width), dockWidthLimit),
                                                 height: min(CGFloat(dock.height), dockHeightLimit)),
                        leading: dockLeading)
        }
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { contentSize = $0 }
        .onChange(of: dockLeading, initial: true) { dock.leadingInset = dockLeading }
        .frame(minWidth: Self.minMainWidth + 260 + (showSidePanel ? Self.panelWidthRange.lowerBound : 0), minHeight: 600)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showSidePanel.toggle() }
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .help(showSidePanel ? tr("왼쪽 패널 감추기 (⌘B)", "Hide the left panel (⌘B)")
                                    : tr("왼쪽 패널 보기 (⌘B)", "Show the left panel (⌘B)"))
            }
            // The title in the middle (the window's own title, at the left after the button, is hidden).
            ToolbarItem(placement: .principal) {
                Text(windowTitle).font(.headline).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    /// The main panel's right edge: drag it to make the panel wider or narrower.
    private var panelDivider: some View {
        Divider()
            .frame(width: 7)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = panelResizeStart ?? Double(sidePanelWidth)
                        panelResizeStart = start
                        storedPanelWidth = min(max(start + value.translation.width, Self.panelWidthRange.lowerBound),
                                               Self.panelWidthRange.upperBound)
                    }
                    .onEnded { _ in panelResizeStart = nil }
            )
            .help(tr("드래그해 기본 패널 폭 조절", "Drag to resize the main panel"))
    }

    /// The main area over the timeline and the status bar.
    private var mainColumn: some View {
            VStack(spacing: 0) {
                // The main area takes whatever height the (possibly multi-row) timeline leaves.
                mainArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(minHeight: Self.minMainHeight)
                if model.info != nil, model.showTimeline {
                    timelineResizeBar
                    TimelineView(model: model, zoom: model.zoom, visibleRows: timelineRows)
                        .background(FrameReporter { model.timelineFrame = $0 })
                        .padding(.horizontal, 8)
                    zoomBar
                }
                // T hides the zoom bar with the timeline; the window's status bar stays.
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { columnHeight = $0 }
    }

    /// The window's behaviour: keys, alerts, sheets, drops, launch.
    private func chrome(_ view: some View) -> some View {
        view
        .background(MainWindowReporter())
        .navigationTitle(windowTitle)  // the Window menu, Mission Control
        .toolbar(removing: .title)  // shown in the middle of the toolbar instead (SwiftUI sets the window's title back)
        .alert(tr("오류", "Error"), isPresented: Binding(get: { model.errorMessage != nil },
                                           set: { if !$0 { model.errorMessage = nil } })) {
            Button(tr("확인", "OK")) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onAppear {
            installKeyMonitor()
            if ProcessInfo.processInfo.environment["CUTREPEATER_PLAYLIST_WINDOW"] == "1", !dock.isDocked {  // dev
                openWindow(id: PlaylistView.windowID)
            }
            remote.attach(model)
            // CUTREPEATER_OPEN=<file> opens a file at launch. (A plain path argument would make
            // AppKit treat it as a document and skip creating the main window.)
            let env = ProcessInfo.processInfo.environment
            if let z = env["CUTREPEATER_ZOOM"].flatMap(Double.init) { model.setZoom(z) }  // dev
            if env["CUTREPEATER_OPEN"] == nil {
                model.openLastFile()  // continue where the last session left off
            }
            model.syncWithPhone(quiet: true)  // once synced before: take what changed on the iPhone
            if let path = env["CUTREPEATER_OPEN"] {
                model.open(MediaSource(string: path) ?? .file(URL(fileURLWithPath: path)))
                // dev: CUTREPEATER_REPEAT=1|0 sets the mode, CUTREPEATER_PLAY=<n> plays sentence n once loaded.
                Task {
                    while model.envelope == nil || !model.playback.isReady {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    if let r = env["CUTREPEATER_REPEAT"] { model.repeatMode = r == "1" }
                    if let n = env["CUTREPEATER_PLAY"].flatMap(Int.init) {
                        model.goToSegment(n - 1)  // plays
                    }
                    // dev: CUTREPEATER_NAV="1,-1" = ↓, ↑ (one per second), printing the sentence reached.
                    for step in (env["CUTREPEATER_NAV"] ?? "").split(separator: ",").compactMap({ Int($0) }) {
                        try? await Task.sleep(for: .seconds(1))
                        model.goToSegment(offset: step)
                        try? await Task.sleep(for: .milliseconds(200))
                        print("nav \(step) → sentence \(model.currentSegment + 1)"); fflush(stdout)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.flushSave()
            model.syncWithPhoneAtQuit()
        }
        .dropDestination(for: URL.self) { urls, _ in
            // A YouTube or Apple Podcasts link dragged from the browser, or a media file.
            if urls.contains(where: { !$0.isFileURL && model.openLink($0.absoluteString) }) {
                return true
            }
            guard let url = urls.first(where: {
                $0.isFileURL && MediaService.supportedExtensions.contains($0.pathExtension.lowercased())
            }) else { return false }
            model.open(url)
            return true
        }
        .sheet(isPresented: $model.showLinkPrompt) {
            LinkOpenSheet { text in
                model.showLinkPrompt = false
                model.openLink(text)
            } onCancel: {
                model.showLinkPrompt = false
            }
        }
        .sheet(item: Binding(get: { model.podcastShowID.map(PodcastShow.init) },
                             set: { model.podcastShowID = $0?.id })) { show in
            PodcastEpisodeSheet(showID: show.id) { episode in
                model.podcastShowID = nil
                model.open(episode.source)
            } onCancel: {
                model.podcastShowID = nil
            }
        }
        .sheet(isPresented: $remote.showSheet) {
            RemoteSheet(server: remote) { remote.showSheet = false }
        }
        .onDisappear {
            model.flushSave()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        }
    }

    /// "<playlist> — <title>" while the open item is in the active playlist.
    private var windowTitle: String {
        guard let title = model.displayTitle else { return "CutRepeater" }
        let store = PlaylistStore.shared
        return store.position(of: model.source) != nil ? "\(store.active.name) — \(title)" : title
    }

    // MARK: Main area

    @ViewBuilder
    private var mainArea: some View {
        ZStack {
            Color.black
            if model.info == nil {
                if model.source == nil && !model.isBusy {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform").font(.system(size: 48))
                        Text(tr("Open 버튼(⌘O)으로 영상(.mp4) 또는 음성(.mp3) 파일을 열거나 창에 끌어다 놓으세요", "Open a video (.mp4) or audio (.mp3) file with the Open button (⌘O), or drop it on the window"))
                        Text(tr("YouTube·Apple 팟캐스트 링크는 Link 버튼(⌘U)으로 엽니다", "Open YouTube and Apple Podcasts links with the Link button (⌘U)"))
                        Text(tr("쉼(무음)을 찾아 문장 단위로 나누고, 반복 재생으로 한 문장씩 들을 수 있습니다", "Pauses split the audio into sentences, and repeat mode plays one sentence at a time"))
                            .font(.callout)
                        if !recent.items.isEmpty {
                            RecentList(items: Array(recent.items.prefix(8))) { model.openRecent($0) }
                                .padding(.top, 18)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            } else if model.hasVideo {
                Group {
                    if model.playback.isReady {
                        PlayerView(player: model.playback.player)
                    } else if let image = model.nearestFrame(to: model.playback.currentTime) {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Color.black
                    }
                }
                .overlay(alignment: .bottom) {
                    if model.showSubtitles || model.selectedCutContext != nil, model.subtitles != nil {
                        SubtitleText(model: model, size: 22)
                            .padding(.horizontal, 30)
                            .padding(.bottom, 48)  // above the playback badge
                    }
                }
                .hidesIdleCursor()  // out of the way while watching
            } else {
                SentencePanel(model: model, playback: model.playback)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if model.info != nil {
                PlaybackBadge(model: model, playback: model.playback, showsBar: pointerActive).padding(10)
            }
        }
        // The progress bar shows while the pointer moves over the area, and goes when it rests (with the pointer).
        .onContinuousHover { phase in
            pointerTimer?.cancel()
            guard case .active = phase else {
                withAnimation(.easeOut(duration: 0.2)) { pointerActive = false }
                return
            }
            if !pointerActive { withAnimation(.easeOut(duration: 0.15)) { pointerActive = true } }
            pointerTimer = Task { @MainActor in
                try? await Task.sleep(for: HidesIdleCursor.idleDelay)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.3)) { pointerActive = false }
            }
        }
    }

    // MARK: Side panel

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                PanelButton(title: "Playlist", subtitle: tr("재생 목록", "Study a list in order"), systemImage: "list.bullet",
                            shortcut: "⌘L") {
                    dock.show(openWindow)
                }

                // ⌘O / ⌘U live in the File menu (with Open Recent).
                PanelButton(title: "Open", subtitle: tr("영상·음성 열기", "Open video or audio"), systemImage: "folder", shortcut: "⌘O") {
                    model.chooseFile()
                }

                PanelButton(title: "Link", subtitle: tr("YouTube·팟캐스트 열기", "YouTube or podcast"), systemImage: "link",
                            shortcut: "⌘U") {
                    model.showLinkPrompt = true
                }

                PanelButton(title: "Split", subtitle: tr("문장 단위로 다시 나누기", "Split into sentences again"), systemImage: "scissors",
                            shortcut: "⌘K") {
                    model.resplit()
                }
                .keyboardShortcut("k")
                .disabled(model.envelope == nil)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(tr("재생 모드", "Playback mode")).font(.callout.weight(.medium))
                Picker(tr("재생 모드", "Playback mode"), selection: Binding(get: { model.repeatMode },
                                                    set: { model.repeatMode = $0 })) {
                    Text(tr("연속 재생", "Continuous")).tag(false)
                    Text(tr("반복 재생", "Repeat")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help(tr("M 키로 바꿉니다. 반복 재생은 구분선에서 멈추고 그 문장의 처음으로 돌아갑니다.", "Switch with M. Repeat stops at each boundary and goes back to the start of the sentence."))
                Text(model.repeatMode ? tr("구분선에서 멈추고 문장 처음으로 돌아갑니다", "Stops at each boundary and goes back to the sentence start") : tr("구분선을 무시하고 계속 재생합니다", "Plays straight through, ignoring boundaries"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.isOnline && model.info != nil {
                onlineSubtitlePanel
            }

            Divider()

            SubtitleList(model: model, playback: model.playback)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background.secondary)
    }

    /// Where the subtitles of a YouTube video or podcast came from, and Whisper transcription.
    private var onlineSubtitlePanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("자막", "Subtitles")).font(.callout.weight(.medium))
            Text(model.subtitleSourceLabel ?? tr("자막 없음", "No subtitles"))
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.isTranscribing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.whisperPhase ?? "").font(.caption)
                    if let p = model.whisperProgress {
                        Text("\(Int(p * 100))%").font(.caption).monospacedDigit()
                    }
                    Spacer()
                    Button(tr("취소", "Cancel")) { model.cancelWhisper() }
                        .controlSize(.small)
                        .help(tr("받아쓰기를 멈춥니다. 지금 자막은 그대로 남습니다.", "Stops transcribing. The current subtitles stay."))
                }
                Text(tr("받아쓰는 동안에도 학습할 수 있습니다. 끝나면 자막과 구분선을 새로 만듭니다.", "You can keep studying while it transcribes. When it finishes, the subtitles and boundaries are rebuilt."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if model.subtitleSource != WhisperService.sourceTag {
                Button {
                    model.startWhisper()
                } label: {
                    Label(tr("Whisper로 받아쓰기", "Transcribe with Whisper"), systemImage: "waveform.badge.mic")
                }
                .controlSize(.small)
                .disabled(model.envelope == nil)
                .help(tr("faster-whisper(\(WhisperService.model))로 음성을 받아써서 문장부호가 있는 자막을 만들고 문장을 다시 나눕니다. 백그라운드에서 실행됩니다.", "Transcribes the audio with faster-whisper (\(WhisperService.model)) into punctuated subtitles and splits the sentences again. Runs in the background."))
            } else {
                Button {
                    model.confirmWhisperAgain()
                } label: {
                    Label(tr("Whisper로 다시 받아쓰기", "Transcribe Again with Whisper"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(model.envelope == nil)
                .help(tr("받아 둔 결과를 쓰지 않고 새로 받아씁니다.", "Transcribes anew instead of using the saved transcript."))
            }
        }
    }

    // MARK: Status bar

    // MARK: Timeline height

    static let minMainHeight: CGFloat = 160
    /// The status bar and the resize bar, roughly: what the timeline leaves besides the main area.
    private static let timelineChrome: CGFloat = 50

    private var timelinePitch: CGFloat { TimelineView.rowHeight(video: model.hasVideo) + TimelineView.rowSpacing }

    /// As many rows as fit above the main area's minimum height (at least one).
    private var maxTimelineRows: Int {
        guard columnHeight > 0 else { return TimelineView.maxRows }
        let room = columnHeight - Self.minMainHeight - Self.timelineChrome + TimelineView.rowSpacing
        return max(1, Int(room / timelinePitch))
    }

    /// The rows the user chose, fewer if the window is too short for them now.
    private var timelineRows: Int {
        min(max(model.hasVideo ? timelineRowsVideo : timelineRowsAudio, 1), maxTimelineRows)
    }

    /// The bar above the timeline: drag it up or down to show more or fewer rows, a row at a time.
    private var timelineResizeBar: some View {
        Divider()
            .frame(maxWidth: .infinity)
            .frame(height: 9)
            .contentShape(Rectangle())
            .pointerStyle(.rowResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = resizeStartRows ?? timelineRows
                        resizeStartRows = start
                        let height = CGFloat(start) * timelinePitch - value.translation.height
                        let rows = min(max(Int((height / timelinePitch).rounded()), 1), maxTimelineRows)
                        if model.hasVideo { timelineRowsVideo = rows } else { timelineRowsAudio = rows }
                    }
                    .onEnded { _ in resizeStartRows = nil }
            )
            .help(tr("드래그해 타임라인 높이 조절", "Drag to resize the timeline"))
    }

    /// At the bottom of the window, whatever is shown: what is being done (or the last notice), Whisper, and the
    /// iPhone remote. (Time, sentence, mode and subtitles are by the play button, `PlaybackBadge`.)
    private var statusBar: some View {
        HStack(spacing: 10) {
            if let busy = model.busy {
                ProgressView().controlSize(.small)
                Text(busy).lineLimit(1)
                if let p = model.progress {
                    ProgressView(value: p).frame(width: 160)
                    Text("\(Int(p * 100))%").monospacedDigit()
                }
                Button(tr("취소", "Cancel")) { model.cancel() }.controlSize(.small)
            } else if let message = model.infoMessage {
                Text(message).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { model.infoMessage = nil } }
                    .help(message + "\n" + tr("클릭하면 감춥니다", "Click to dismiss"))
            }
            if model.isTranscribing {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.badge.mic")
                    Text(model.whisperProgress.map { "\(model.whisperPhase ?? "") \(Int($0 * 100))%" }
                         ?? (model.whisperPhase ?? ""))
                        .monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .help(tr("Whisper가 백그라운드에서 받아쓰는 중입니다", "Whisper is transcribing in the background"))
            }
            Spacer(minLength: 10)
            if remote.isRunning {
                RemoteIndicator(server: remote)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// Under the timeline: its zoom.
    private var zoomBar: some View {
        HStack(spacing: 4) {
            Spacer()
            Text(tr("타임라인 확대", "Timeline zoom"))
            Button { model.zoom(steps: -1) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .disabled(model.zoom <= ProjectModel.zoomRange.lowerBound)
            .help(tr("타임라인 축소", "Zoom out"))
            Slider(value: Binding(get: { model.zoom }, set: { model.setZoom($0) }),
                   in: ProjectModel.zoomRange, step: 1)
                .frame(width: 70)
            Text("\(Int(model.zoom))×").monospacedDigit().frame(width: 22, alignment: .leading)
                .help(tr("타임라인을 더 많은 줄로 펼쳐 구분선·커서를 더 세밀하게 다룹니다. 타임라인 위에서 ⌘ + 마우스 휠로도 조절합니다.", "Spreads the timeline over more rows for finer control of boundaries and the cursor. ⌘ + mouse wheel over the timeline does the same."))
            Button { model.zoom(steps: 1) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .disabled(model.zoom >= ProjectModel.zoomRange.upperBound)
            .help(tr("타임라인 확대", "Zoom in"))
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    // MARK: Keyboard

    /// A local monitor works regardless of which control has focus (toolbar buttons, sliders, ...).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        let model = model
        // ⌘ + wheel or pinch over the timeline zooms it; a plain wheel scrolls the rows as usual.
        // Zoom moves in whole levels: one per wheel notch; trackpad scrolling and pinching
        // accumulate until they amount to a level.
        let gesture = ZoomAccumulator()
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            let point = event.locationInWindow
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Read only what this event type has: e.g. `magnification` on a wheel event throws,
            // and AppKit then drops the event (no scrolling at all).
            let steps: Int?
            if event.type == .magnify {
                steps = gesture.add(event.magnification, per: 0.25, phase: event.phase)
            } else if flags.contains(.command) {
                let dy = event.scrollingDeltaY
                if event.hasPreciseScrollingDeltas {
                    steps = gesture.add(dy, per: 40, phase: event.phase)
                } else {
                    steps = dy > 0 ? 1 : dy < 0 ? -1 : 0
                }
            } else {
                steps = nil
            }
            guard let steps else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard model.info != nil, model.timelineFrame.contains(point) else { return false }
                if steps != 0 { model.zoom(steps: steps) }
                return true
            }
            return handled ? nil : event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let window = event.window
            let handled = MainActor.assumeIsolated {
                // Other windows (playlist, help, settings) keep their own keys (arrows, space).
                if let main = MainWindowReporter.window, window !== main { return false }
                return Self.handleKey(keyCode: keyCode, flags: flags, model: model)
            }
            return handled ? nil : event
        }
    }

    /// Returns true when the key was consumed. Letters are matched by key code so they work
    /// whatever the input source (e.g. Korean).
    @MainActor
    private static func handleKey(keyCode: UInt16, flags: NSEvent.ModifierFlags, model: ProjectModel) -> Bool {
        if NSApp.keyWindow?.firstResponder is NSText { return false }  // typing in a text field
        if NSApp.modalWindow != nil || model.info == nil { return false }
        let mods = flags.subtracting([.numericPad, .function])  // arrow keys carry these
        let used = [NSEvent.ModifierFlags.shift, .command, .option].filter { mods.contains($0) }
        guard mods.isSubset(of: [.shift, .command, .option]), used.count <= 1 else { return false }
        let shift = mods.contains(.shift)
        if keyCode == 123 || keyCode == 124 {  // left / right
            let dir = keyCode == 123 ? -1 : 1
            // ⌘ edits a boundary; the rest move the cursor.
            if mods.contains(.command) {
                model.nudgeCut(steps: dir)                // the selected boundary, 1 frame
            } else if mods.contains(.option) {
                model.jumpToCut(forward: dir > 0)         // to the previous / next boundary
            } else if shift {
                model.playback.step(dir, by: model.stepDuration, frames: model.hasVideo)  // 1 frame
            } else {
                model.playback.jump(by: Double(dir))      // 1 second
            }
            return true
        }
        if keyCode == 51 || keyCode == 117 {  // ⌘ + delete / forward delete: remove the selected boundary
            guard mods == .command else { return false }
            model.removeSelectedCut()
            return true
        }
        if mods == .shift, [24, 27, 69, 78].contains(keyCode) {  // ⇧ + '+' / '-' (also keypad): timeline zoom
            model.zoom(steps: keyCode == 24 || keyCode == 69 ? 1 : -1)
            return true
        }
        if keyCode == 9, mods == .shift {  // ⇧V: the side list masked / in full
            model.revealList.toggle()
            return true
        }
        if keyCode == 48, mods.isSubset(of: [.shift]) {  // Tab / ⇧Tab: next / previous bookmark
            model.goToBookmark(forward: !shift)
            return true
        }
        guard !mods.contains(.command), !mods.contains(.option), !shift else { return false }
        switch keyCode {
        case 49: model.playback.togglePlay()                    // space
        case 126, 0, 40: model.goToSegment(offset: -1)          // up, A, K
        case 125, 2, 38: model.goToSegment(offset: 1)           // down, D, J
        case 1: model.replaySegment()                           // S
        case 46: model.repeatMode.toggle()                      // M
        case 18: model.repeatMode = false                       // 1
        case 19: model.repeatMode = true                        // 2
        case 29: model.goToSegment(0)                           // 0: back to the start, playing
        case 8: model.addCutAtPlayhead()                        // C
        case 9: model.showSubtitles.toggle()                    // V: the subtitle on screen
        case 7: model.toggleSkipAtPlayhead()                    // X
        case 11: model.toggleBookmarkAtPlayhead()               // B
        default: return false
        }
        return true
    }
}

/// Reports the frame of the view it backs, in window coordinates, whenever it changes.
private struct FrameReporter: NSViewRepresentable {
    let onChange: (CGRect) -> Void

    func makeNSView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReporterView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ReporterView: NSView {
        var onChange: ((CGRect) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }  // never takes mouse events
        override func layout() {
            super.layout()
            report()
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            report()
        }
        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            report()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }
        func report() {
            guard window != nil else { return }
            onChange?(convert(bounds, to: nil))
        }
    }
}

/// Remembers the main window, so the study keys act only there.
struct MainWindowReporter: NSViewRepresentable {
    @MainActor static weak var window: NSWindow?

    func makeNSView(context: Context) -> ReporterView { ReporterView() }
    func updateNSView(_ view: ReporterView, context: Context) {}

    final class ReporterView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { MainWindowReporter.window = window }
        }
    }
}

/// Bottom-left status over the main area: play state, time, sentence number and mode.
private struct PlaybackBadge: View {
    let model: ProjectModel
    let playback: PlaybackController
    /// The pointer is moving over the playback area: the progress bar shows (the button always does).
    let showsBar: Bool
    /// Dragging the bar: the time it would go to (it goes there when let go).
    @ViewState private var scrub: Double?

    var body: some View {
        HStack(spacing: 12) {
            Button { playback.togglePlay() } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
            .help(tr("재생 / 정지 (Space)", "Play / pause (Space)"))
            PlaybackStatus(model: model, playback: playback)
            if showsBar || scrub != nil {
                progressBar.transition(.opacity)
            }
            if let scrub {
                Text(formatTime(scrub)).font(.caption).monospacedDigit()
            }
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
    }

    /// As on the iPhone: where playback is in the whole item; drag (or click) to go elsewhere.
    private var progressBar: some View {
        let duration = max(model.duration, 0.001)
        let fraction = min(max((scrub ?? playback.currentTime) / duration, 0), 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: 4)
                Capsule().fill(Color.accentColor).frame(width: geo.size.width * fraction, height: 4)
                Circle().fill(.white).frame(width: 12, height: 12)
                    .offset(x: geo.size.width * fraction - 6)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { scrub = Double(min(max($0.location.x / max(geo.size.width, 1), 0), 1)) * duration }
                .onEnded { _ in
                    if let scrub { playback.seek(to: scrub) }
                    scrub = nil
                })
        }
        .frame(height: 14)
        .frame(maxWidth: .infinity)
    }
}

/// By the play button: time, sentence, mode and subtitles.
private struct PlaybackStatus: View {
    let model: ProjectModel
    let playback: PlaybackController

    var body: some View {
        HStack(spacing: 10) {
            Text("\(formatTime(playback.currentTime)) / \(formatTime(model.duration))")
                .monospacedDigit()
            Text(tr("문장 \(playback.currentSegment + 1) / \(model.sentenceCount)", "Sentence \(playback.currentSegment + 1) / \(model.sentenceCount)"))
                .monospacedDigit()
            Text(model.repeatMode ? tr("반복", "Repeat") : tr("연속", "Continuous"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(model.repeatMode ? Color.orange : Color.gray, in: Capsule())
            SubtitleBadge(model: model)
        }
    }
}

/// Status bar: the iPhone remote is on (green for a moment after each command). Opens its sheet.
private struct RemoteIndicator: View {
    let server: RemoteServer

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
            let recent = server.lastCommandAt.map { context.date.timeIntervalSince($0) < 3 } ?? false
            Button { server.showSheet = true } label: {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .foregroundStyle(recent ? Color.green : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help(tr("아이폰 리모컨 켜짐 — 눌러서 연결 주소 보기", "iPhone remote is on — click to show its address"))
        }
    }
}

/// Subtitles: on, off (V), or none loaded.
private struct SubtitleBadge: View {
    let model: ProjectModel

    var body: some View {
        let has = model.subtitles != nil
        let on = has && model.showSubtitles
        Label(!has ? tr("자막 없음", "No subtitles") : on ? tr("자막 켬", "Subtitles on") : tr("자막 끔", "Subtitles off"),
              systemImage: on ? "captions.bubble.fill" : "captions.bubble")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(on ? Color.blue : Color.gray.opacity(has ? 1 : 0.5), in: Capsule())
            .foregroundStyle(has ? .white : .white.opacity(0.6))
    }
}

/// For audio files: the current sentence's number and its waveform, large, with the playhead.
/// Side panel: every sentence's subtitle, masked as in LangRepeater (first and last word, `_` for
/// the letters between), or all in full (`revealList`, ⇧V). The current sentence is
/// kept in the middle, also when V changes the rows' heights; clicking a row plays that sentence.
private struct SubtitleList: View {
    let model: ProjectModel
    let playback: PlaybackController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(tr("문장 목록", "Sentences")).font(.callout.weight(.medium))
                Spacer()
                if model.subtitles != nil {
                    Text(model.revealList ? tr("⇧V: 모두 보임", "⇧V: all shown") : tr("⇧V: 모두 가림", "⇧V: all masked"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if model.subtitles == nil || model.sentenceTexts.isEmpty {
                if model.info != nil {
                    Text(model.isOnline
                         ? tr("자막 없음 (Whisper로 받아쓰면 생깁니다)", "No subtitles (transcribe with Whisper to get them)")
                         : tr("자막 없음 (같은 폴더에 같은 이름의 .srt를 두세요)", "No subtitles (put an .srt with the same name next to the file)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            } else {
                list
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var list: some View {
        let texts = model.sentenceTexts
        let current = playback.currentSegment
        let reveal = model.revealList
        let separator = model.subtitleSeparator
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                // Lazy: hundreds of sentences, only the visible rows are built.
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(texts.indices, id: \.self) { i in
                        let text = texts[i]
                        SubtitleRow(number: i + 1,
                                    text: text.isEmpty ? "—" : (reveal ? text : SubtitleMask.masked(text, separator: separator)),
                                    isCurrent: i == current,
                                    isBookmarked: model.bookmarked.indices.contains(i) && model.bookmarked[i],
                                    isSkipped: model.skipped.indices.contains(i) && model.skipped[i])
                            .id(i)
                            .contentShape(Rectangle())
                            .onTapGesture { model.goToSegment(i) }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.automatic)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { _, new in
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(new, anchor: .center) }
            }
            .onChange(of: texts.count) { proxy.scrollTo(playback.currentSegment, anchor: .center) }
            .onChange(of: reveal) {
                // Unmasked rows wrap to other heights: keep the current one where it was, in the
                // middle, without sliding. Once more after the lazy rows have been measured.
                let i = playback.currentSegment
                proxy.scrollTo(i, anchor: .center)
                DispatchQueue.main.async { proxy.scrollTo(i, anchor: .center) }
            }
        }
    }
}

private struct SubtitleRow: View, Equatable {
    let number: Int
    let text: String
    let isCurrent: Bool
    let isBookmarked: Bool
    let isSkipped: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(isBookmarked ? Color.green : isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 28, alignment: .trailing)
            Text(text)
                .font(.caption)
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                .strikethrough(isSkipped)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(isCurrent ? Color.accentColor.opacity(0.22) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .opacity(isSkipped && !isCurrent ? 0.5 : 1)
    }
}

private struct SentencePanel: View {
    let model: ProjectModel
    let playback: PlaybackController

    var body: some View {
        let i = playback.currentSegment
        let start = model.segmentStart(i), end = model.segmentEnd(i)
        VStack(spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(i + 1)")
                    .font(.system(size: 44, weight: .bold).monospacedDigit())
                Text("/ \(model.sentenceCount)")
                    .font(.title2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if model.skipped.indices.contains(i), model.skipped[i] {
                    Label(tr("미재생", "Skipped"), systemImage: "xmark")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.gray, in: Capsule())
                }
                if model.bookmarked.indices.contains(i), model.bookmarked[i] {
                    Label(tr("북마크", "Bookmark"), systemImage: "bookmark.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.green, in: Capsule())
                }
                Spacer()
                Text(String(format: tr("%@ – %@  (%.1f초)", "%@ – %@  (%.1f s)"), formatTime(start), formatTime(end), end - start))
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            WaveformStrip(envelope: model.envelope, t0: start, t1: max(end, start + 0.01),
                          threshold: model.silenceThreshold)
                .equatable()
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    SentenceProgress(playback: playback, start: start, end: end)
                }
                .frame(maxHeight: 220)
            if model.showSubtitles || model.selectedCutContext != nil, model.subtitles != nil {
                SubtitleText(model: model, size: 26)
                    .frame(minHeight: 80, alignment: .top)
            }
        }
        .frame(maxHeight: .infinity)
    }
}

/// The current sentence's subtitle, centred, with a dark backing so it reads over video.
private struct SubtitleText: View {
    let model: ProjectModel
    let size: CGFloat

    var body: some View {
        if let context = model.selectedCutContext {
            // Editing a boundary: the end of the sentence before it over the start of the one after,
            // with the boundary's colour between them (shown even with V off).
            VStack(spacing: 10) {
                Text(context.before.isEmpty ? "—" : context.before)
                    .lineLimit(1).truncationMode(.head)
                    .foregroundStyle(.white.opacity(0.75))
                Text(context.after.isEmpty ? "—" : context.after)
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(.white)
            }
            .overlay { Rectangle().fill(Color.orange).frame(height: 2) }  // as wide as the longer line
            .font(.system(size: size, weight: .semibold))
            .shadow(color: .black, radius: 2)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        } else if let text = model.currentSubtitle {
            Text(text)
                .lineLimit(6)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black, radius: 2)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                .textSelection(.enabled)
        }
    }
}

/// The playhead within the large sentence waveform.
private struct SentenceProgress: View {
    let playback: PlaybackController
    let start: Double
    let end: Double

    var body: some View {
        GeometryReader { geo in
            let f = end > start ? min(max((playback.currentTime - start) / (end - start), 0), 1) : 0
            let x = CGFloat(f) * geo.size.width
            ZStack(alignment: .topLeading) {
                Color.white.opacity(0.08).frame(width: x)
                Rectangle().fill(Color.yellow).frame(width: 2).offset(x: x - 1)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Large icon button for the side panel: icon, name, description and shortcut.
private struct PanelButton: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let shortcut: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(shortcut)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(isEnabled ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 8))
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Adds up small trackpad deltas (pinch or ⌘-scroll) into whole zoom steps.
private final class ZoomAccumulator: @unchecked Sendable {
    private var total: CGFloat = 0

    func add(_ delta: CGFloat, per step: CGFloat, phase: NSEvent.Phase) -> Int {
        if phase.contains(.began) { total = 0 }
        total += delta
        let steps = Int(total / step)
        total -= CGFloat(steps) * step
        if phase.contains(.ended) || phase.contains(.cancelled) { total = 0 }
        return steps
    }
}

/// Recently opened files and YouTube videos, shown while nothing is open.
private struct RecentList: View {
    let items: [RecentStore.Item]
    let open: (RecentStore.Item) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("최근 항목", "Recent")).font(.callout.weight(.semibold)).foregroundStyle(.primary)
            ForEach(items) { item in
                Button {
                    open(item)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.systemImage)
                            .frame(width: 18)
                        Text(item.title).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 12)
                        Text(item.openedAt, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(item.mediaSource?.isMissing == true ? 0.4 : 1)
                .help(item.source)
            }
        }
        .frame(width: 460)
    }
}

/// ⌘U, and the playlist window's Add Link… (`adding`): one YouTube or Apple Podcasts link,
/// filled in from the clipboard and selected, so typing replaces it.
struct LinkOpenSheet: View {
    /// Adding to a playlist: only something that opens as one item (a video or an episode, not a show).
    var adding = false
    let onOpen: (String) -> Void
    let onCancel: () -> Void
    @ViewState private var text = ""
    @FocusState private var focused: Bool

    /// A YouTube playlist link is taken by both: it becomes a playlist of its own (`PlaylistImport`).
    private static func isLink(_ s: String, adding: Bool) -> Bool {
        if MediaSource.youtubePlaylistID(in: s) != nil { return true }
        return adding ? MediaSource(string: s) != nil && MediaSource(string: s)?.fileURL == nil
                      : MediaSource.podcastIDs(in: s) != nil || MediaSource.youtubeID(in: s) != nil
    }
    private var valid: Bool { Self.isLink(text, adding: adding) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(adding ? tr("재생 목록에 링크 추가", "Add Link to Playlist") : tr("링크 열기", "Open Link")).font(.headline)
            Text((adding ? tr("YouTube 영상 링크(또는 ID)나 Apple 팟캐스트 에피소드 링크를 붙여넣으세요. 지금 재생 목록 끝에 추가되고, 제목은 처음 열 때 채워집니다.",
                              "Paste a YouTube video link (or ID) or an Apple Podcasts episode link. It goes to the end of the playlist; its title is filled in when first opened.")
                  : tr("YouTube 영상 링크(또는 ID)나 Apple 팟캐스트 링크를 붙여넣으세요. YouTube는 내려받지 않고 재생하고, 팟캐스트 에피소드는 한 번 내려받아 둡니다. 팟캐스트 프로그램 링크면 에피소드 목록이 나옵니다.",
                     "Paste a YouTube video link (or ID) or an Apple Podcasts link. YouTube plays without downloading; a podcast episode is downloaded once and kept. A podcast show link brings up its episodes."))
                 + tr(" YouTube 재생 목록 링크는 같은 이름의 재생 목록으로 모든 영상을 추가합니다.",
                      " A YouTube playlist link adds all its videos as a playlist of the same name."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://www.youtube.com/watch?v=…  ·  https://podcasts.apple.com/…", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if valid { onOpen(text) } }
            if MediaSource.youtubePlaylistID(in: text) != nil {
                Label(tr("YouTube 재생 목록: 같은 이름의 재생 목록을 만들어 모든 영상을 추가합니다.",
                         "YouTube playlist: a playlist of the same name is made with all its videos."), systemImage: "list.bullet.rectangle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !text.isEmpty && !valid {
                Text(adding ? tr("YouTube 영상이나 Apple 팟캐스트 에피소드 링크로 보이지 않습니다.", "That doesn't look like a YouTube video or Apple Podcasts episode link.")
                            : tr("YouTube나 Apple 팟캐스트 링크로 보이지 않습니다.", "That doesn't look like a YouTube or Apple Podcasts link."))
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(tr("취소", "Cancel"), role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button(adding || MediaSource.youtubePlaylistID(in: text) != nil ? tr("추가", "Add") : tr("열기", "Open")) { if valid { onOpen(text) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               clip.contains("youtu") || clip.contains("podcasts.apple.com"), Self.isLink(clip, adding: adding) {
                text = clip
            }
            focused = true
            // The clipboard link selected, so typing or pasting replaces it.
            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
        }
    }
}

/// A podcast show whose episode list is open (for `.sheet(item:)`).
struct PodcastShow: Identifiable {
    let id: String
}

/// The latest episodes of an Apple Podcasts show (iTunes Lookup), newest first; click one to open it.
struct PodcastEpisodeSheet: View {
    let showID: String
    let onOpen: (PodcastEpisode) -> Void
    let onCancel: () -> Void
    @ViewState private var show = ""
    @ViewState private var episodes: [PodcastEpisode] = []
    @ViewState private var error: String?
    @ViewState private var filter = ""

    private var shown: [PodcastEpisode] {
        filter.isEmpty ? episodes : episodes.filter { $0.title.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(show.isEmpty ? tr("팟캐스트 에피소드", "Podcast Episodes") : show).font(.headline)
            if let error {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if episodes.isEmpty {
                HStack { ProgressView().controlSize(.small); Text(tr("에피소드 목록을 가져오는 중…", "Getting the episodes…")) }
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                TextField(tr("제목으로 찾기", "Filter by title"), text: $filter)
                    .textFieldStyle(.roundedBorder)
                List(shown) { episode in
                    Button { onOpen(episode) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(episode.title).lineLimit(2)
                                if let date = episode.releaseDate {
                                    Text(date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if episode.duration > 0 {
                                Text(formatTime(episode.duration).components(separatedBy: ".").first ?? "")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 320)
            }
            HStack {
                Text(tr("최근 에피소드 \(episodes.count)개", "\(episodes.count) recent episodes"))
                    .font(.caption).foregroundStyle(.secondary)
                    .opacity(episodes.isEmpty ? 0 : 1)
                Spacer()
                Button(tr("취소", "Cancel"), role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .task {
            do {
                let result = try await PodcastService.episodes(showID: showID)
                show = result.show
                episodes = result.episodes
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
