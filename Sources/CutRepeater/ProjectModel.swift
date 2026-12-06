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
    private(set) var mediaURL: URL?
    private(set) var info: MediaInfo? { didSet { updateBounds() } }
    private(set) var envelope: Envelope?
    private(set) var frames: [TimedFrame] = []
    /// From an .srt file next to the media, if there is one.
    private(set) var subtitles: Subtitles?
    var showSubtitles = true

    // Sentences
    private(set) var cuts: [Double] = [] {
        didSet {
            playback.cuts = cuts
            updateBounds()
            // Edits adjust `skipped` first; this only guards against a mismatch.
            if skipped.count != cuts.count + 1 {
                skipped = Array((skipped + Array(repeating: false, count: cuts.count + 1)).prefix(cuts.count + 1))
            }
            scheduleSave()
        }
    }
    /// One flag per sentence (cuts.count + 1): sentences marked with X, which repeat-mode
    /// navigation (↑/↓, A/D) passes over. Continuous playback and number clicks still play them.
    private(set) var skipped: [Bool] = [false] { didSet { scheduleSave() } }
    var skippedCount: Int { skipped.filter { $0 }.count }
    var selectedCut: Int?
    var params = SplitParams() { didSet { scheduleSave() } }
    /// Boundaries were changed by hand since the last automatic split.
    private(set) var edited = false

    // Status
    private(set) var busy: String?
    private(set) var progress: Double?
    var errorMessage: String?
    var infoMessage: String?

    let playback = PlaybackController()

    // Timeline zoom (1 = whole file in as few rows as fit the sentence numbers)
    /// Zoom levels 1×, 2×, 3×, 4× (whole steps only).
    static let zoomRange = 1.0...4.0
    var zoom: Double = 1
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
    }

    static let timelineFrameHeight = 60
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

    /// Opens the file studied last time, if it still exists. Returns false when there is none.
    @discardableResult
    func openLastFile() -> Bool {
        guard let path = UserDefaults.standard.string(forKey: Self.lastFileKey),
              FileManager.default.fileExists(atPath: path) else { return false }
        open(URL(fileURLWithPath: path))
        return true
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = MediaService.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = "영상(.mp4) 또는 음성(.mp3) 파일을 선택하세요"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        guard FFmpeg.isAvailable else {
            errorMessage = FFmpegError.notFound("ffmpeg").errorDescription
            return
        }
        flushSave()
        mainTask?.cancel()
        playback.unload()
        restoring = true
        mediaURL = nil  // nothing is saved until the new file is set up
        info = nil
        envelope = nil
        frames = []
        subtitles = nil
        skipped = [false]
        cuts = []
        selectedCut = nil
        edited = false
        infoMessage = nil

        runMain("여는 중") { [self] in
            let info = try await MediaService.probe(url)
            guard info.duration > 0 else {
                throw FFmpegError.failed(tool: "ffprobe", status: 0, message: "재생 길이를 알 수 없습니다.")
            }
            self.info = info
            playback.duration = info.duration
            playback.load(url)
            mediaURL = url
            UserDefaults.standard.set(url.path, forKey: Self.lastFileKey)
            subtitles = Subtitles.load(for: url)

            let saved = SidecarStore.load(for: url)
            if let saved {
                params = saved.params
                repeatMode = saved.repeatMode
                cuts = saved.cuts.filter { $0 > 0 && $0 < info.duration }.sorted()
                if let s = saved.skipped, s.count == cuts.count + 1 { skipped = s }
                edited = saved.edited
                if let p = saved.position, p > 0, p < info.duration - 0.5 {
                    playback.seek(to: p)
                }
            }
            restoring = false

            busy = "파형 분석 중"
            let env = try await MediaService.audioEnvelope(url, duration: info.duration) { p in
                Task { @MainActor [weak self] in self?.progress = p }
            }
            guard mediaURL == url else { return }
            envelope = env
            if saved == nil {
                split()
            } else {
                let resumed = playback.currentTime > 0 ? " \(formatTime(playback.currentTime))부터 이어서 봅니다." : ""
                infoMessage = "저장된 문장 구분선 \(cuts.count)개를 불러왔습니다." + resumed + subtitleNote
            }

            if info.hasVideo { try await loadFrames(url, info: info) }
        }
    }

    private func loadFrames(_ url: URL, info: MediaInfo) async throws {
        let count = min(400, max(40, Int(info.duration / 3)))
        frames = (0..<count).map {
            TimedFrame(time: MediaService.timelineFrameTime($0, count: count, duration: info.duration))
        }
        busy = "타임라인 생성 중"
        progress = 0
        var done = 0
        try await MediaService.timelineFrames(url, duration: info.duration, count: count,
                                              height: Self.timelineFrameHeight) { [weak self] i, image in
            guard let self, self.mediaURL == url, i < self.frames.count else { return }
            self.frames[i].image = image
            done += 1
            self.progress = Double(done) / Double(count)
        }
    }

    // MARK: Sentence split

    /// Splits into sentences with the current settings. Asks first when boundaries were edited by hand.
    func resplit() {
        guard envelope != nil else { return }
        if edited {
            let alert = NSAlert()
            alert.messageText = "손으로 고친 구분선이 있습니다"
            alert.informativeText = "다시 분리하면 지금 구분선을 모두 새로 만듭니다. 계속할까요?"
            alert.addButton(withTitle: "다시 분리")
            alert.addButton(withTitle: "취소")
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
        // Keep X marks: a new sentence is marked if its middle lies in a marked old one.
        let oldBounds = [0.0] + cuts + [duration], oldSkipped = skipped
        let newBounds = [0.0] + new + [duration]
        let marks = zip(newBounds, newBounds.dropFirst()).map { a, b -> Bool in
            let mid = (a + b) / 2
            let i = (oldBounds.dropFirst().firstIndex(where: { mid < $0 }) ?? oldBounds.count - 1) - 1
            return oldSkipped.indices.contains(i) && oldSkipped[i]
        }
        cuts = new
        skipped = marks
        selectedCut = nil
        edited = false
        scheduleSave()
        infoMessage = "문장 \(sentenceCount)개로 나눴습니다. 구분선은 드래그·키보드로 고칠 수 있습니다." + subtitleNote
    }

    private var subtitleNote: String {
        subtitles.map { " 자막 \($0.cues.count)개를 불러왔습니다 (V: 보기/숨기기)." } ?? ""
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
        var new = cuts
        new.append(time)
        new.sort()
        cuts = new
        markEdited()
        let index = cuts.firstIndex(of: time)
        selectedCut = index
        return index
    }

    /// Moves a cut, clamped between its neighbours so indices stay stable.
    func moveCut(_ index: Int, to time: Double) {
        guard cuts.indices.contains(index) else { return }
        let lower = (index > 0 ? cuts[index - 1] : 0) + Self.minGap
        let upper = (index < cuts.count - 1 ? cuts[index + 1] : duration) - Self.minGap
        guard lower <= upper else { return }
        cuts[index] = min(max(time, lower), upper)
        markEdited()
    }

    func removeCut(_ index: Int) {
        guard cuts.indices.contains(index) else { return }
        // The merged sentence stays marked only if both halves were.
        skipped[index] = skipped[index] && skipped[index + 1]
        skipped.remove(at: index + 1)
        cuts.remove(at: index)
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
                infoMessage = dir > 0 ? "뒤에 재생할 문장이 없습니다 (X 표시 문장은 건너뜁니다)."
                                      : "앞에 재생할 문장이 없습니다 (X 표시 문장은 건너뜁니다)."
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
        guard !restoring, mediaURL != nil else { return }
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

    private func saveNow() {
        saveTask = nil
        guard let url = mediaURL, envelope != nil || !cuts.isEmpty else { return }
        let sidecar = Sidecar(cuts: cuts, params: params, repeatMode: repeatMode, edited: edited,
                              position: playback.currentTime, skipped: skipped)
        do {
            try SidecarStore.save(sidecar, for: url)
        } catch {
            infoMessage = "구분선을 저장하지 못했습니다: \(error.localizedDescription)"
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
