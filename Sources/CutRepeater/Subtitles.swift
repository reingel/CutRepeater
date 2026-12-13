import Foundation

struct SubtitleCue: Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// Subtitles from an .srt file next to the media, sorted by start time.
struct Subtitles: Sendable {
    let cues: [SubtitleCue]

    /// `lesson.srt` or `lesson.mp4.srt` next to `lesson.mp4`, if either exists.
    static func url(for media: URL) -> URL? {
        let dir = media.deletingLastPathComponent()
        let candidates = [
            dir.appendingPathComponent(media.deletingPathExtension().lastPathComponent + ".srt"),
            dir.appendingPathComponent(media.lastPathComponent + ".srt"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func load(for media: URL) -> Subtitles? {
        guard let url = url(for: media), let data = try? Data(contentsOf: url) else { return nil }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        let subtitles = parse(text)
        return subtitles.cues.isEmpty ? nil : subtitles
    }

    static func parse(_ source: String) -> Subtitles {
        let normalized = source
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIndex].components(separatedBy: "-->")
            guard parts.count == 2, let start = time(parts[0]), let end = time(parts[1]) else { continue }
            let text = lines[(timeIndex + 1)...]
                .map { $0.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression) }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: text)) }
        }
        return Subtitles(cues: cues.sorted { $0.start < $1.start })
    }

    /// "00:01:02,345" (or with a dot) → seconds.
    private static func time(_ s: String) -> Double? {
        let fields = s.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first.map(String.init)?
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: ":") ?? []
        guard fields.count == 3, let h = Double(fields[0]), let m = Double(fields[1]),
              let sec = Double(fields[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }

    /// The cues as timed words, each cue's time shared out by character count, so sentence
    /// subtitles can follow boundaries edited by hand (an .srt has no word timings). Text written
    /// without spaces (Japanese, Chinese) is split per character and joined back without spaces.
    func timedWords() -> (words: [TimedWord], separator: String) {
        let all = cues.map(\.text).joined()
        let cjk = all.unicodeScalars.filter {
            (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        }.count
        let noSpaces = cjk * 3 > all.count && all.filter(\.isWhitespace).count * 20 < all.count
        var words: [TimedWord] = []
        for cue in cues {
            let parts = noSpaces
                ? cue.text.filter { !$0.isWhitespace }.map(String.init)
                : cue.text.split(whereSeparator: \.isWhitespace).map(String.init)
            let total = Double(parts.reduce(0) { $0 + $1.count + 1 })
            var t = cue.start
            for p in parts {
                let d = (cue.end - cue.start) * Double(p.count + 1) / total
                words.append(TimedWord(start: t, end: t + d, text: p))
                t += d
            }
        }
        return (words, noSpaces ? "" : " ")
    }

    /// The cue showing at time `t`, if any.
    func cue(at t: Double) -> SubtitleCue? {
        // Last cue starting at or before t (binary search), then check it is still on.
        var lo = 0, hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return nil }
        let cue = cues[lo - 1]
        return t < cue.end ? cue : nil
    }

    /// The cue to show at `t`: the one on screen, or else one starting (preferred) or ending within
    /// `slack` seconds. Boundaries sit in the pause between cues, so a playhead parked on one (a
    /// sentence start after a repeat stop or a sentence jump) would otherwise show nothing.
    func displayCue(at t: Double, slack: Double = 1.0) -> SubtitleCue? {
        if let cue = cue(at: t) { return cue }
        var lo = 0, hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { lo = mid + 1 } else { hi = mid }
        }
        let before = lo > 0 ? cues[lo - 1] : nil      // ended before t
        let after = lo < cues.count ? cues[lo] : nil  // starts after t
        if let after, after.start - t <= slack { return after }
        if let before, t - before.end <= slack { return before }
        return nil
    }
}

/// The subtitle list's hidden text, as in LangRepeater: the first and last word stay, the words
/// between become one `_` per letter, keeping punctuation so the sentence shape still shows.
enum SubtitleMask {
    private static let visible: Set<Character> = [".", ",", ";", ":", "?", "!", "-", "'", "’",
                                                  "、", "。", "，", "？", "！"]

    static func masked(_ text: String, separator: String) -> String {
        if separator.isEmpty {
            // Written without spaces: keep the first and last character.
            let chars = Array(text)
            guard chars.count > 2 else { return text }
            return String(chars[0]) + String(chars[1..<(chars.count - 1)].map(mask)) + String(chars[chars.count - 1])
        }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 2 else { return words.joined(separator: " ") }
        let middle = words[1..<(words.count - 1)].map { String($0.map(mask)) }
        return ([words[0]] + middle + [words[words.count - 1]]).joined(separator: " ")
    }

    private static func mask(_ c: Character) -> Character {
        visible.contains(c) || c.isWhitespace ? c : "_"
    }
}
