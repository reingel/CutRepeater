import AppKit
import AVFoundation
import Foundation

/// A YouTube video resolved by yt-dlp: stream URLs (valid for a few hours, bound to this IP),
/// storyboard thumbnails and the subtitle languages on offer. Nothing is downloaded except the
/// subtitles and the storyboard images.
struct YouTubeVideo: Sendable {
    struct Storyboard: Sendable {
        var width: Int
        var height: Int
        var rows: Int
        var columns: Int
        var fps: Double
        var fragments: [(url: URL, duration: Double)]
    }

    var id: String
    var title: String
    var duration: Double
    /// The spoken language as YouTube reports it (e.g. "en"), if known.
    var language: String?
    var headers: [String: String]
    /// HLS master playlist (video variants + audio group): AVPlayer plays it natively.
    var hlsURL: URL?
    /// Separate progressive streams (H.264 video, AAC audio): the fallback for playback,
    /// and the audio is what the waveform and Whisper read.
    var videoURL: URL?
    var audioURL: URL?
    /// 360p stream with both video and audio (format 18), if offered.
    var muxedURL: URL?
    var width: Int
    var height: Int
    var fps: Double
    var storyboard: Storyboard?
    var manualSubtitles: [String]
    var autoSubtitles: [String]

    var info: MediaInfo {
        MediaInfo(duration: duration, hasVideo: true, fps: fps > 0 ? fps : 30, width: width, height: height)
    }

    /// The stream the waveform and Whisper read: AAC audio only, or the 360p muxed file.
    var analysisAudioURL: URL? { audioURL ?? muxedURL }
}

enum YouTubeError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message): message
        }
    }
}

enum YouTubeService {
    // MARK: Resolve

    static func resolve(_ id: String) async throws -> YouTubeVideo {
        let result: ProcessResult
        do {
            result = try await FFmpeg.run("yt-dlp", ["-J", "--no-playlist", "--no-warnings",
                                                     MediaSource.watchURL(id).absoluteString])
        } catch FFmpegError.failed(_, _, let message) {
            throw YouTubeError.unavailable(tr("YouTube 영상 정보를 가져오지 못했습니다.\n\(message)\n\n", "Couldn't get the YouTube video info.\n\(message)\n\n")
                                           + tr("yt-dlp가 오래되었다면 터미널에서 'yt-dlp -U'(또는 'brew upgrade yt-dlp')로 업데이트하세요.", "If yt-dlp is out of date, update it in Terminal with 'yt-dlp -U' (or 'brew upgrade yt-dlp')."))
        }
        guard let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw YouTubeError.unavailable(tr("yt-dlp 출력을 해석할 수 없습니다.", "Couldn't read the yt-dlp output."))
        }
        return try parse(json, id: id)
    }

    static func parse(_ json: [String: Any], id: String) throws -> YouTubeVideo {
        func num(_ any: Any?) -> Double? { (any as? NSNumber)?.doubleValue }
        func url(_ any: Any?) -> URL? { (any as? String).flatMap(URL.init(string:)) }

        if json["is_live"] as? Bool == true {
            throw YouTubeError.unavailable(tr("라이브 방송은 열 수 없습니다.", "Live streams can't be opened."))
        }
        let formats = json["formats"] as? [[String: Any]] ?? []
        let duration = num(json["duration"]) ?? 0
        guard duration > 0 else { throw YouTubeError.unavailable(tr("재생 길이를 알 수 없습니다.", "Unknown duration.")) }

        var headers = json["http_headers"] as? [String: String] ?? [:]
        if headers.isEmpty, let h = formats.last?["http_headers"] as? [String: String] { headers = h }
        headers = headers.filter { ["User-Agent", "Accept-Language", "Referer", "Origin"].contains($0.key) }

        func isHTTPS(_ f: [String: Any]) -> Bool { f["protocol"] as? String == "https" }
        func vcodec(_ f: [String: Any]) -> String { f["vcodec"] as? String ?? "none" }
        func acodec(_ f: [String: Any]) -> String { f["acodec"] as? String ?? "none" }
        func height(_ f: [String: Any]) -> Int { (f["height"] as? Int) ?? 0 }

        // Best H.264 up to 720p (enough for studying, light on the network).
        let video = formats
            .filter { isHTTPS($0) && vcodec($0).hasPrefix("avc1") && acodec($0) == "none" && height($0) <= 720 }
            .max { (height($0), num($0["tbr"]) ?? 0) < (height($1), num($1["tbr"]) ?? 0) }
        let audio = formats
            .filter { isHTTPS($0) && acodec($0).hasPrefix("mp4a") && vcodec($0) == "none" }
            .max { (num($0["abr"]) ?? 0) < (num($1["abr"]) ?? 0) }
        let muxed = formats.first { $0["format_id"] as? String == "18" && isHTTPS($0) }
        let hls = formats.first { ($0["protocol"] as? String)?.hasPrefix("m3u8") == true && $0["manifest_url"] != nil }

        let storyboard = formats
            .filter { ($0["format_id"] as? String)?.hasPrefix("sb") == true }
            .compactMap { f -> YouTubeVideo.Storyboard? in
                guard let w = f["width"] as? Int, let h = f["height"] as? Int,
                      let rows = f["rows"] as? Int, let cols = f["columns"] as? Int,
                      let fps = num(f["fps"]), fps > 0,
                      let frags = f["fragments"] as? [[String: Any]], !frags.isEmpty else { return nil }
                let list = frags.compactMap { fr -> (URL, Double)? in
                    guard let u = url(fr["url"]), let d = num(fr["duration"]) else { return nil }
                    return (u, d)
                }
                return .init(width: w, height: h, rows: rows, columns: cols, fps: fps,
                             fragments: list.map { (url: $0.0, duration: $0.1) })
            }
            // The smallest one still at least as tall as the timeline thumbnails, else the largest.
            .sorted { $0.height < $1.height }
            .reduce(nil as YouTubeVideo.Storyboard?) { best, sb in
                if let best, best.height >= ProjectModel.timelineFrameHeight { return best }
                return sb
            }

        let shown = video ?? muxed
        guard hls != nil || (video != nil && audio != nil) || muxed != nil else {
            throw YouTubeError.unavailable(tr("재생할 수 있는 스트림(H.264/AAC)을 찾지 못했습니다.", "No playable stream (H.264/AAC) found."))
        }
        return YouTubeVideo(
            id: id,
            title: json["title"] as? String ?? id,
            duration: duration,
            language: json["language"] as? String,
            headers: headers,
            hlsURL: url(hls?["manifest_url"]),
            videoURL: url(video?["url"]),
            audioURL: url(audio?["url"]),
            muxedURL: url(muxed?["url"]),
            width: shown.flatMap { $0["width"] as? Int } ?? 1280,
            height: shown.flatMap { $0["height"] as? Int } ?? 720,
            fps: shown.flatMap { num($0["fps"]) } ?? 30,
            storyboard: storyboard,
            manualSubtitles: Array((json["subtitles"] as? [String: Any] ?? [:]).keys).filter { $0 != "live_chat" },
            autoSubtitles: Array((json["automatic_captions"] as? [String: Any] ?? [:]).keys)
        )
    }

    // MARK: Playback

    /// The HLS playlist (adaptive, AVPlayer's own streaming), or with `progressive` / no HLS the
    /// separate H.264 and AAC streams put together in a composition, or the 360p muxed stream.
    @MainActor
    static func playerItem(_ video: YouTubeVideo, progressive: Bool = false) async throws -> AVPlayerItem {
        let options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": video.headers]
        if !progressive, let hls = video.hlsURL {
            let asset = AVURLAsset(url: hls, options: options)
            let item = AVPlayerItem(asset: asset)
            // The playlist carries YouTube's subtitle tracks too; CutRepeater draws its own.
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                item.select(nil, in: group)
            }
            return item
        }
        if let v = video.videoURL, let a = video.audioURL {
            do {
                let videoAsset = AVURLAsset(url: v, options: options)
                let audioAsset = AVURLAsset(url: a, options: options)
                guard let vt = try await videoAsset.loadTracks(withMediaType: .video).first,
                      let at = try await audioAsset.loadTracks(withMediaType: .audio).first else {
                    throw YouTubeError.unavailable(tr("스트림 트랙을 읽지 못했습니다.", "Couldn't read the stream tracks."))
                }
                let duration = min(try await videoAsset.load(.duration), try await audioAsset.load(.duration))
                let range = CMTimeRange(start: .zero, duration: duration)
                let composition = AVMutableComposition()
                try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)?
                    .insertTimeRange(range, of: vt, at: .zero)
                try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?
                    .insertTimeRange(range, of: at, at: .zero)
                return AVPlayerItem(asset: composition)
            } catch {
                if video.muxedURL == nil { throw error }  // else fall through to the muxed stream
            }
        }
        if let m = video.muxedURL {
            return AVPlayerItem(asset: AVURLAsset(url: m, options: options))
        }
        if let hls = video.hlsURL {
            return AVPlayerItem(asset: AVURLAsset(url: hls, options: options))
        }
        throw YouTubeError.unavailable(tr("재생할 스트림이 없습니다.", "No stream to play."))
    }

    // MARK: Storyboard thumbnails

    /// Timeline thumbnails cut from YouTube's storyboard sprites (a few small JPEGs instead of
    /// decoding the video). Calls `onFrames` with each sprite's tiles as it arrives.
    static func storyboardFrames(_ video: YouTubeVideo,
                                 onFrames: @escaping @MainActor ([TimedFrame]) -> Void) async throws {
        guard let sb = video.storyboard else { return }
        let perSprite = sb.rows * sb.columns
        let interval = 1 / sb.fps
        var starts: [Double] = []
        var t = 0.0
        for fragment in sb.fragments {
            starts.append(t)
            t += fragment.duration
        }
        let headers = video.headers
        try await withThrowingTaskGroup(of: [TimedFrame].self) { group in
            var next = 0
            func addNext() {
                let i = next
                next += 1
                let fragment = sb.fragments[i], start = starts[i]
                group.addTask {
                    var request = URLRequest(url: fragment.url)
                    headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
                    guard let (data, _) = try? await URLSession.shared.data(for: request),
                          let sprite = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    else { return [] }
                    // Tiles are laid out row by row; the sprite may be scaled from the nominal size.
                    let tileW = Double(sprite.width) / Double(sb.columns)
                    let tileH = Double(sprite.height) / Double(sb.rows)
                    var frames: [TimedFrame] = []
                    for k in 0..<perSprite {
                        let time = start + (Double(k) + 0.5) * interval
                        guard time < start + fragment.duration + 0.01, time < video.duration else { break }
                        let rect = CGRect(x: Double(k % sb.columns) * tileW, y: Double(k / sb.columns) * tileH,
                                          width: tileW, height: tileH).integral
                        guard let tile = sprite.cropping(to: rect) else { continue }
                        frames.append(TimedFrame(time: time,
                                                 image: NSImage(cgImage: tile, size: NSSize(width: tileW, height: tileH))))
                    }
                    return frames
                }
            }
            while next < min(4, sb.fragments.count) { addNext() }
            while let frames = try await group.next() {
                if !frames.isEmpty { await onFrames(frames) }
                if next < sb.fragments.count { addNext() }
            }
        }
    }

    // MARK: Subtitles

    /// A subtitle track to fetch: manual subtitles in the spoken language, else YouTube's
    /// automatic captions of the original audio.
    struct CaptionChoice: Sendable {
        var key: String
        var isAuto: Bool
        /// Base language ("en"), for joining words and for Whisper.
        var language: String

        /// Stored in the sidecar: "youtube:en" or "auto:en".
        var sourceTag: String { (isAuto ? "auto:" : "youtube:") + language }
    }

    static func baseLanguage(_ code: String) -> String {
        String(code.split(separator: "-").first ?? Substring(code)).lowercased()
    }

    static func chooseCaptions(_ video: YouTubeVideo) -> CaptionChoice? {
        let origAuto = video.autoSubtitles.filter { $0.hasSuffix("-orig") }
        let spoken = video.language ?? origAuto.first.map { String($0.dropLast("-orig".count)) }
        if let spoken {
            let base = baseLanguage(spoken)
            if let key = video.manualSubtitles.first(where: { $0 == spoken })
                ?? video.manualSubtitles.sorted().first(where: { baseLanguage($0) == base }) {
                return CaptionChoice(key: key, isAuto: false, language: base)
            }
            if let key = [spoken + "-orig", spoken].first(where: video.autoSubtitles.contains)
                ?? origAuto.first(where: { baseLanguage($0) == base }) {
                return CaptionChoice(key: key, isAuto: true, language: base)
            }
        }
        if let key = origAuto.first {
            return CaptionChoice(key: key, isAuto: true, language: baseLanguage(key))
        }
        if video.manualSubtitles.count == 1, let key = video.manualSubtitles.first {
            return CaptionChoice(key: key, isAuto: false, language: baseLanguage(key))
        }
        return nil
    }

    /// Downloads the chosen track as json3 into the video's folder (kept as a cache) and returns its data.
    static func captionData(_ video: YouTubeVideo, _ choice: CaptionChoice) async throws -> Data {
        let dir = MediaSource.youtubeDir(video.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = choice.isAuto ? "auto" : "subs"
        let file = dir.appendingPathComponent("\(stem).\(choice.key).json3")
        if let data = try? Data(contentsOf: file), !data.isEmpty { return data }
        _ = try await FFmpeg.run("yt-dlp", [
            "--skip-download", "--no-playlist", "--no-warnings",
            choice.isAuto ? "--write-auto-subs" : "--write-subs",
            "--sub-format", "json3", "--sub-langs", choice.key,
            "-o", dir.appendingPathComponent(stem).path,
            MediaSource.watchURL(video.id).absoluteString,
        ])
        return try Data(contentsOf: file)
    }
}
