import AVFoundation
import YouTubeKit

/// Turns a YouTube video ID into something AVPlayer plays, on the phone itself (YouTubeKit, local extraction).
/// Stream URLs expire, so they are never stored: `PhonePlayer` asks again when playback fails.
@MainActor
enum YouTubeResolver {
    enum Failure: LocalizedError {
        case noStream
        var errorDescription: String? {
            tr("YouTube 주소를 얻지 못했습니다(라이브러리 업데이트가 필요할 수 있습니다).",
               "Couldn't get the YouTube stream (the library may need an update).")
        }
    }

    /// The natively playable stream with sound and picture; failing that, separate H.264 video and AAC audio
    /// put together in a composition; failing that, audio only.
    static func playerItem(videoID: String) async throws -> (item: AVPlayerItem, duration: Double?) {
        let streams = try await YouTube(videoID: videoID).streams
        let playable = streams.filter(\.isNativelyPlayable)
        let muxed = playable.filterVideoAndAudio().highestResolutionStream()
        let video = playable.filterVideoOnly().filter { $0.fileExtension == .mp4 && ($0.videoResolution ?? 0) <= 1080 }
            .highestResolutionStream()
        let audio = playable.filterAudioOnly().filter { $0.fileExtension == .m4a }.highestAudioBitrateStream()

        // Preroll ads: YouTube answers 403 until the stream becomes available (a few seconds).
        for stream in [muxed, video, audio].compactMap({ $0 }) { try? await stream.waitUntilAvailable() }

        // The muxed stream (360p) first: separate video and audio put together load slowly and, for long
        // videos, not at all. Sharp enough for study.
        if muxed == nil, let video, let audio {
            // Reading the two remote tracks can hang (long videos); then the muxed stream it is.
            do {
                return try await withTimeout(8) { try await composition(video: video.url, audio: audio.url) }
            } catch {}
        }
        if let muxed {
            let asset = AVURLAsset(url: muxed.url)
            return (AVPlayerItem(asset: asset), try? await asset.load(.duration).seconds)
        }
        if let audio {
            let asset = AVURLAsset(url: audio.url)
            return (AVPlayerItem(asset: asset), try? await asset.load(.duration).seconds)
        }
        throw Failure.noStream
    }

    private static func composition(video: URL, audio: URL) async throws -> (AVPlayerItem, Double?) {
        let videoAsset = AVURLAsset(url: video), audioAsset = AVURLAsset(url: audio)
        guard let vt = try await videoAsset.loadTracks(withMediaType: .video).first,
              let at = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw Failure.noStream }
        let duration = min(try await videoAsset.load(.duration), try await audioAsset.load(.duration))
        let range = CMTimeRange(start: .zero, duration: duration)
        let composition = AVMutableComposition()
        try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)?
            .insertTimeRange(range, of: vt, at: .zero)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?
            .insertTimeRange(range, of: at, at: .zero)
        return (AVPlayerItem(asset: composition), duration.seconds)
    }

    struct Timeout: Error {}

    /// The result of `operation`, or `Timeout` after `seconds` (the operation is left to finish on its own,
    /// since AVFoundation loads do not stop when cancelled).
    private static func withTimeout<T>(_ seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            Task {
                do {
                    let value = try await operation()
                    once.run { continuation.resume(returning: value) }
                } catch {
                    once.run { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.run { continuation.resume(throwing: Timeout()) }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            body()
        }
    }
}
