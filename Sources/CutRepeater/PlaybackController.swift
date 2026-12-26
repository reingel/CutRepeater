import AVFoundation
import Observation

/// Owns the AVPlayer and exposes the playhead position.
///
/// In repeat mode, playback stops when it reaches the next sentence boundary and the playhead goes
/// back to the start of the sentence just played, ready to hear it again.
@Observable
@MainActor
final class PlaybackController {
    let player = AVPlayer()
    private(set) var isReady = false
    private(set) var isPlaying = false
    var currentTime: Double = 0 { didSet { updateSegment() } }
    /// Index of the sentence under the playhead; changes only when the playhead crosses a boundary.
    private(set) var currentSegment = 0
    var duration: Double = 0
    /// True for a moment after the playhead is moved by the user (seek or step), to show its time.
    private(set) var isMoving = false

    /// Repeat mode: stop at the next boundary and return to the sentence start.
    var repeatMode = false { didSet { armStop() } }
    /// Sentence boundaries (sorted), kept in step by the model.
    var cuts: [Double] = [] {
        didSet {
            guard cuts != oldValue else { return }
            updateSegment()
            armStop()
        }
    }

    /// Called when the playhead comes to rest (pause, seek landed, end) and every few seconds
    /// while playing, so the position can be remembered.
    @ObservationIgnored var onPositionChange: (() -> Void)?
    /// Continuous mode played to the end of the file (the playlist moves on).
    @ObservationIgnored var onReachEnd: (() -> Void)?
    /// Called whenever playback starts.
    @ObservationIgnored var onPlay: (() -> Void)?
    @ObservationIgnored private var lastReported = 0.0

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var boundaryObserver: Any?
    /// The boundary repeat mode will stop at, while playing.
    @ObservationIgnored private var stopAt: Double?
    /// When the player is paused for `stopAt`: the output device's latency before it
    /// (`AudioOutput`), since what is already sent still plays after the pause.
    @ObservationIgnored private var stopFireAt: Double?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var movingTask: Task<Void, Never>?

    private func updateSegment() {
        // A seek to a boundary can land a hair before it (the player rounds the time), so a
        // playhead within `slack` before a boundary is already in the next sentence; otherwise
        // starting a sentence flashes the previous one (its subtitle) first.
        let slack = 0.005
        // Repeat mode stops a few ms after the boundary it is about to stop at: stay in this
        // sentence until then, or the next one flashes before going back.
        var t = currentTime
        if let stopAt, isPlaying { t = min(t, stopAt - 2 * slack) }
        let s = cuts.firstIndex(where: { t < $0 - slack }) ?? cuts.count
        if s != currentSegment {
            if Self.debug {  // dev
                print(String(format: "segment %d → %d at %.4f (player %.4f)", currentSegment, s, currentTime,
                             player.currentTime().seconds))
                fflush(stdout)
            }
            currentSegment = s
        }
    }
    private static let debug = ProcessInfo.processInfo.environment["CUTREPEATER_DEBUG"] != nil

    private func markMoving() {
        isMoving = true
        movingTask?.cancel()
        movingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.isMoving = false
        }
    }

    init() {
        player.actionAtItemEnd = .pause
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isReady, !self.isSeeking, self.pendingSeek == nil else { return }
                if self.player.rate != 0 { self.currentTime = time.seconds }
                self.isPlaying = self.player.rate != 0
                // Backstop in case the boundary observer did not fire.
                if let fire = self.stopFireAt, self.isPlaying, time.seconds >= fire + 0.05 { self.reachedStop() }
                if self.isPlaying, abs(time.seconds - self.lastReported) >= 5 { self.reportPosition() }
            }
        }
    }

    /// Called when the current item fails (e.g. an expired YouTube stream URL answers 403).
    @ObservationIgnored var onFailure: ((String) -> Void)?
    @ObservationIgnored private var failObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?

    func load(_ url: URL) {
        load(item: AVPlayerItem(url: url))
    }

    /// Plays `item` (a local file, an HLS stream or a composition of remote streams) from `currentTime`.
    func load(item: AVPlayerItem) {
        player.replaceCurrentItem(with: item)
        observeFailure(of: item)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                self.stopAt = nil
                if self.repeatMode {
                    self.seek(to: self.cuts.last ?? 0)  // the last sentence, ready to replay
                } else {
                    self.currentTime = self.duration
                }
                self.reportPosition()
                if !self.repeatMode { self.onReachEnd?() }
            }
        }
        isReady = true
        seek(to: currentTime)
    }

    private func observeFailure(of item: AVPlayerItem) {
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated { self?.failed(error?.localizedDescription ?? tr("재생 실패", "Playback failed")) }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? tr("재생 실패", "Playback failed")
            Task { @MainActor in self?.failed(message) }
        }
    }

    private func failed(_ message: String) {
        guard isReady else { return }
        player.pause()
        isPlaying = false
        clearBoundary()
        onFailure?(message)
    }

    func unload() {
        statusObservation = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearBoundary()
        isReady = false
        isPlaying = false
        currentTime = 0
        duration = 0
        pendingSeek = nil
    }

    func togglePlay() {
        guard isReady else { return }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard isReady else { return }
        if currentTime >= duration - 0.05 { seek(to: 0) }
        player.play()
        isPlaying = true
        armStop()
        onPlay?()
    }

    func pause() {
        player.pause()
        isPlaying = false
        currentTime = player.currentTime().seconds.isFinite ? player.currentTime().seconds : currentTime
        armStop()
        reportPosition()
    }

    /// Exact (zero-tolerance) seek. Rapid calls while scrubbing are coalesced so only the latest target is chased.
    func seek(to time: Double) {
        let t = min(max(0, time), max(0, duration))
        clearBoundary()  // re-armed from the new position once the seek lands; first, so the sentence follows `t` at once
        currentTime = t
        markMoving()
        guard isReady else { return }
        if isSeeking {
            pendingSeek = t
            return
        }
        isSeeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 90_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next)
                } else {
                    self.armStop()
                    self.reportPosition()
                }
            }
        }
    }

    /// Moves the playhead by a time offset; playback (if running) continues from there.
    func jump(by seconds: Double) {
        let now = isPlaying ? player.currentTime().seconds : currentTime
        seek(to: (now.isFinite ? now : currentTime) + seconds)
    }

    /// Moves the playhead by `step` seconds; for video, paused, AVPlayer steps by decoded frames.
    func step(_ count: Int, by step: Double, frames: Bool) {
        guard frames, !isPlaying, isReady, let item = player.currentItem, !isSeeking,
              count > 0 ? item.canStepForward : item.canStepBackward else {
            jump(by: Double(count) * step)
            return
        }
        markMoving()
        item.step(byCount: count)
        let t = player.currentTime().seconds
        // step(byCount:) updates currentTime asynchronously; estimate now, refine shortly after.
        currentTime = min(max(0, t + Double(count) * step), duration)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self, !self.isPlaying, !self.isSeeking else { return }
            let actual = self.player.currentTime().seconds
            if actual.isFinite { self.currentTime = actual }
        }
    }

    // MARK: Repeat mode

    /// Sets up the stop at the first boundary after the playhead (only while playing in repeat mode).
    private func armStop() {
        clearBoundary()
        guard repeatMode, isPlaying, !isSeeking, pendingSeek == nil else { return }
        let now = player.currentTime().seconds.isFinite ? player.currentTime().seconds : currentTime
        // A boundary just behind or at the playhead is the start of this sentence, not its end.
        guard let next = cuts.first(where: { $0 > now + 0.02 }) else { return }  // last one ends at the file end
        stopAt = next
        // Pause early by the output latency (Bluetooth ~170 ms), but not before the playhead.
        let fire = max(next - AudioOutput.latency(), now + 0.02)
        stopFireAt = fire
        boundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: CMTime(seconds: fire, preferredTimescale: 90_000))], queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.reachedStop() }
        }
    }

    private func clearBoundary() {
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        stopAt = nil
        stopFireAt = nil
    }

    private func reportPosition() {
        lastReported = currentTime
        onPositionChange?()
    }

    private func reachedStop() {
        guard repeatMode, isPlaying, let stop = stopAt else { return }
        let start = cuts.last(where: { $0 < stop - 0.001 }) ?? 0
        if ProcessInfo.processInfo.environment["CUTREPEATER_DEBUG"] != nil {  // dev
            print(String(format: "repeat stop: boundary %.3f, paused at %.3f (lead %.3f), back to %.3f",
                         stop, player.currentTime().seconds, stop - (stopFireAt ?? stop), start))
            fflush(stdout)
        }
        player.pause()
        isPlaying = false
        seek(to: start)
    }
}
