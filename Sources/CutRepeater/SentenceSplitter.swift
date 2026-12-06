import Foundation

/// Settings for splitting speech into sentences at pauses. Stored in the sidecar file.
struct SplitParams: Codable, Equatable, Sendable {
    /// A hop counts as silent when its level is below the noise floor plus this many dB.
    var thresholdOffset: Double = 12
    /// Pauses at least this long become sentence boundaries.
    var minSilence: Double = 0.35
    /// Sentences shorter than this are merged into a neighbour.
    var minSentence: Double = 1.5
    /// Sentences longer than this are split again at their longest (shorter) pause.
    var maxSentence: Double = 12
    /// Also put boundaries between subtitle cues when an .srt file is present.
    var useSubtitles = true

    init(thresholdOffset: Double = 12, minSilence: Double = 0.35, minSentence: Double = 1.5,
         maxSentence: Double = 12, useSubtitles: Bool = true) {
        self.thresholdOffset = thresholdOffset
        self.minSilence = minSilence
        self.minSentence = minSentence
        self.maxSentence = maxSentence
        self.useSubtitles = useSubtitles
    }

    /// Missing keys (from older sidecar files) take the defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SplitParams()
        thresholdOffset = try c.decodeIfPresent(Double.self, forKey: .thresholdOffset) ?? d.thresholdOffset
        minSilence = try c.decodeIfPresent(Double.self, forKey: .minSilence) ?? d.minSilence
        minSentence = try c.decodeIfPresent(Double.self, forKey: .minSentence) ?? d.minSentence
        maxSentence = try c.decodeIfPresent(Double.self, forKey: .maxSentence) ?? d.maxSentence
        useSubtitles = try c.decodeIfPresent(Bool.self, forKey: .useSubtitles) ?? d.useSubtitles
    }
}

/// Finds sentence boundaries from pauses in the audio. Pure functions over an Envelope.
enum SentenceSplitter {
    /// Shortest pause considered at all (used when splitting overlong sentences).
    static let minPause = 0.12

    /// Level of the quiet parts of the recording: the 10th percentile of the hop levels.
    static func noiseFloor(_ env: Envelope) -> Float {
        guard env.count > 0 else { return -90 }
        let sorted = env.db.sorted()
        return max(-90, sorted[sorted.count / 10])
    }

    static func threshold(_ env: Envelope, _ params: SplitParams) -> Float {
        noiseFloor(env) + Float(params.thresholdOffset)
    }

    private struct Pause {
        var start: Double
        var end: Double
        var length: Double { end - start }
        var center: Double { (start + end) / 2 }
    }

    /// Runs of silent hops at least `minPause` long, excluding leading and trailing silence.
    private static func pauses(_ env: Envelope, threshold: Float) -> [Pause] {
        var result: [Pause] = []
        var runStart: Int?
        let minHops = Int((minPause / env.hop).rounded(.up))
        for i in 0...env.count {
            let silent = i < env.count && env.db[i] < threshold
            if silent {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                if i - s >= minHops, s > 0, i < env.count {
                    result.append(Pause(start: Double(s) * env.hop, end: Double(i) * env.hop))
                }
                runStart = nil
            }
        }
        return result
    }

    /// Uses subtitle cues as sentences: drops pause-based cuts inside a cue (unless the cue is
    /// longer than `maxSentence`) and adds a boundary between consecutive cues wherever there is
    /// none nearby. Added boundaries are moved onto the pause they fall in, since subtitle times
    /// are only approximate.
    static func addSubtitleBoundaries(_ cuts: [Double], subtitles: Subtitles, env: Envelope,
                                      params: SplitParams, duration: Double) -> [Double] {
        let threshold = threshold(env, params)
        let edge = 0.6
        var result = cuts.filter { t in
            guard let cue = subtitles.cue(at: t) else { return true }
            let inside = t - cue.start > edge && cue.end - t > edge
            return !(inside && cue.end - cue.start <= params.maxSentence)
        }
        for (a, b) in zip(subtitles.cues, subtitles.cues.dropFirst()) {
            let t = snapToPause((a.end + b.start) / 2, env: env, threshold: threshold)
            guard t > 0.3, t < duration - 0.3,
                  !result.contains(where: { abs($0 - t) < 0.6 }) else { continue }
            result.append(t)
        }
        return result.sorted()
    }

    /// The centre of the pause nearest `t` (within ±0.5 s); failing that, the quietest moment
    /// within ±0.25 s; failing that, `t` itself.
    static func snapToPause(_ t: Double, env: Envelope, threshold: Float) -> Double {
        guard env.count > 2 else { return t }
        let hop = env.hop
        let lo = max(0, Int((t - 0.5) / hop)), hi = min(env.count - 1, Int((t + 0.5) / hop))
        guard lo < hi else { return t }
        var best: Double?
        var runStart: Int?
        for i in lo...(hi + 1) {
            let silent = i <= hi && env.db[i] < threshold
            if silent {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                if i - s >= 3 {  // 30 ms or more
                    let center = Double(s + i) / 2 * hop
                    if best == nil || abs(center - t) < abs(best! - t) { best = center }
                }
                runStart = nil
            }
        }
        if let best { return best }
        // No pause: the quietest 30 ms close by.
        let nlo = max(1, Int((t - 0.25) / hop)), nhi = min(env.count - 2, Int((t + 0.25) / hop))
        guard nlo <= nhi else { return t }
        let quietest = (nlo...nhi).min { i, j in
            env.db[i - 1] + env.db[i] + env.db[i + 1] < env.db[j - 1] + env.db[j] + env.db[j + 1]
        }!
        return Double(quietest) * hop + hop / 2
    }

    /// Sentence boundaries (sorted cut times, exclusive of 0 and the end).
    static func split(_ env: Envelope, params: SplitParams, duration: Double) -> [Double] {
        guard env.count > 0, duration > 0 else { return [] }
        let all = pauses(env, threshold: threshold(env, params))
        // Boundaries with the length of the pause they sit in (used to decide which to drop).
        var cuts: [(time: Double, strength: Double)] = all
            .filter { $0.length >= params.minSilence }
            .map { ($0.center, $0.length) }

        // Merge sentences that are too short: drop the weaker boundary of the shortest one.
        while !cuts.isEmpty {
            let bounds = [0.0] + cuts.map(\.time) + [duration]
            let lengths = zip(bounds, bounds.dropFirst()).map { $1 - $0 }
            guard let s = lengths.indices.min(by: { lengths[$0] < lengths[$1] }),
                  lengths[s] < params.minSentence else { break }
            // Segment s lies between cut s-1 (left) and cut s (right).
            let left = s > 0 ? s - 1 : nil
            let right = s < cuts.count ? s : nil
            switch (left, right) {
            case let (l?, r?): cuts.remove(at: cuts[l].strength <= cuts[r].strength ? l : r)
            case let (l?, nil): cuts.remove(at: l)
            case let (nil, r?): cuts.remove(at: r)
            case (nil, nil): break
            }
        }

        // Split sentences that are too long at their longest pause.
        var times = cuts.map(\.time)
        var changed = true
        while changed {
            changed = false
            let bounds = [0.0] + times + [duration]
            for (a, b) in zip(bounds, bounds.dropFirst()) where b - a > params.maxSentence {
                let inside = all.filter {
                    $0.center - a >= params.minSentence && b - $0.center >= params.minSentence
                }
                if let best = inside.max(by: { $0.length < $1.length }) {
                    times.append(best.center)
                    changed = true
                }
            }
            if changed { times.sort() }
        }
        return times
    }
}
