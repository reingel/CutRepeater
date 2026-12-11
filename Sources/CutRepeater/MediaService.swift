import AppKit
import Foundation

struct MediaInfo: Sendable {
    var duration: Double
    /// False for audio files (an mp3's embedded cover art does not count as video).
    var hasVideo: Bool
    var fps: Double
    var width: Int
    var height: Int

    var aspect: Double { height > 0 ? Double(width) / Double(height) : 16.0 / 9.0 }
    var frameDuration: Double { fps > 0 ? 1.0 / fps : 1.0 / 30.0 }
}

/// Loudness of the audio track in fixed hops: RMS level (dB) for silence detection and the peak
/// amplitude, plus the 8 kHz samples themselves (16-bit) for drawing the waveform when zoomed in.
/// A class so views can compare it by identity.
final class Envelope: Sendable {
    static let sampleRate = 8000
    static let hopSamples = 80          // 10 ms
    static var hop: Double { Double(hopSamples) / Double(sampleRate) }

    let db: [Float]
    let peak: [Float]
    let maxPeak: Float
    let noiseFloor: Float
    /// Mono samples at `sampleRate`, scaled to Int16 (about 1 MB per minute).
    let samples: [Int16]

    /// Lowest and highest sample of each block, at several block sizes, so a waveform column
    /// covering many samples is drawn from a few blocks instead of every sample.
    struct Level: Sendable {
        let block: Int
        let lo: [Int16]
        let hi: [Int16]
    }
    /// Coarsest last.
    let levels: [Level]
    static let blockSizes = [16, 128, 1024]

    init(db: [Float], peak: [Float], samples: [Int16]) {
        self.db = db
        self.peak = peak
        self.samples = samples
        maxPeak = max(peak.max() ?? 0, 0.0001)
        // Level of the quiet parts of the recording: the 10th percentile of the hop levels.
        // Computed once here; the timeline asks for it for every row it draws.
        let sorted = db.sorted()
        noiseFloor = sorted.isEmpty ? -90 : max(-90, sorted[sorted.count / 10])
        var levels: [Level] = []
        var lo = samples, hi = samples, size = 1
        for block in Self.blockSizes {
            let factor = block / size
            let n = (lo.count + factor - 1) / factor
            var nlo = [Int16](repeating: 0, count: n), nhi = [Int16](repeating: 0, count: n)
            lo.withUnsafeBufferPointer { l in
                hi.withUnsafeBufferPointer { h in
                    for j in 0..<n {
                        let a = j * factor, b = min(a + factor, l.count)
                        var mn = l[a], mx = h[a]
                        for i in (a + 1)..<max(a + 1, b) {
                            mn = min(mn, l[i]); mx = max(mx, h[i])
                        }
                        nlo[j] = mn; nhi[j] = mx
                    }
                }
            }
            levels.append(Level(block: block, lo: nlo, hi: nhi))
            lo = nlo; hi = nhi; size = block
        }
        self.levels = levels
    }

    /// Lowest and highest sample in `a..<b` (sample indices within `samples`). Uses whole blocks
    /// of the coarsest level that fits and finer data for the ragged ends, so it reads only a
    /// few dozen values whatever the range. An empty range gives (Int16.max, Int16.min).
    func range(_ a: Int, _ b: Int) -> (lo: Int16, hi: Int16) {
        guard a < b else { return (Int16.max, Int16.min) }
        for level in levels.reversed() {
            let bs = level.block
            let first = (a + bs - 1) / bs, last = b / bs  // whole blocks: first..<last
            guard first < last else { continue }
            let head = range(a, first * bs), tail = range(last * bs, b)
            var mn = min(head.lo, tail.lo), mx = max(head.hi, tail.hi)
            level.lo.withUnsafeBufferPointer { l in
                level.hi.withUnsafeBufferPointer { h in
                    for j in first..<last { mn = min(mn, l[j]); mx = max(mx, h[j]) }
                }
            }
            return (mn, mx)
        }
        var mn = Int16.max, mx = Int16.min
        samples.withUnsafeBufferPointer { s in
            for i in a..<b { mn = min(mn, s[i]); mx = max(mx, s[i]) }
        }
        return (mn, mx)
    }

    var count: Int { db.count }
    var hop: Double { Self.hop }
}

/// Turns the raw float stream from ffmpeg into an Envelope, hop by hop.
private final class EnvelopeBuilder: @unchecked Sendable {
    private let lock = NSLock()
    private var carry = Data()
    private var sumSq: Float = 0
    private var peak: Float = 0
    private var n = 0
    private var samples = 0
    private var db: [Float] = []
    private var peaks: [Float] = []
    private var pcm: [Int16] = []

    private var lastReport = 0.0

    /// Returns the number of seconds decoded so far, at most once per `reportEvery` seconds of audio.
    func feed(_ chunk: Data, reportEvery: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        var bytes = carry
        bytes.append(chunk)
        let count = bytes.count / 4
        bytes.withUnsafeBytes { raw in
            for i in 0..<count {
                let v = raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
                sumSq += v * v
                peak = max(peak, abs(v))
                pcm.append(Int16(max(-1, min(1, v)) * 32767))
                n += 1
                if n == Envelope.hopSamples { flush() }
            }
        }
        carry = Data(bytes.suffix(bytes.count - count * 4))
        samples += count
        let t = Double(samples) / Double(Envelope.sampleRate)
        guard t - lastReport >= reportEvery else { return nil }
        lastReport = t
        return t
    }

    private func flush() {
        db.append(10 * log10(sumSq / Float(max(n, 1)) + 1e-12))
        peaks.append(peak)
        sumSq = 0; peak = 0; n = 0
    }

    func finish() -> Envelope {
        lock.lock(); defer { lock.unlock() }
        if n > 0 { flush() }
        return Envelope(db: db, peak: peaks, samples: pcm)
    }
}

enum MediaService {
    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aac"]
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov"]
    static var supportedExtensions: Set<String> { audioExtensions.union(videoExtensions) }

    // MARK: Probe

    static func probe(_ url: URL) async throws -> MediaInfo {
        let result = try await FFmpeg.run("ffprobe", [
            "-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path,
        ])
        guard let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw FFmpegError.failed(tool: "ffprobe", status: 0, message: tr("출력을 해석할 수 없습니다.", "Couldn't read the output."))
        }
        let format = json["format"] as? [String: Any] ?? [:]
        let streams = json["streams"] as? [[String: Any]] ?? []
        guard streams.contains(where: { $0["codec_type"] as? String == "audio" }) else {
            throw FFmpegError.failed(tool: "ffprobe", status: 0, message: tr("오디오 스트림이 없습니다.", "No audio stream."))
        }
        func num(_ any: Any?) -> Double? {
            if let s = any as? String { return Double(s) }
            return (any as? NSNumber)?.doubleValue
        }
        func rate(_ any: Any?) -> Double? {
            guard let s = any as? String else { return nil }
            let parts = s.split(separator: "/").compactMap { Double($0) }
            guard parts.count == 2, parts[1] != 0, parts[0] > 0 else { return nil }
            return parts[0] / parts[1]
        }
        let video = streams.first { s in
            let attached = (s["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1
            return s["codec_type"] as? String == "video" && !attached
        }
        var fps = rate(video?["avg_frame_rate"]) ?? rate(video?["r_frame_rate"]) ?? 30
        if fps > 120 { fps = rate(video?["r_frame_rate"]) ?? 30 }
        return MediaInfo(
            duration: num(format["duration"]) ?? 0,
            hasVideo: video != nil,
            fps: fps,
            width: video?["width"] as? Int ?? 0,
            height: video?["height"] as? Int ?? 0
        )
    }

    // MARK: Audio

    /// Decodes the first audio track to 8 kHz mono and measures it in 10 ms hops.
    static func audioEnvelope(_ url: URL, duration: Double,
                              onProgress: @escaping @Sendable (Double) -> Void) async throws -> Envelope {
        try await audioEnvelope(input: url.path, headers: [:], duration: duration, onProgress: onProgress)
    }

    /// `input` is a file path or a stream URL (read through a pipe, nothing written to disk);
    /// `headers` are sent with HTTP requests.
    static func audioEnvelope(input: String, headers: [String: String], duration: Double,
                              onProgress: @escaping @Sendable (Double) -> Void) async throws -> Envelope {
        let builder = EnvelopeBuilder()
        let args = ["-hide_banner", "-nostats", "-v", "error"] + httpInputArgs(headers) +
                   ["-i", input, "-map", "0:a:0", "-vn",
                    "-ac", "1", "-ar", "\(Envelope.sampleRate)", "-f", "f32le", "pipe:1"]
        _ = try await FFmpeg.run("ffmpeg", args, onStdoutData: { chunk in
            if let t = builder.feed(chunk, reportEvery: duration / 100), duration > 0 {
                onProgress(min(1, t / duration))
            }
        })
        return builder.finish()
    }

    /// ffmpeg input options for an HTTP stream: User-Agent and other headers, bounded range
    /// requests, and reconnecting when the connection drops.
    static func httpInputArgs(_ headers: [String: String]) -> [String] {
        guard !headers.isEmpty else { return [] }
        var args: [String] = []
        if let ua = headers["User-Agent"] { args += ["-user_agent", ua] }
        let other = headers.filter { $0.key != "User-Agent" }
            .map { "\($0.key): \($0.value)\r\n" }.sorted().joined()
        if !other.isEmpty { args += ["-headers", other] }
        // googlevideo throttles open-ended requests to about playback speed; bounded ranges come
        // at full speed (yt-dlp does the same with its 10 MB chunks).
        args += ["-request_size", "4194304", "-multiple_requests", "1",
                 "-reconnect", "1", "-reconnect_delay_max", "5"]
        return args
    }

    // MARK: Still images (video only)

    static func frame(_ url: URL, at time: Double, height: Int? = nil) async throws -> NSImage? {
        var args = ["-hide_banner", "-v", "error"]
        if time > 0 { args += ["-ss", String(format: "%.3f", time)] }
        args += ["-i", url.path, "-frames:v", "1", "-an"]
        if let height { args += ["-vf", "scale=-2:\(height)"] }
        args += ["-f", "image2pipe", "-vcodec", height == nil ? "png" : "mjpeg", "-q:v", "3", "-"]
        let result = try await FFmpeg.run("ffmpeg", args)
        return result.stdout.isEmpty ? nil : NSImage(data: result.stdout)
    }

    static func timelineFrameTime(_ i: Int, count: Int, duration: Double) -> Double {
        max(0, min(duration - 0.05, (Double(i) + 0.5) * duration / Double(count)))
    }

    /// Extracts `count` evenly spaced timeline frames, several at a time, reporting each as it arrives.
    static func timelineFrames(_ url: URL, duration: Double, count: Int, height: Int,
                               onFrame: @escaping @MainActor (Int, NSImage) -> Void) async throws {
        let parallel = 4
        try await withThrowingTaskGroup(of: (Int, NSImage?).self) { group in
            var next = 0
            func addNext() {
                let i = next
                next += 1
                let t = timelineFrameTime(i, count: count, duration: duration)
                group.addTask { (i, try? await frame(url, at: t, height: height)) }
            }
            while next < min(parallel, count) { addNext() }
            while let (i, image) = try await group.next() {
                if let image { await onFrame(i, image) }
                if next < count { addNext() }
            }
        }
    }
}
