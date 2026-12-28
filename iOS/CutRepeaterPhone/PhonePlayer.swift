import AVFoundation
import MediaPlayer
import Observation
import UIKit

/// One item from the Mac, played with the Mac's playback engine (`PlaybackController`): the boundaries,
/// subtitle words and marks from the item folder; the media from the folder (podcasts, files) or streamed
/// (YouTube). Bookmarks, X marks, mode and position are written back to `sidecar.json`.
@Observable
@MainActor
final class PhonePlayer {
    static let shared = PhonePlayer()

    let playback = PlaybackController()
    private(set) var entry: PlaylistStore.Entry?
    private(set) var playlistID: UUID?
    private(set) var item: PhoneFormat.Item?
    private(set) var dir: URL?
    private(set) var envelope: Envelope?
    /// The item has no waveform (the Mac had not analysed it when it synced).
    private(set) var envelopeMissing = false
    private(set) var sentenceTexts: [String] = []
    private(set) var skipped: [Bool] = [false]
    private(set) var bookmarked: [Bool] = [false]
    private(set) var loading: String?
    var message: String?
    /// V: the subtitle under the picture. ⇧V on the Mac: the sentence list unmasked.
    var showSubtitles = UserDefaults.standard.object(forKey: "showSubtitles") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSubtitles, forKey: "showSubtitles") }
    }
    var revealList = UserDefaults.standard.bool(forKey: "revealList") {
        didSet { UserDefaults.standard.set(revealList, forKey: "revealList") }
    }
    /// The boundary being edited on the waveform (tapped, dragged, nudged or just added); playing clears it.
    var selectedCut: Int?
    /// Two fingers are pinching the waveform (so the picture/waveform page swipe stays put).
    @ObservationIgnored var waveformPinching = false
    /// Two fingers are swiping the picture/waveform page sideways (so it does not become a pinch).
    @ObservationIgnored var waveformSwiping = false

    @ObservationIgnored private var sidecar: Sidecar?
    /// The sidecar as last read from or written to the item folder: what the Mac may have replaced since.
    @ObservationIgnored private var onDisk: Sidecar?
    @ObservationIgnored private var sidecarWatch: Task<Void, Never>?
    @ObservationIgnored private var words: [TimedWord] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var recoveries = 0

    var cuts: [Double] { playback.cuts }
    var repeatMode: Bool { playback.repeatMode }
    var currentSegment: Int { playback.currentSegment }
    var separator: String { item?.separator ?? " " }
    var isYouTube: Bool { item.flatMap { MediaSource(string: $0.source) }?.youtubeID != nil }
    var showsVideo: Bool { isYouTube || item?.hasVideo == true }

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        playback.onPositionChange = { [weak self] in self?.scheduleSave() }
        playback.onReachEnd = { [weak self] in self?.reachedEnd() }
        playback.onFailure = { [weak self] message in self?.playbackFailed(message) }
        playback.onPlay = { [weak self] in self?.selectedCut = nil }
        setUpRemoteCommands()
    }

    // MARK: Opening

    enum Start { case saved, first, last }

    func open(_ entry: PlaylistStore.Entry, in playlistID: UUID, start: Start = .saved, play: Bool = false) {
        guard let dir = LibraryStore.shared.itemDir(entry) else {
            message = tr("맥에서 아직 보내지 않은 항목입니다.", "This item hasn't been sent from the Mac yet.")
            return
        }
        flushSave()
        loadTask?.cancel()
        playback.unload()
        self.entry = entry
        self.playlistID = playlistID
        self.dir = dir
        item = nil
        envelope = nil
        sentenceTexts = []
        words = []
        sidecar = nil
        message = nil
        recoveries = 0
        loading = tr("불러오는 중…", "Loading…")
        loadTask = Task { await load(dir, start: start, play: play) }
    }

    private func load(_ dir: URL, start: Start, play: Bool) async {
        do {
            let itemURL = dir.appendingPathComponent("item.json")
            let sidecarURL = dir.appendingPathComponent("sidecar.json")
            let wordsURL = dir.appendingPathComponent("words.json")
            for url in [itemURL, sidecarURL, wordsURL] { await ICloud.download(url) }
            let item = try LibraryStore.decoder.decode(PhoneFormat.Item.self, from: Data(contentsOf: itemURL))
            let sidecar = try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: sidecarURL))
            let words = (try? JSONDecoder().decode([PhoneFormat.Word].self, from: Data(contentsOf: wordsURL)))?.map(\.timedWord) ?? []
            guard !Task.isCancelled else { return }
            self.item = item
            self.sidecar = sidecar
            self.onDisk = sidecar
            earlierStructures = []
            needsRewrite = false
            watchSidecar(dir)
            self.words = words.sorted { $0.start < $1.start }
            let n = sidecar.cuts.count + 1
            skipped = sidecar.skipped?.count == n ? sidecar.skipped! : Array(repeating: false, count: n)
            bookmarked = sidecar.bookmarked?.count == n ? sidecar.bookmarked! : Array(repeating: false, count: n)
            playback.cuts = sidecar.cuts
            playback.repeatMode = sidecar.repeatMode
            playback.duration = item.duration
            switch start {
            case .saved: playback.currentTime = sidecar.position ?? 0
            case .first: playback.currentTime = 0
            case .last: playback.currentTime = sidecar.cuts.last ?? 0
            }
            selectedCut = nil
            rebuildSentenceTexts()
            loadEnvelope(dir)
            try await loadMedia(item, dir: dir)
            guard !Task.isCancelled else { return }
            loading = nil
            updateNowPlaying()
            if play { playback.play() }
        } catch is CancellationError {
        } catch {
            loading = nil
            message = error.localizedDescription
        }
    }

    private func loadMedia(_ item: PhoneFormat.Item, dir: URL) async throws {
        if let name = item.media {
            let url = dir.appendingPathComponent(name)
            loading = tr("iCloud에서 받는 중…", "Downloading from iCloud…")
            await ICloud.download(url, timeout: 600)
            playback.load(url)
        } else if let id = MediaSource(string: item.source)?.youtubeID {
            loading = tr("YouTube 연결 중…", "Connecting to YouTube…")
            let (playerItem, duration) = try await YouTubeResolver.playerItem(videoID: id)
            if let duration, item.duration > 0, abs(duration - item.duration) > 2 {
                message = tr("스트림 길이(\(Int(duration))초)가 맥(\(Int(item.duration))초)과 달라 구분선이 어긋날 수 있습니다.",
                             "The stream's length (\(Int(duration)) s) differs from the Mac's (\(Int(item.duration)) s); boundaries may be off.")
            }
            if item.duration <= 0, let duration { playback.duration = duration }
            playback.load(item: playerItem)
        } else {
            throw YouTubeResolver.Failure.noStream
        }
        if let entry { LibraryStore.shared.noteDuration(entry.id, playback.duration) }
    }

    private func loadEnvelope(_ dir: URL) {
        let url = dir.appendingPathComponent("envelope.bin")
        envelopeMissing = false
        Task.detached(priority: .utility) {
            await ICloud.download(url)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let env = EnvelopeCache.decode(data, samples: false) else {
                await MainActor.run { if self.dir == dir { self.envelopeMissing = true } }
                return
            }
            await MainActor.run { if self.dir == dir { self.envelope = env } }
        }
    }

    /// An expired stream URL: ask YouTube again and carry on from the same place (as the Mac does).
    private func playbackFailed(_ message: String) {
        guard isYouTube, recoveries < 2, let item, let dir else {
            self.message = message
            return
        }
        recoveries += 1
        let resume = playback.currentTime
        loadTask = Task {
            do {
                try await loadMedia(item, dir: dir)
                playback.seek(to: resume)
                playback.play()
            } catch {
                self.message = error.localizedDescription
            }
        }
    }

    private func rebuildSentenceTexts() {
        let cuts = playback.cuts
        guard !words.isEmpty else { sentenceTexts = []; return }
        var groups = Array(repeating: [String](), count: cuts.count + 1)
        var segment = 0
        for word in words {
            let mid = (word.start + word.end) / 2
            while segment < cuts.count && mid >= cuts[segment] { segment += 1 }
            groups[segment].append(word.text)
        }
        sentenceTexts = groups.map { $0.joined(separator: separator) }
    }

    // MARK: Study

    var currentSubtitle: String? {
        let i = playback.currentSegment
        guard sentenceTexts.indices.contains(i), !sentenceTexts[i].isEmpty else { return nil }
        return sentenceTexts[i]
    }

    func segmentStart(_ i: Int) -> Double { i <= 0 ? 0 : cuts[min(i, cuts.count) - 1] }

    func togglePlay() { playback.togglePlay() }

    func toggleMode() {
        playback.repeatMode.toggle()
        scheduleSave()
    }

    func replay() { seekAndPlay(segmentStart(currentSegment)) }

    func goToSegment(_ i: Int) { seekAndPlay(segmentStart(min(max(i, 0), cuts.count))) }

    /// The previous / next sentence; in repeat mode X sentences are passed over, and past either end
    /// the neighbouring playlist item is opened (its last / first sentence), as on the Mac.
    func goToSegment(offset: Int) {
        guard item != nil, offset != 0 else { return }
        var target = currentSegment + offset
        if repeatMode {
            let dir = offset > 0 ? 1 : -1
            while (0...cuts.count).contains(target), skipped[target] { target += dir }
            guard (0...cuts.count).contains(target) else {
                if !openNeighbour(dir, start: dir > 0 ? .first : .last) {
                    message = dir > 0 ? tr("뒤에 재생할 문장이 없습니다.", "No sentence after this one.")
                                      : tr("앞에 재생할 문장이 없습니다.", "No sentence before this one.")
                }
                return
            }
        }
        goToSegment(target)
    }

    func toggleBookmark(_ i: Int? = nil) {
        let i = i ?? currentSegment
        guard bookmarked.indices.contains(i) else { return }
        bookmarked[i].toggle()
        scheduleSave()
    }

    func toggleSkip(_ i: Int) {
        guard skipped.indices.contains(i) else { return }
        skipped[i].toggle()
        scheduleSave()
    }

    private func seekAndPlay(_ time: Double) {
        playback.seek(to: time)
        if time < playback.duration - 0.05 { playback.play() }
    }

    // MARK: Editing boundaries (the same rules as the Mac's ProjectModel)

    static let minGap = 0.2
    /// One nudge: 0.01 s.
    static let step = 0.01

    private func setCuts(_ cuts: [Double]) {
        playback.cuts = cuts
        rebuildSentenceTexts()
        scheduleSave()
    }

    /// Adds a cut and selects it, unless it is too close to another cut or an end. Both halves keep the marks.
    @discardableResult
    func addCut(at time: Double) -> Bool {
        guard item != nil, time > Self.minGap, time < playback.duration - Self.minGap,
              !cuts.contains(where: { abs($0 - time) < Self.minGap }) else { return false }
        let segment = cuts.firstIndex { $0 > time } ?? cuts.count
        skipped.insert(skipped[segment], at: segment + 1)
        bookmarked.insert(bookmarked[segment], at: segment + 1)
        setCuts((cuts + [time]).sorted())
        selectedCut = cuts.firstIndex(of: time)
        return true
    }

    /// Moves a cut, clamped between its neighbours so the indices stay the same.
    func moveCut(_ index: Int, to time: Double) {
        guard cuts.indices.contains(index) else { return }
        let lower = (index > 0 ? cuts[index - 1] : 0) + Self.minGap
        let upper = (index < cuts.count - 1 ? cuts[index + 1] : playback.duration) - Self.minGap
        guard lower <= upper else { return }
        var new = cuts
        new[index] = min(max(time, lower), upper)
        setCuts(new)
    }

    /// Removes a cut: the merged sentence keeps a bookmark if either half had one, an X only if both did.
    func removeCut(_ index: Int) {
        guard cuts.indices.contains(index) else { return }
        skipped[index] = skipped[index] && skipped[index + 1]
        skipped.remove(at: index + 1)
        bookmarked[index] = bookmarked[index] || bookmarked[index + 1]
        bookmarked.remove(at: index + 1)
        var new = cuts
        new.remove(at: index)
        selectedCut = nil
        setCuts(new)
    }

    /// Moves the selected cut by fine steps, pauses and puts the playhead on it.
    func nudgeCut(steps: Int) {
        guard let i = selectedCut, cuts.indices.contains(i) else { return }
        moveCut(i, to: cuts[i] + Double(steps) * Self.step)
        playback.pause()
        playback.seek(to: cuts[i])
    }

    /// While a boundary is selected: the end of the sentence before it and the start of the one after.
    var selectedCutContext: (before: String, after: String)? {
        guard let c = selectedCut, cuts.indices.contains(c), sentenceTexts.indices.contains(c + 1) else { return nil }
        return (sentenceTexts[c], sentenceTexts[c + 1])
    }

    // MARK: Playlist

    private var neighbours: [PlaylistStore.Entry] {
        guard let playlistID else { return [] }
        return LibraryStore.shared.playlist(playlistID)?.items.filter { LibraryStore.shared.itemDir($0) != nil } ?? []
    }

    @discardableResult
    func openNeighbour(_ offset: Int, start: Start) -> Bool {
        let list = neighbours
        guard let entry, let playlistID, let i = list.firstIndex(where: { $0.id == entry.id }),
              list.indices.contains(i + offset) else { return false }
        let mode = repeatMode
        open(list[i + offset], in: playlistID, start: start, play: true)
        pendingMode = mode
        return true
    }

    /// The mode carries on into the next item (the item's own saved mode is not used), as on the Mac.
    @ObservationIgnored private var pendingMode: Bool? {
        didSet {
            guard let mode = pendingMode else { return }
            Task { @MainActor in
                while loading != nil { try? await Task.sleep(for: .milliseconds(100)) }
                playback.repeatMode = mode
                pendingMode = nil
            }
        }
    }

    private func reachedEnd() {
        if !openNeighbour(1, start: .first) { updateNowPlaying() }
    }

    // MARK: Saving

    private func scheduleSave() {
        guard sidecar != nil else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveNow()
        }
        updateNowPlaying()
    }

    func flushSave() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveNow()
    }

    /// The state as a sidecar, for saving and merging.
    private func currentSidecar() -> Sidecar? {
        guard var sidecar else { return nil }
        sidecar.position = playback.currentTime
        sidecar.repeatMode = playback.repeatMode
        sidecar.skipped = skipped
        sidecar.bookmarked = bookmarked
        if sidecar.cuts != playback.cuts {
            sidecar.cuts = playback.cuts
            sidecar.edited = true  // the Mac does not split these again by itself
        }
        return sidecar
    }

    /// If the Mac wrote the open item's sidecar since it was read here (a sync while the item is open), takes
    /// what the Mac changed and keeps what was changed here, as the Mac's sync merges. Called before saving
    /// and when the app comes back to the front.
    func mergeFromDisk() {
        guard let dir, let mine = currentSidecar(), let onDisk else { return }
        let url = dir.appendingPathComponent("sidecar.json")
        guard let data = try? Data(contentsOf: url), let disk = try? JSONDecoder().decode(Sidecar.self, from: data),
              !disk.sameContent(onDisk) else { return }
        var result = Sidecar.merge(base: onDisk, local: mine, localDate: .distantPast, other: disk, otherDate: .distantFuture)
        if result.tookStructure, earlierStructures.contains(disk.structure) {
            // The Mac sent back a version this phone had before (it synced before iCloud brought it the newer
            // one): keep what is here and write it again.
            result.merged.takeStructure(from: mine)
            result.tookStructure = false
            needsRewrite = true
        }
        result.merged.subtitleSource = disk.subtitleSource  // the Mac's
        remember(onDisk)
        self.onDisk = disk
        sidecar = result.merged
        if result.tookStructure {
            let merged = result.merged
            let n = merged.cuts.count + 1
            skipped = merged.skipped?.count == n ? merged.skipped! : Array(repeating: false, count: n)
            bookmarked = merged.bookmarked?.count == n ? merged.bookmarked! : Array(repeating: false, count: n)
            selectedCut = nil
            playback.cuts = merged.cuts
            rebuildSentenceTexts()
            // Only for something to see (boundaries, marks), not for a split setting alone.
            let before = mine.structure, after = merged.structure
            if before.cuts != after.cuts || before.skipped != after.skipped || before.bookmarked != after.bookmarked {
                message = tr("맥과 동기화 완료", "Synced with Mac")
            }
        }
        if result.tookPlace {
            playback.repeatMode = result.merged.repeatMode
        }
        scheduleSave()
    }

    /// While an item is open: every 3 seconds, if its sidecar changed on disk (the Mac synced), takes the change.
    private func watchSidecar(_ dir: URL) {
        sidecarWatch?.cancel()
        let url = dir.appendingPathComponent("sidecar.json")
        sidecarWatch = Task { [weak self] in
            var last = PhoneFormat.modificationDate(url)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.dir == dir else { return }
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)  // a newer version from iCloud
                let now = PhoneFormat.modificationDate(url)
                if now != last {
                    last = now
                    self.mergeFromDisk()
                }
            }
        }
    }

    /// Back in the front: fetches the open item's sidecar from iCloud and takes what the Mac changed.
    func refreshFromMac() async {
        guard let dir else { return }
        await ICloud.download(dir.appendingPathComponent("sidecar.json"))
        mergeFromDisk()
    }

    /// Structures this phone has read or written before the current one (the last few), to tell a stale copy
    /// coming back from the Mac from a real change made there.
    @ObservationIgnored private var earlierStructures: [Sidecar.Structure] = []
    /// A stale copy was ignored: write ours even if it looks unchanged.
    @ObservationIgnored private var needsRewrite = false

    private func remember(_ sidecar: Sidecar) {
        let s = sidecar.structure
        earlierStructures.removeAll { $0 == s }
        earlierStructures.append(s)
        if earlierStructures.count > 8 { earlierStructures.removeFirst() }
    }

    /// Writes the sidecar back; its newer modification time makes the Mac take it when the item is opened there.
    private func saveNow() {
        saveTask = nil
        mergeFromDisk()
        saveTask?.cancel()
        saveTask = nil
        guard let sidecar = currentSidecar(), let dir else { return }
        self.sidecar = sidecar
        if !needsRewrite, let onDisk, sidecar.sameContent(onDisk) { return }  // nothing new: the Mac's copy stays the newer one
        needsRewrite = false
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(sidecar).write(to: dir.appendingPathComponent("sidecar.json"), options: .atomic)
            if let onDisk { remember(onDisk) }
            onDisk = sidecar
            LibraryStore.shared.sidecarChanged()
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Lock screen, AirPods

    private func setUpRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.playback.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.playback.pause(); return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.togglePlay(); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.goToSegment(offset: 1); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.goToSegment(offset: -1); return .success }
    }

    func updateNowPlaying() {
        guard let item else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: tr("문장 \(currentSegment + 1) / \(cuts.count + 1)", "Sentence \(currentSegment + 1) of \(cuts.count + 1)"),
            MPMediaItemPropertyPlaybackDuration: playback.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: playback.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playback.isPlaying ? 1.0 : 0.0,
        ]
    }
}
