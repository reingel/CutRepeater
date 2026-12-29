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
        // YouTube's own HLS first: every quality, AVPlayer takes what fits the screen (small on the phone; the TV
        // picks its own over AirPlay, up to 1080p).
        if let url = await hlsURL(videoID: videoID) {
            let asset = AVURLAsset(url: url)
            if let duration = try? await withTimeout(10, { try await asset.load(.duration).seconds }), duration > 0 {
                #if DEBUG
                print("HLS stream for", videoID, duration)
                #endif
                return (AVPlayerItem(asset: asset), duration)
            }
        }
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

    /// The HLS master playlist, from the player API as the visionOS client (as yt-dlp does: no signature to
    /// work out). Only the video ID is sent, with an anonymous visitor ID from YouTube itself.
    static func hlsURL(videoID: String) async -> URL? {
        // YouTube now and then turns a visitor away: once more with a new one.
        for _ in 0..<2 {
            if let url = await hlsAttempt(videoID: videoID) { return url }
        }
        return nil
    }

    private static func hlsAttempt(videoID: String) async -> URL? {
        let agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        guard let visitor = await visitorData(agent: agent) else { return nil }
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue("101", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue("1.02", forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue(visitor, forHTTPHeaderField: "X-Goog-Visitor-Id")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        let client: [String: Any] = [
            "clientName": "VISIONOS", "clientVersion": "1.02", "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
            "userAgent": agent, "osName": "visionOS", "osVersion": "26.5.23O471", "hl": "en", "visitorData": visitor,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["videoId": videoID, "context": ["client": client]])
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streaming = json["streamingData"] as? [String: Any],
              let hls = streaming["hlsManifestUrl"] as? String else {
            #if DEBUG
            let status = (try? JSONSerialization.jsonObject(with: (try? await URLSession.shared.data(for: request))?.0 ?? Data())) as? [String: Any]
            print("no HLS for", videoID, (status?["playabilityStatus"] as? [String: Any])?["status"] ?? "?")
            #endif
            Self.visitor = nil  // perhaps stale: a new one next time
            return nil
        }
        return URL(string: hls)
    }

    private static var visitor: String?

    /// YouTube's anonymous visitor ID (`sw.js_data`), kept for the session.
    private static func visitorData(agent: String) async -> String? {
        if let visitor { return visitor }
        var request = URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data")!)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              var text = String(data: data, encoding: .utf8),
              let open = text.firstIndex(of: "[") else { return nil }
        text = String(text[open...])
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any],
              let a = json.first as? [Any], a.count > 2, let b = a[2] as? [Any], let c = b.first as? [Any],
              let d = c.first as? [Any], d.count > 13, let id = d[13] as? String else { return nil }
        visitor = id
        return id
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
