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
