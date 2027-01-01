import AppKit
import Observation
import UniformTypeIdentifiers

/// A timeline thumbnail and the time it was taken at (image is nil while it is being extracted).
struct TimedFrame {
    var time: Double
    var image: NSImage?
}

@Observable
@MainActor
final class ProjectModel {
    // Source
    private(set) var source: MediaSource?
    /// The resolved YouTube video (stream URLs, title) while one is open.
    private(set) var youtube: YouTubeVideo?
    /// The resolved podcast episode (audio URL, title) while one is open.
    private(set) var podcast: PodcastEpisode?
    private(set) var info: MediaInfo? { didSet { updateBounds() } }
    private(set) var envelope: Envelope?
    private(set) var frames: [TimedFrame] = []
    /// From an .srt file next to the media, or YouTube captions regrouped into sentences.
    /// The automatic split draws boundaries from these cues; what is shown is `sentenceTexts`.
    private(set) var subtitles: Subtitles? {
        didSet {
            let timed = subtitles?.timedWords()
            setSubtitleWords(timed?.words ?? [], separator: timed?.separator ?? " ")
        }
    }
    /// The subtitle words with their times (captions, Whisper, or spread over .srt cues).
    @ObservationIgnored private var subtitleWords: [TimedWord] = []
    /// " ", or "" for languages written without spaces (joining words, masking them).
    @ObservationIgnored private(set) var subtitleSeparator = " "
    /// Subtitle text per sentence: the words whose middle lies in it. Rebuilt whenever the
    /// boundaries change, so moving, adding or removing one moves the words with it.
    private(set) var sentenceTexts: [String] = []
    /// The subtitle over the picture (under the waveform for audio). Kept between launches with
    /// `revealList` (UserDefaults `showSubtitles`, `revealList`). V toggles it, ⇧V `revealList`.
    var showSubtitles = UserDefaults.standard.object(forKey: "showSubtitles") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSubtitles, forKey: "showSubtitles") }
    }
    /// The side list's sentences in full rather than masked (`SubtitleMask`).
    var revealList = UserDefaults.standard.object(forKey: "revealList") as? Bool ?? true {
        didSet { UserDefaults.standard.set(revealList, forKey: "revealList") }
    }
    /// T: the timeline can be hidden for a larger video (UserDefaults `showTimeline`).
    var showTimeline = UserDefaults.standard.object(forKey: "showTimeline") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTimeline, forKey: "showTimeline") }
    }

    // Sentences
    private(set) var cuts: [Double] = [] {
        didSet {
            playback.cuts = cuts
            updateBounds()
            rebuildSentenceTexts()
            // Edits adjust `skipped` / `bookmarked` first; this only guards against a mismatch.
            if skipped.count != cuts.count + 1 {
                skipped = Array((skipped + Array(repeating: false, count: cuts.count + 1)).prefix(cuts.count + 1))
            }
            if bookmarked.count != cuts.count + 1 {
                bookmarked = Array((bookmarked + Array(repeating: false, count: cuts.count + 1)).prefix(cuts.count + 1))
            }
            scheduleSave()
        }
    }
    /// One flag per sentence (cuts.count + 1): sentences marked with X, which repeat-mode
    /// navigation (↑/↓, A/D) passes over. Continuous playback and number clicks still play them.
    private(set) var skipped: [Bool] = [false] { didSet { scheduleSave() } }
    var skippedCount: Int { skipped.filter { $0 }.count }
    /// One flag per sentence: sentences bookmarked with B, tinted on the timeline.
    private(set) var bookmarked: [Bool] = [false] { didSet { scheduleSave() } }
    var bookmarkedCount: Int { bookmarked.filter { $0 }.count }
    /// The boundary chosen with ⌥←/→, a click on it or by editing it.
    var selectedCut: Int? { didSet { if selectedCut != oldValue { editingCut = false } } }
    /// The selected boundary is being edited (clicked or dragged with the mouse, moved with the
    /// keys, just added): only then do the subtitles show both sides of it (`selectedCutContext`).
    /// ⌥←/→ alone only moves there, and the current sentence's subtitle shows as usual.
    var editingCut = false
    var params = SplitParams() { didSet { scheduleSave() } }
    /// Boundaries were changed by hand since the last automatic split.
    private(set) var edited = false

    // Status
    private(set) var busy: String?
    private(set) var progress: Double?
    var errorMessage: String?
    var infoMessage: String?
    /// File ▸ Sync with iPhone App is running (`syncWithPhone`).
    var phoneSyncing = false
    /// Phone sidecar modification times at the last look, by item key (`startPhoneWatch`).
    @ObservationIgnored var phoneSeen: [String: Date] = [:]
    @ObservationIgnored var phoneWatch: Task<Void, Never>?
    /// `playlists.json`'s modification time at the last look.
    @ObservationIgnored var phoneLibrarySeen: Date?
    /// `phone.json`'s modification time at the last look.
    @ObservationIgnored var phoneOutboxSeen: Date?
    /// `PlaylistStore.revision` when `playlists.json` was last written for the phone.
    @ObservationIgnored var phoneListRevision = -1
    /// The "링크 열기" sheet for YouTube / Apple Podcasts links (⌘U, side panel button).
    var showLinkPrompt = false
    /// An Apple Podcasts show whose episode list is shown (a show link was opened).
    var podcastShowID: String?

    /// Opens a YouTube link or an Apple Podcasts episode link; a podcast show link brings up its
    /// episode list. Returns false when the text is neither.
    @discardableResult
    func openLink(_ text: String) -> Bool {
        if MediaSource.youtubePlaylistID(in: text) != nil {
            addYouTubePlaylist(text)
            return true
        }
        if let ids = MediaSource.podcastIDs(in: text) {
            if let episode = ids.episode {
                open(.podcast(showID: ids.show, episodeID: episode))
            } else {
                podcastShowID = ids.show
            }
            return true
        }
        if let id = MediaSource.youtubeID(in: text) {
            open(.youtube(id: id))
            return true
        }
        return false
    }

    /// A YouTube playlist link opened (⌘U, dropped): its videos become a playlist of that name in the active
    /// playlist's category.
    func addYouTubePlaylist(_ link: String) {
        let store = PlaylistStore.shared
        let category = store.active.language ?? store.languages[0]
        infoMessage = tr("YouTube 재생 목록을 읽는 중…", "Reading the YouTube playlist…")
        Task {
            do {
                if let done = try await PlaylistImport.add(link, category: category) {
                    store.activeID = done.playlist
                    infoMessage = done.message + tr(" 재생 목록 창(⌘L)의 '\(category)'에 있습니다.", " It is under '\(category)' in the playlist window (⌘L).")
                } else {
                    infoMessage = nil
                }
            } catch {
                errorMessage = tr("재생 목록을 추가하지 못했습니다: \(error.localizedDescription)", "Couldn't add the playlist: \(error.localizedDescription)")
            }
        }
    }

    let playback = PlaybackController()

    // Timeline zoom (1 = whole file in as few rows as fit the sentence numbers)
    /// Zoom levels 1×, 2×, 3×, 4× (whole steps only).
    static let zoomRange = 1.0...4.0
    /// Remembered across launches (UserDefaults `timelineZoom`).
    var zoom: Double = {
        let saved = UserDefaults.standard.double(forKey: "timelineZoom")
        return ProjectModel.zoomRange.contains(saved) ? saved : 1
    }() {
        didSet { UserDefaults.standard.set(zoom, forKey: "timelineZoom") }
    }
    /// The timeline's frame in window coordinates (AppKit, bottom-left origin), for wheel zooming.
    @ObservationIgnored var timelineFrame: CGRect = .zero

    func setZoom(_ z: Double) {
        let level = min(max(z.rounded(), Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        if level != zoom { zoom = level }
    }

    /// Moves `steps` zoom levels (> 0 zooms in).
    func zoom(steps: Int) { setZoom(zoom + Double(steps)) }

    init() {
        playback.onPositionChange = { [weak self] in self?.scheduleSave() }
        playback.onFailure = { [weak self] message in self?.recoverStream(message) }
        playback.onReachEnd = { [weak self] in self?.openPlaylistNeighbour(offset: 1, start: .first, quiet: true) }
        // Playing again ends boundary editing (⌥←/→ selects a boundary and stops), so its two-line
        // context gives way to the current sentence's subtitle.
        playback.onPlay = { [weak self] in self?.selectedCut = nil }
        _ = MediaIndex.shared  // from now on every listed or opened item is remembered ("All Items")
        MediaIndex.closeIfOpen = { [weak self] source in
            if self?.source == source { self?.closeMedia() }
        }
        PlaylistImport.report = { [weak self] message, isError in
            if isError { self?.errorMessage = message } else { self?.infoMessage = message }
        }
    }

    nonisolated static let timelineFrameHeight = 60
    /// Cuts closer than this to each other (or the ends) are rejected.
    static let minGap = 0.2

    @ObservationIgnored private var mainTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var restoring = false

    var duration: Double { info?.duration ?? 0 }
    var hasVideo: Bool { info?.hasVideo ?? false }
    var frameDuration: Double { info?.frameDuration ?? 1.0 / 30 }
    /// Fine movement unit for the playhead and boundaries: a frame for video, 10 ms for audio.
    var stepDuration: Double { hasVideo ? frameDuration : 0.01 }
    var isBusy: Bool { busy != nil }
    var sentenceCount: Int { info == nil ? 0 : cuts.count + 1 }

    var repeatMode: Bool {
        get { playback.repeatMode }
        set {
            playback.repeatMode = newValue
            scheduleSave()
        }
    }

    // MARK: Open

    static let lastFileKey = "lastMediaPath"

    /// Opens what was studied last time (a file that still exists, or a YouTube video).
    /// Returns false when there is none.
    @discardableResult
    func openLastFile() -> Bool {
        guard let saved = UserDefaults.standard.string(forKey: Self.lastFileKey),
              let source = MediaSource(string: saved), !source.isMissing else { return false }
        open(source, autoplay: false)  // at launch: ready, not playing
        return true
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = MediaService.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = tr("영상(.mp4) 또는 음성(.mp3) 파일을 선택하세요", "Choose a video (.mp4) or audio (.mp3) file")
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        open(.file(url))
    }

    /// Opens a recent item; a file that has gone is taken off the list instead.
    func openRecent(_ item: RecentStore.Item) {
        guard let source = item.mediaSource else { return }
        if source.isMissing {
            RecentStore.shared.remove(source)
            errorMessage = tr("파일을 찾을 수 없습니다: \(source.persistString)\n최근 항목에서 지웠습니다.", "File not found: \(source.persistString)\nIt was removed from Open Recent.")
            return
        }
        open(source)
    }

    /// The window title: the file name or the YouTube video's title.
    var displayTitle: String? {
        switch source {
        case .file(let url): url.lastPathComponent
        case .youtube(let id): youtube?.title ?? id
        case .podcast(_, let episode): podcast?.title ?? episode
        case nil: nil
        }
    }

    var isYouTube: Bool { source?.youtubeID != nil }
    var isPodcast: Bool { source?.isPodcast == true }
    /// Streamed: YouTube or a podcast (subtitles come from YouTube or Whisper).
    var isOnline: Bool { source?.isOnline == true }

    /// `autoplay`: a YouTube video or podcast plays as soon as it can (the analysis goes on meanwhile).
    func open(_ source: MediaSource, autoplay: Bool = true) {
        guard FFmpeg.isAvailable else {
            errorMessage = FFmpegError.notFound("ffmpeg").errorDescription
            return
        }
        flushSave()
        // What the phone changed since the last sync (merged, so the save above does not hide it).
        let fromPhone = PhoneSync.pullPhoneChanges(for: source)
        playWhenReady = nil
        playlistMode = nil
        self.autoplay = autoplay
        mainTask?.cancel()
        cancelWhisper()
        playback.unload()
        restoring = true
        self.source = nil  // nothing is saved until the new media is set up
        youtube = nil
        podcast = nil
        info = nil
        envelope = nil
        frames = []
        subtitles = nil
        subtitleSource = nil
        captionLanguage = nil
        skipped = [false]
        bookmarked = [false]
        cuts = []
        selectedCut = nil
        edited = false
        infoMessage = fromPhone ? tr("아이폰에서 고친 내용을 가져왔습니다.", "Took the changes made on the iPhone.") : nil
        streamRecoveries = 0

        switch source {
        case .file(let url): openFile(url)
        case .youtube(let id): openYouTube(id)
        case .podcast(let show, let episode): openPodcast(show: show, episode: episode)
        }
    }

    /// Closes the open item without saving it (it is being deleted): back to the start screen.
    func closeMedia() {
        saveTask?.cancel()
        saveTask = nil
        mainTask?.cancel()
        cancelWhisper()
        playback.unload()
        source = nil
        youtube = nil
        podcast = nil
        info = nil
        envelope = nil
        frames = []
        subtitles = nil
        subtitleSource = nil
        captionLanguage = nil
        subtitleWords = []
        sentenceTexts = []
        skipped = [false]
        bookmarked = [false]
        cuts = []
        selectedCut = nil
        edited = false
        busy = nil
    }

    private func openFile(_ url: URL) {
        let source = MediaSource.file(url)
        runMain(tr("여는 중", "Opening")) { [self] in
            let info = try await MediaService.probe(url)
            guard info.duration > 0 else {
                throw FFmpegError.failed(tool: "ffprobe", status: 0, message: tr("재생 길이를 알 수 없습니다.", "Unknown duration."))
            }
            self.info = info
            playback.duration = info.duration
            playback.load(url)
            self.source = source
            remember(source, title: url.lastPathComponent)
            subtitles = Subtitles.load(for: url)

            let saved = restore(SidecarStore.load(for: source), duration: info.duration)
            restoring = false

            let env = try await loadEnvelope(source, label: tr("파형 분석 중", "Analyzing the waveform")) { report in
                try await MediaService.audioEnvelope(url, duration: info.duration, onProgress: report)
            }
            guard self.source == source else { return }
            envelope = env
            finishOpening(saved: saved)

            if info.hasVideo { try await loadFrames(url, info: info) }
        }
    }

    private func openYouTube(_ id: String) {
        let source = MediaSource.youtube(id: id)
        runMain(tr("YouTube 영상 정보 가져오는 중", "Getting the YouTube video info")) { [self] in
            let video = try await YouTubeService.resolve(id)
            youtube = video
            info = video.info
            playback.duration = video.duration
            playback.load(item: try await YouTubeService.playerItem(video))
            self.source = source
            remember(source, title: video.title)

            let saved = restore(SidecarStore.load(for: source), duration: video.duration)
            restoring = false
            playEarly(saved: saved)

            busy = tr("자막 가져오는 중", "Getting subtitles")
            let needsWhisper = await loadYouTubeSubtitles(video, preferred: saved?.subtitleSource)
            guard self.source == source else { return }

            if let cached = EnvelopeCache.load(for: source) {
                envelope = cached
                finishOpening(saved: saved)
            } else if let audio = video.analysisAudioURL {
                let env = try await loadEnvelope(source, label: tr("파형 분석 중 (스트림)", "Analyzing the waveform (stream)")) { report in
                    try await MediaService.audioEnvelope(input: audio.absoluteString, headers: video.headers,
                                                         duration: video.duration, onProgress: report)
                }
                guard self.source == source else { return }
                envelope = env
                finishOpening(saved: saved)
            }
            if needsWhisper {
                // Whisper runs only when asked (the side panel's button): it takes minutes.
                infoMessage = tr("자막이 없거나 문장 부호가 거의 없습니다. 왼쪽의 \"Whisper로 받아쓰기\"를 누르면 받아씁니다.",
                                 "No subtitles, or hardly any punctuation in them. Click \"Transcribe with Whisper\" on the left to transcribe.")
            }

            busy = tr("타임라인 생성 중", "Building the timeline")
            progress = nil
            try await YouTubeService.storyboardFrames(video) { [weak self] tiles in
                guard let self, self.source == source else { return }
                self.frames = (self.frames + tiles).sorted { $0.time < $1.time }
            }
        }
    }

    /// The waveform analysis: from `EnvelopeCache` when this media was analysed before, otherwise
    /// decoded (showing `label` and progress) and then cached.
    private func loadEnvelope(_ source: MediaSource, label: String,
                              decode: (@escaping @Sendable (Double) -> Void) async throws -> Envelope) async throws -> Envelope {
        if let cached = EnvelopeCache.load(for: source) { return cached }
        busy = label
        progress = 0
        let env = try await decode { [weak self] p in
            Task { @MainActor in self?.progress = p }
        }
        EnvelopeCache.save(env, for: source)
        return env
    }

    /// Empties the waveform cache (File menu).
    func clearEnvelopeCache() {
        let bytes = EnvelopeCache.clear()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        infoMessage = tr("파형 캐시를 지웠습니다 (\(size)).", "Cleared the waveform cache (\(size)).")
    }

    /// Opens an Apple Podcasts episode from its local copy, downloading it the first time
    /// (see `PodcastService` for why podcasts are not streamed).
    private func openPodcast(show: String, episode: String) {
        let source = MediaSource.podcast(showID: show, episodeID: episode)
        runMain(tr("팟캐스트 에피소드 정보 가져오는 중", "Getting the podcast episode")) { [self] in
            let local = try await PodcastService.prepare(showID: show, episodeID: episode) { phase, p in
                Task { @MainActor [weak self] in
                    guard let self, self.source == nil else { return }  // still opening
                    self.busy = phase
                    self.progress = p
                }
            }
            let info = try await MediaService.probe(local.audioURL)
            guard info.duration > 0 else {
                throw FFmpegError.failed(tool: "ffprobe", status: 0, message: tr("재생 길이를 알 수 없습니다.", "Unknown duration."))
            }
            podcast = local
            self.info = info
            playback.duration = info.duration
            playback.load(local.audioURL)
            self.source = source
            remember(source, title: local.show.isEmpty ? local.title : "\(local.show) — \(local.title)")

            let saved = restore(SidecarStore.load(for: source), duration: info.duration)
            restoring = false
            playEarly(saved: saved)
            // Podcasts have no captions: an earlier Whisper transcript, or a new one in the background.
            let transcript = WhisperService.cached(MediaSource.podcastDir(episode))
            if let transcript {
                captionLanguage = WhisperService.language(MediaSource.podcastDir(episode))
                setSubtitles(transcript, tag: WhisperService.sourceTag)
            }

            progress = nil
            let env = try await loadEnvelope(source, label: tr("파형 분석 중", "Analyzing the waveform")) { report in
                try await MediaService.audioEnvelope(local.audioURL, duration: info.duration, onProgress: report)
            }
            guard self.source == source else { return }
            envelope = env
            finishOpening(saved: saved)
            if transcript == nil {
                infoMessage = tr("팟캐스트는 자막이 없습니다. 왼쪽의 \"Whisper로 받아쓰기\"를 누르면 받아씁니다.",
                                 "Podcasts have no subtitles. Click \"Transcribe with Whisper\" on the left to transcribe.")
            }
        }
    }

    /// A link opened for the first time (no sidecar yet) plays at once, in continuous mode, while its subtitles,
    /// waveform and boundaries are made in the background, as on the phone. So does the next item of a playlist
    /// played on into (from its start; one entered from its end waits for its sentences).
    /// A link opened plays as soon as it can, from where it was left (the first time in continuous mode);
    /// subtitles, the waveform and the sentences are made meanwhile. A playlist move into an item that has its
    /// sentences already plays its first / last sentence once they are set (`finishOpening`).
    private func playEarly(saved: Sidecar?) {
        guard autoplay, let source else { return }
        let new = Self.isNew(saved)
        if let start = playWhenReady {
            guard new, start == .first else { return }
            playWhenReady = nil
        }
        if new { repeatMode = false }
        Task { [weak self] in
            while let self, self.source == source, !self.playback.isReady {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, self.source == source, !self.playback.isPlaying else { return }
            self.playback.play()
        }
    }

    /// Never split yet: no sidecar, or one saved while it played before its sentences were made.
    private static func isNew(_ saved: Sidecar?) -> Bool {
        guard let saved else { return true }
        return saved.cuts.isEmpty && !saved.edited
    }

    /// Applies a saved project (settings, cuts, X marks, position). Returns it.
    private func restore(_ saved: Sidecar?, duration: Double) -> Sidecar? {
        guard let saved else { return nil }
        params = saved.params
        repeatMode = saved.repeatMode
        cuts = saved.cuts.filter { $0 > 0 && $0 < duration }.sorted()
        if let s = saved.skipped, s.count == cuts.count + 1 { skipped = s }
        if let b = saved.bookmarked, b.count == cuts.count + 1 { bookmarked = b }
        edited = saved.edited
        if let p = saved.position, p > 0, p < duration - 0.5 {
            playback.seek(to: p)
        }
        return saved
    }

    /// After the waveform is ready: split a new file, or report what was restored.
    private func finishOpening(saved: Sidecar?) {
        if let source { PlaylistStore.shared.updateDuration(source, duration: duration) }  // for the playlist's details
        if Self.isNew(saved) {
            repeatMode = false  // a new item starts in continuous mode (a playlist neighbour keeps the mode in use, below)
            split()
        } else {
            let resumed = playback.currentTime > 0 ? tr(" \(formatTime(playback.currentTime))부터 이어서 봅니다.", " Continuing from \(formatTime(playback.currentTime)).") : ""
            infoMessage = tr("저장된 문장 구분선 \(cuts.count)개를 불러왔습니다.", "Loaded \(cuts.count) saved boundaries.") + resumed + subtitleNote
        }
        // Moving through a playlist keeps the mode in use, not each item's saved one.
        if let mode = playlistMode {
            playlistMode = nil
            repeatMode = mode
        }
        if let start = playWhenReady, let source {
            playWhenReady = nil
            Task { [weak self] in
                while let self, self.source == source, !self.playback.isReady {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard let self, self.source == source else { return }
                switch start {
                case .first: self.goToSegment(0)
                case .last:
                    // The last sentence repeat mode would play (X sentences are passed over).
                    let last = (0...self.cuts.count).last { !self.skipped.indices.contains($0) || !self.skipped[$0] } ?? self.cuts.count
                    self.goToSegment(last)
                }
            }
        }
    }

    // MARK: Playlist

    enum PlayStart { case first, last }
    /// After a playlist move: which sentence of the item being opened to play once it is ready.
    @ObservationIgnored private var playWhenReady: PlayStart?
    /// The item being opened plays as soon as it can (`playEarly`); not the one reopened at launch.
    @ObservationIgnored private var autoplay = true
    /// The playback mode to keep when an item is opened from the playlist.
    @ObservationIgnored private var playlistMode: Bool?

    /// Opens a playlist entry; a file that has gone is reported instead.
    func openPlaylistEntry(_ entry: PlaylistStore.Entry, start: PlayStart? = nil) {
        guard let source = entry.mediaSource else { return }
        if source.isMissing {
            errorMessage = tr("파일을 찾을 수 없습니다: \(entry.source)", "File not found: \(entry.source)")
            return
        }
        let mode = repeatMode
        open(source)
        playWhenReady = start
        playlistMode = mode
    }

    /// The item after / before the open one in the active playlist (the first item when the open
    /// one is not in it), playing its first or last sentence. `quiet`: say nothing at the ends
    /// (an item finishing in continuous mode).
    @discardableResult
    func openPlaylistNeighbour(offset: Int, start: PlayStart = .first, quiet: Bool = false) -> Bool {
        let items = PlaylistStore.shared.active.items
        guard !items.isEmpty else {
            if !quiet { infoMessage = tr("재생 목록이 비어 있습니다 (재생 목록 → 현재 항목 추가, ⌘D).", "The playlist is empty (Playlist → Add Current Item, ⌘D).") }
            return false
        }
        let target: Int
        if let i = PlaylistStore.shared.position(of: source) {
            target = i + offset
        } else {
            if quiet { return false }  // not studying from the playlist
            target = 0
        }
        guard items.indices.contains(target) else {
            if !quiet {
                infoMessage = offset > 0 ? tr("재생 목록의 마지막 항목입니다.", "This is the last item in the playlist.")
                                         : tr("재생 목록의 첫 항목입니다.", "This is the first item in the playlist.")
            }
            return false
        }
        openPlaylistEntry(items[target], start: start)
        return true
    }

    /// Adds the open item to the active playlist.
    func addCurrentToPlaylist() {
        guard let source else { return }
        let list = PlaylistStore.shared.active.name
        infoMessage = PlaylistStore.shared.add(source, title: displayTitle ?? source.persistString)
            ? tr("'\(list)'에 추가했습니다.", "Added to '\(list)'.")
            : tr("이미 '\(list)'에 있습니다.", "Already in '\(list)'.")
    }

    private func remember(_ source: MediaSource, title: String) {
        UserDefaults.standard.set(source.persistString, forKey: Self.lastFileKey)
        RecentStore.shared.add(source, title: title)
        PlaylistStore.shared.updateTitle(source, title: title)
    }

    private func loadFrames(_ url: URL, info: MediaInfo) async throws {
        let count = min(400, max(40, Int(info.duration / 3)))
        frames = (0..<count).map {
            TimedFrame(time: MediaService.timelineFrameTime($0, count: count, duration: info.duration))
        }
        busy = tr("타임라인 생성 중", "Building the timeline")
        progress = 0
        var done = 0
        let source = MediaSource.file(url)
        try await MediaService.timelineFrames(url, duration: info.duration, count: count,
                                              height: Self.timelineFrameHeight) { [weak self] i, image in
            guard let self, self.source == source, i < self.frames.count else { return }
            self.frames[i].image = image
            done += 1
            self.progress = Double(done) / Double(count)
        }
    }

    // MARK: YouTube subtitles

    /// "youtube:en", "auto:en" or "whisper:small": where the current subtitles came from.
    private(set) var subtitleSource: String?
    /// Base language of the captions ("en"), for joining words and for Whisper.
    @ObservationIgnored private var captionLanguage: String?

    /// For the side panel.
    var subtitleSourceLabel: String? {
        guard let tag = subtitleSource else { return nil }
        let parts = tag.split(separator: ":", maxSplits: 1).map(String.init)
        let value = parts.count > 1 ? parts[1] : ""
        switch parts.first {
        case "youtube": return tr("YouTube 자막 (\(value)) → 문장 단위", "YouTube subtitles (\(value)) → sentences")
        case "auto": return tr("YouTube 자동 자막 (\(value)) → 문장 단위", "YouTube auto subtitles (\(value)) → sentences")
        case "whisper": return tr("Whisper \(value) 받아쓰기 → 문장 단위", "Whisper \(value) transcript → sentences")
        default: return tag
        }
    }

    /// Fetches the captions (or uses an earlier Whisper transcription) and turns them into
    /// sentence subtitles. Returns true when Whisper should be run in the background.
    private func loadYouTubeSubtitles(_ video: YouTubeVideo, preferred: String?) async -> Bool {
        let choice = YouTubeService.chooseCaptions(video)
        captionLanguage = choice?.language ?? video.language.map(YouTubeService.baseLanguage)
        let whisper = WhisperService.cached(MediaSource.youtubeDir(video.id))

        var words: [TimedWord] = []
        var tag: String?
        if let choice, preferred?.hasPrefix("whisper") != true || whisper == nil {
            do {
                words = SentenceSegmenter.parseJSON3(try await YouTubeService.captionData(video, choice))
                tag = choice.sourceTag
            } catch is CancellationError {
                return false
            } catch {
                infoMessage = tr("자막을 받지 못했습니다: \(error.localizedDescription)", "Couldn't get the subtitles: \(error.localizedDescription)")
            }
        }
        let localIsWeak = words.isEmpty || (choice?.isAuto == true && SentenceSegmenter.needsWhisper(words))
        if let whisper, localIsWeak || preferred?.hasPrefix("whisper") == true {
            words = whisper
            tag = WhisperService.sourceTag
        }
        if !words.isEmpty, let tag { setSubtitles(words, tag: tag) }
        return localIsWeak && whisper == nil
    }

    private func setSubtitles(_ words: [TimedWord], tag: String) {
        let cues = SentenceSegmenter.sentences(words, params: params, language: captionLanguage)
        subtitles = cues.isEmpty ? nil : Subtitles(cues: cues)
        subtitleSource = cues.isEmpty ? nil : tag
        // The caption words themselves, not the cues spread out again: their own timings are exact.
        if !cues.isEmpty {
            setSubtitleWords(words, separator: SentenceSegmenter.joinsWithoutSpaces(captionLanguage) ? "" : " ")
        }
    }

    private func setSubtitleWords(_ words: [TimedWord], separator: String) {
        subtitleWords = words.sorted { $0.start < $1.start }
        subtitleSeparator = separator
        rebuildSentenceTexts()
    }

    /// One pass over the words, sentence by sentence (cheap enough to run on every drag step).
    private func rebuildSentenceTexts() {
        guard !subtitleWords.isEmpty else {
            if !sentenceTexts.isEmpty { sentenceTexts = [] }
            return
        }
        var groups = Array(repeating: [String](), count: cuts.count + 1)
        var segment = 0
        for word in subtitleWords {
            let mid = (word.start + word.end) / 2
            while segment < cuts.count && mid >= cuts[segment] { segment += 1 }
            groups[segment].append(word.text)
        }
        let texts = groups.map { $0.joined(separator: subtitleSeparator) }
        if texts != sentenceTexts { sentenceTexts = texts }
    }

    /// The subtitle to show: the whole current sentence's text once there are sentences (also
    /// while paused or parked in the pause before it), otherwise the cue at the playhead.
    /// Reads the playback time only in the latter case, so the view redraws per sentence.
    var currentSubtitle: String? {
        guard !cuts.isEmpty else { return subtitles?.displayCue(at: playback.currentTime)?.text }
        let segment = playback.currentSegment
        guard sentenceTexts.indices.contains(segment), !sentenceTexts[segment].isEmpty else { return nil }
        return sentenceTexts[segment]
    }

    /// While a boundary is selected for editing: the subtitles of the sentences on either side of it.
    var selectedCutContext: (before: String, after: String)? {
        guard subtitles != nil, editingCut, let c = selectedCut, cuts.indices.contains(c),
              sentenceTexts.indices.contains(c + 1) else { return nil }
        return (sentenceTexts[c], sentenceTexts[c + 1])
    }

    // MARK: Whisper (background)

    /// Transcription progress while Whisper runs ("받아쓰기", 0...1).
    private(set) var whisperPhase: String?
    private(set) var whisperProgress: Double?
    var isTranscribing: Bool { whisperPhase != nil }
    @ObservationIgnored private var whisperTask: Task<Void, Never>?

    /// Transcribes the YouTube or podcast audio with faster-whisper while the user keeps studying,
    /// then replaces the subtitles and (unless boundaries were edited by hand) re-splits.
    /// `again`: transcribe anew even if there is a transcript already (it stays until the new one
    /// is complete, so cancelling keeps it).
    func startWhisper(again: Bool = false) {
        guard whisperTask == nil, let source, let dir = source.dataDir else { return }
        let audio: URL, headers: [String: String], duration: Double
        if let video = youtube, let url = video.analysisAudioURL {
            (audio, headers, duration) = (url, video.headers, video.duration)
        } else if let episode = podcast, let info {
            (audio, headers, duration) = (episode.audioURL, [:], info.duration)  // the local copy
        } else {
            return
        }
        if !again, let cached = WhisperService.cached(dir) {
            if captionLanguage == nil { captionLanguage = WhisperService.language(dir) }
            applyWhisper(cached)
            return
        }
        whisperPhase = tr("받아쓰기 준비", "Preparing to transcribe")
        whisperProgress = nil
        let language = captionLanguage  // nil for podcasts: Whisper detects it
        let report: @Sendable (String, Double?) -> Void = { [weak self] phase, p in
            Task { @MainActor in
                guard let self, self.source == source, self.whisperTask != nil else { return }
                self.whisperPhase = phase
                self.whisperProgress = p
            }
        }
        whisperTask = Task { [weak self] in
            do {
                let words = try await WhisperService.transcribe(
                    dir: dir, audioURL: audio, headers: headers, duration: duration,
                    language: language, onProgress: report)
                guard let self, !Task.isCancelled, self.source == source else { return }
                self.finishWhisper()
                if self.captionLanguage == nil { self.captionLanguage = WhisperService.language(dir) }
                self.applyWhisper(words)
            } catch {
                guard let self, !Task.isCancelled, self.source == source else { return }
                self.finishWhisper()
                if !(error is CancellationError) {
                    self.infoMessage = tr("Whisper 받아쓰기 실패: \(error.localizedDescription)", "Whisper transcription failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func applyWhisper(_ words: [TimedWord]) {
        setSubtitles(words, tag: WhisperService.sourceTag)
        if envelope == nil { return }
        if edited {
            infoMessage = tr("Whisper 받아쓰기를 마쳤습니다. 손으로 고친 구분선이 있어 Split(⌘K)으로 다시 나누세요.", "Whisper transcription finished. Boundaries were edited by hand, so press Split (⌘K) to split again.")
        } else {
            split()
            infoMessage = tr("Whisper 받아쓰기로 문장 \(sentenceCount)개로 다시 나눴습니다.", "Split again into \(sentenceCount) sentences from the Whisper transcript.") + subtitleNote
        }
        scheduleSave()
    }

    private func finishWhisper() {
        whisperTask = nil
        whisperPhase = nil
        whisperProgress = nil
    }

    /// Asks first: transcribing again takes minutes and, unless boundaries were edited by hand,
    /// replaces them when it finishes.
    func confirmWhisperAgain() {
        let alert = NSAlert()
        alert.messageText = tr("Whisper로 다시 받아쓸까요?", "Transcribe again with Whisper?")
        alert.informativeText = tr("몇 분 걸립니다. 끝나면 자막을 새로 만들고, 손으로 고친 구분선이 없으면 문장도 다시 나눕니다. 받아쓰는 중에 취소하면 지금 자막이 그대로 남습니다.",
                                   "This takes a few minutes. When it finishes, the subtitles are rebuilt, and the sentences split again unless boundaries were edited by hand. Cancelling while it runs keeps the current subtitles.")
        alert.addButton(withTitle: tr("다시 받아쓰기", "Transcribe Again"))
        alert.addButton(withTitle: tr("취소", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { startWhisper(again: true) }
    }

    func cancelWhisper() {
        whisperTask?.cancel()
        finishWhisper()
    }

    // MARK: Stream recovery

    @ObservationIgnored private var streamRecoveries = 0

    /// A YouTube stream failed (URLs expire after a few hours, or the HLS playlist was refused):
    /// resolve again and continue at the same place, the second time with the progressive streams.
    private func recoverStream(_ message: String) {
        guard case .youtube(let id)? = source, let current = youtube else {
            errorMessage = tr("재생 오류: \(message)", "Playback error: \(message)")
            return
        }
        guard streamRecoveries < 3 else {
            errorMessage = tr("YouTube 스트림 재생에 계속 실패합니다: \(message)", "The YouTube stream keeps failing: \(message)")
            return
        }
        streamRecoveries += 1
        let progressive = streamRecoveries >= 2 || current.hlsURL == nil
        let source = MediaSource.youtube(id: id)
        infoMessage = tr("스트림을 다시 연결하는 중…", "Reconnecting the stream…")
        Task { [weak self] in
            do {
                let video = try await YouTubeService.resolve(id)
                guard let self, self.source == source else { return }
                let item = try await YouTubeService.playerItem(video, progressive: progressive)
                guard self.source == source else { return }
                self.youtube = video
                self.playback.load(item: item)
                self.infoMessage = tr("스트림을 다시 연결했습니다.", "Stream reconnected.")
            } catch {
                self?.errorMessage = tr("스트림을 다시 연결하지 못했습니다: \(error.localizedDescription)", "Couldn't reconnect the stream: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Sentence split

    /// Splits into sentences with the current settings. Asks first when boundaries were edited by hand.
    func resplit() {
        guard envelope != nil else { return }
        if edited {
            let alert = NSAlert()
            alert.messageText = tr("손으로 고친 구분선이 있습니다", "Boundaries were edited by hand")
            alert.informativeText = tr("다시 분리하면 지금 구분선을 모두 새로 만듭니다. 계속할까요?", "Splitting again replaces all current boundaries. Continue?")
            alert.addButton(withTitle: tr("다시 분리", "Split Again"))
            alert.addButton(withTitle: tr("취소", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        split()
    }

    private func split() {
        guard let envelope else { return }
        var new = SentenceSplitter.split(envelope, params: params, duration: duration)
        if params.useSubtitles, let subtitles {
            new = SentenceSplitter.addSubtitleBoundaries(new, subtitles: subtitles, env: envelope,
                                                         params: params, duration: duration)
        }
        // Keep X marks and bookmarks: a new sentence is marked if its middle lies in a marked old one.
        let oldBounds = [0.0] + cuts + [duration]
        let newBounds = [0.0] + new + [duration]
        func carry(_ old: [Bool]) -> [Bool] {
            zip(newBounds, newBounds.dropFirst()).map { a, b -> Bool in
                let mid = (a + b) / 2
                let i = (oldBounds.dropFirst().firstIndex(where: { mid < $0 }) ?? oldBounds.count - 1) - 1
                return old.indices.contains(i) && old[i]
            }
        }
        let marks = carry(skipped), marks2 = carry(bookmarked)
        cuts = new
        skipped = marks
        bookmarked = marks2
        selectedCut = nil
        edited = false
        scheduleSave()
        infoMessage = tr("문장 \(sentenceCount)개로 나눴습니다. 구분선은 드래그·키보드로 고칠 수 있습니다.", "Split into \(sentenceCount) sentences. Fix boundaries by dragging or with the keyboard.") + subtitleNote
    }

    private var subtitleNote: String {
        subtitles.map {
            isOnline ? tr(" 자막을 문장 \($0.cues.count)개로 정리했습니다.", " Subtitles regrouped into \($0.cues.count) sentences.")
                      : tr(" 자막 \($0.cues.count)개를 불러왔습니다.", " Loaded \($0.cues.count) subtitles.")
        } ?? ""
    }

    /// The silence threshold (dB) the current settings give, for drawing.
    var silenceThreshold: Float? {
        envelope.map { SentenceSplitter.threshold($0, params) }
    }

    // MARK: Editing

    private func markEdited() {
        edited = true
        scheduleSave()
    }

    /// Adds a cut and returns its index, or nil when it is too close to an existing cut or an end.
    @discardableResult
    func addCut(at time: Double) -> Int? {
        guard info != nil, time > Self.minGap, time < duration - Self.minGap else { return nil }
        guard !cuts.contains(where: { abs($0 - time) < Self.minGap }) else { return nil }
        let segment = segmentIndex(at: time)
        skipped.insert(skipped[segment], at: segment + 1)  // both halves keep the mark
        bookmarked.insert(bookmarked[segment], at: segment + 1)
        var new = cuts
        new.append(time)
        new.sort()
        cuts = new
        markEdited()
        let index = cuts.firstIndex(of: time)
        selectedCut = index
        editingCut = true
        return index
    }

    /// Moves a cut, clamped between its neighbours so indices stay stable.
    func moveCut(_ index: Int, to time: Double) {
        guard cuts.indices.contains(index) else { return }
        let lower = (index > 0 ? cuts[index - 1] : 0) + Self.minGap
        let upper = (index < cuts.count - 1 ? cuts[index + 1] : duration) - Self.minGap
        guard lower <= upper else { return }
        cuts[index] = min(max(time, lower), upper)
        if selectedCut == index { editingCut = true }
        markEdited()
    }

    func removeCut(_ index: Int) {
        guard cuts.indices.contains(index) else { return }
        // The merged sentence stays marked only if both halves were.
        skipped[index] = skipped[index] && skipped[index + 1]
        skipped.remove(at: index + 1)
        // A bookmark is kept if either half had one.
        bookmarked[index] = bookmarked[index] || bookmarked[index + 1]
        bookmarked.remove(at: index + 1)
        cuts.remove(at: index)
        selectedCut = nil
        markEdited()
    }

    /// After a split setting changes: split again, unless boundaries were edited by hand.
    func autoSplit() {
        if edited {
            infoMessage = tr("손으로 고친 구분선이 있어 자동으로 다시 나누지 않았습니다. Split(⌘K)을 누르세요.", "Boundaries were edited by hand, so they were not split again automatically. Press Split (⌘K).")
        } else {
            resplit()
        }
    }

    /// Removes every boundary after `time`, so the rest becomes one sentence: a music video split
    /// by song, one song at a time. It keeps a bookmark if any part had one, an X only if all did.
    func removeCuts(after time: Double) {
        guard let first = cuts.firstIndex(where: { $0 > time }) else { return }
        skipped[first] = skipped[first...].allSatisfy { $0 }
        skipped.removeSubrange((first + 1)...)
        bookmarked[first] = bookmarked[first...].contains(true)
        bookmarked.removeSubrange((first + 1)...)
        cuts.removeSubrange(first...)
        selectedCut = nil
        markEdited()
    }

    func removeSelectedCut() {
        if let selectedCut { removeCut(selectedCut) }
    }

    /// Moves the selected cut (or the one nearest the playhead) by fine steps and shows it.
    func nudgeCut(steps: Int) {
        guard !cuts.isEmpty else { return }
        let t = playback.currentTime
        let i = selectedCut ?? cuts.indices.min { abs(cuts[$0] - t) < abs(cuts[$1] - t) }!
        selectedCut = i
        moveCut(i, to: cuts[i] + Double(steps) * stepDuration)
        playback.pause()
        playback.seek(to: cuts[i])
    }

    func addCutAtPlayhead() {
        addCut(at: playback.currentTime)
    }

    // MARK: Sentences

    /// Sentence boundaries including the start and end of the file: sentence i is
    /// bounds[i]..<bounds[i + 1]. Kept up to date with `cuts`.
    private(set) var bounds: [Double] = [0, 0.001]
    /// A typical short sentence length (5th percentile, at least 1 s): the timeline gives
    /// sentences this long room for their number.
    private(set) var shortSentence: Double = 1

    private func updateBounds() {
        let end = max(duration, 0.001)
        bounds = [0.0] + cuts + [end]
        let lengths = zip(bounds, bounds.dropFirst()).map { $1 - $0 }.sorted()
        shortSentence = max(lengths.isEmpty ? end : lengths[lengths.count / 20], 1.0)
    }

    /// Index of the sentence containing `time` (a boundary belongs to the sentence it starts).
    func segmentIndex(at time: Double) -> Int {
        // First cut after `time` (binary search).
        var lo = 0, hi = cuts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cuts[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Sentences overlapping t0..<t1.
    func segments(in t0: Double, _ t1: Double) -> Range<Int> {
        let first = segmentIndex(at: t0)
        let last = t1 >= duration ? cuts.count : segmentIndex(at: max(t0, t1 - 1e-9))
        return first..<(max(first, last) + 1)
    }

    func segmentStart(_ i: Int) -> Double { i <= 0 ? 0 : cuts[min(i, cuts.count) - 1] }
    func segmentEnd(_ i: Int) -> Double { i < cuts.count ? cuts[max(i, 0)] : duration }

    var currentSegment: Int { playback.currentSegment }

    /// Moves to the start of the previous / next sentence and plays from there.
    /// In repeat mode sentences marked with X are passed over.
    func goToSegment(offset: Int) {
        guard info != nil, offset != 0 else { return }
        var target = currentSegment + offset
        if repeatMode {
            let dir = offset > 0 ? 1 : -1
            while (0...cuts.count).contains(target), skipped[target] { target += dir }
            guard (0...cuts.count).contains(target) else {
                // Past the first / last sentence: on into the neighbouring playlist item.
                if PlaylistStore.shared.position(of: source) != nil,
                   openPlaylistNeighbour(offset: dir, start: dir > 0 ? .first : .last, quiet: true) { return }
                infoMessage = dir > 0 ? tr("뒤에 재생할 문장이 없습니다 (X 표시 문장은 건너뜁니다).", "No sentence to play after this one (sentences marked X are passed over).")
                                      : tr("앞에 재생할 문장이 없습니다 (X 표시 문장은 건너뜁니다).", "No sentence to play before this one (sentences marked X are passed over).")
                return
            }
        }
        goToSegment(target)
    }

    /// Marks / unmarks a sentence with X.
    func toggleSkip(_ i: Int) {
        guard skipped.indices.contains(i) else { return }
        skipped[i].toggle()
    }

    func toggleSkipAtPlayhead() {
        toggleSkip(currentSegment)
    }

    /// Bookmarks / unbookmarks a sentence (B).
    func toggleBookmark(_ i: Int) {
        guard bookmarked.indices.contains(i) else { return }
        bookmarked[i].toggle()
    }

    func toggleBookmarkAtPlayhead() {
        toggleBookmark(currentSegment)
    }

    /// Moves to the next / previous bookmarked sentence (Tab / ⇧Tab) and plays it, wrapping around
    /// at the ends.
    func goToBookmark(forward: Bool) {
        guard info != nil else { return }
        let marked = bookmarked.indices.filter { bookmarked[$0] }
        guard !marked.isEmpty else {
            infoMessage = tr("북마크한 문장이 없습니다 (B로 북마크합니다).", "No bookmarked sentences (B bookmarks one).")
            return
        }
        let current = currentSegment
        let target = forward
            ? marked.first(where: { $0 > current }) ?? marked[0]
            : marked.last(where: { $0 < current }) ?? marked[marked.count - 1]
        goToSegment(target)
    }

    /// Moves to the start of sentence `i` and plays from there.
    func goToSegment(_ i: Int) {
        guard info != nil else { return }
        selectedCut = nil
        seekAndPlay(segmentStart(min(max(i, 0), cuts.count)))
    }

    /// Plays the current sentence again from its start.
    func replaySegment() {
        guard info != nil else { return }
        seekAndPlay(segmentStart(currentSegment))
    }

    /// Jumps to the previous / next boundary and selects it (for fixing it), stopped there.
    func jumpToCut(forward: Bool) {
        let t = playback.currentTime
        let eps = stepDuration * 0.5
        let target = forward
            ? cuts.first(where: { $0 > t + eps }) ?? duration
            : cuts.last(where: { $0 < t - eps }) ?? 0
        selectedCut = cuts.firstIndex(of: target)
        playback.pause()
        playback.seek(to: target)
    }

    /// Seeks and starts playback, except at the very end of the file (play would restart from 0).
    private func seekAndPlay(_ time: Double) {
        playback.seek(to: time)
        if time < duration - 0.05 { playback.play() }
    }

    // MARK: Sidecar

    private func scheduleSave() {
        guard !restoring, source != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes a pending save right away (before opening another file or quitting).
    func flushSave() {
        saveTask?.cancel()
        saveNow()
    }

    /// Takes the boundaries, marks and split settings from the sidecar a sync has just replaced, in place: the
    /// media is not loaded again and the playhead stays (what is in memory is not saved first).
    func takeSidecarFromDisk() {
        saveTask?.cancel()
        saveTask = nil
        guard let source, let sidecar = SidecarStore.load(for: source) else { return }
        let n = sidecar.cuts.count + 1
        selectedCut = nil
        skipped = sidecar.skipped?.count == n ? sidecar.skipped! : Array(repeating: false, count: n)
        bookmarked = sidecar.bookmarked?.count == n ? sidecar.bookmarked! : Array(repeating: false, count: n)
        edited = sidecar.edited
        if params != sidecar.params { params = sidecar.params }
        cuts = sidecar.cuts
        saveTask?.cancel()  // the setters above schedule a save of what is now on disk anyway
        saveTask = nil
    }

    private func saveNow() {
        saveTask = nil
        // While syncing, the sidecar may be replaced with the phone's changes; saved after the sync.
        guard !phoneSyncing, let source, envelope != nil || !cuts.isEmpty else { return }
        let sidecar = Sidecar(cuts: cuts, params: params, repeatMode: repeatMode, edited: edited,
                              position: playback.currentTime, skipped: skipped, bookmarked: bookmarked,
                              subtitleSource: subtitleSource)
        do {
            try SidecarStore.save(sidecar, for: source)
        } catch {
            infoMessage = tr("구분선을 저장하지 못했습니다: \(error.localizedDescription)", "Couldn't save the boundaries: \(error.localizedDescription)")
        }
    }

    // MARK: Task plumbing

    func cancel() {
        mainTask?.cancel()
        mainTask = nil
        busy = nil
        progress = nil
    }

    private func runMain(_ label: String, _ work: @escaping @MainActor () async throws -> Void) {
        mainTask?.cancel()
        busy = label
        progress = nil
        mainTask = Task { [weak self] in
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
            if !Task.isCancelled {
                self?.busy = nil
                self?.progress = nil
            }
        }
    }

    // MARK: Thumbnails

    /// The timeline frame nearest to `time` (sorted array).
    func nearestFrame(to time: Double) -> NSImage? {
        var best: NSImage?, bestDistance = Double.infinity
        for f in frames {
            guard let image = f.image else { continue }
            let d = abs(f.time - time)
            if d < bestDistance { best = image; bestDistance = d }
        }
        return best
    }
}
