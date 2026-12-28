import Foundation
import NaturalLanguage

/// A word (or a few words) with when it is spoken.
struct TimedWord: Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    /// The word ends a caption line (manual subtitles): a good place to split a long sentence.
    var endsLine = false
}

/// Turns caption words into sentence-sized subtitles: YouTube's captions come as screen-sized
/// lines (manual) or word streams (automatic) that cut across sentences.
enum SentenceSegmenter {
    // MARK: Caption formats

    /// YouTube json3 captions → words. Automatic captions carry per-word offsets (`tOffsetMs`);
    /// manual ones give a whole line per event, whose time is shared out by character count.
    static func parseJSON3(_ data: Data) -> [TimedWord] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = json["events"] as? [[String: Any]] else { return [] }
        func ms(_ any: Any?) -> Double? { (any as? NSNumber).map { $0.doubleValue / 1000 } }

        var words: [TimedWord] = []
        for event in events {
            guard let segs = event["segs"] as? [[String: Any]], let start = ms(event["tStartMs"]) else { continue }
            let end = start + (ms(event["dDurationMs"]) ?? 0)
            // (start offset, text) per seg; a seg may hold several words.
            let pieces: [(Double?, String)] = segs.compactMap { seg in
                guard let text = seg["utf8"] as? String else { return nil }
                return (ms(seg["tOffsetMs"]), text)
            }
            // Automatic captions: per-word offsets and ASR confidence on each seg.
            let timed = pieces.dropFirst().contains { $0.0 != nil } || segs.contains { $0["acAsrConf"] != nil }
            var eventWords: [TimedWord] = []
            if timed {
                for (i, piece) in pieces.enumerated() {
                    let s = start + (piece.0 ?? 0)
                    let e = i + 1 < pieces.count ? start + (pieces[i + 1].0 ?? 0) : end
                    eventWords += spread(clean(piece.1), from: s, to: max(s, e))
                }
            } else {
                eventWords = spread(clean(pieces.map(\.1).joined()), from: start, to: end)
            }
            if !eventWords.isEmpty {
                eventWords[eventWords.count - 1].endsLine = !timed
                words += eventWords
            }
        }
        return finish(words)
    }

    /// Whisper output written by `WhisperService` (`{"words": [{"s":..,"e":..,"w":..}]}`).
    static func parseWhisper(_ data: Data) -> [TimedWord] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["words"] as? [[String: Any]] else { return [] }
        var words: [TimedWord] = []
        for w in list {
            guard let s = (w["s"] as? NSNumber)?.doubleValue, let e = (w["e"] as? NSNumber)?.doubleValue,
                  let raw = w["w"] as? String else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Whisper starts each new word with a space; a token without one that begins with
            // punctuation or a digit continues the previous word ("500" ",000", "2" ".5").
            if let last = words.last, !raw.hasPrefix(" "), let c = text.first, !c.isLetter {
                words[words.count - 1] = TimedWord(start: last.start, end: max(last.end, e), text: last.text + text)
            } else {
                words.append(TimedWord(start: s, end: max(s, e), text: text))
            }
        }
        return finish(words)
    }

    /// Removes music notes, sound tags ([Music], (applause)) and speaker marks (>>).
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|[♪♫]|>>|&gt;&gt;"#, with: " ",
                                  options: .regularExpression)
            .replacingOccurrences(of: "\u{200B}", with: "")
    }

    /// Splits `text` into words and shares out start..<end by character count.
    private static func spread(_ text: String, from start: Double, to end: Double) -> [TimedWord] {
        let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty else { return [] }
        let total = Double(parts.reduce(0) { $0 + $1.count + 1 })
        var t = start, words: [TimedWord] = []
        for p in parts {
            let d = (end - start) * Double(p.count + 1) / total
            words.append(TimedWord(start: t, end: t + d, text: p))
            t += d
        }
        return words
    }

    /// Sorts the words and ends each one no later than the next starts, and not long after it
    /// started (an automatic caption's last word otherwise lasts until the next line appears).
    private static func finish(_ input: [TimedWord]) -> [TimedWord] {
        var words = input.sorted { $0.start < $1.start }
        for i in words.indices {
            let cap = words[i].start + 0.25 + 0.09 * Double(words[i].text.count)
            var end = min(words[i].end, cap)
            if i + 1 < words.count { end = min(end, words[i + 1].start) }
            words[i].end = max(words[i].start, end)
        }
        return words
    }

    // MARK: Sentences

    private static let sentenceEnders: Set<Character> = [".", "?", "!", "…", "。", "？", "！", "؟"]
    private static let clauseEnders: Set<Character> = [",", ";", ":", "，", "、", "；", "：", "—"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "」", "』", "»"]
    private static let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "sr.", "jr.", "vs.", "etc.", "e.g.", "i.e.",
        "no.", "vol.", "fig.", "approx.", "inc.", "ltd.", "co.", "mt.", "a.m.", "p.m.",
    ]

    /// The last character that matters (closing quotes and brackets skipped).
    private static func lastMark(_ word: String) -> Character? {
        word.last(where: { !closers.contains($0) })
    }

    static func endsSentence(_ word: String) -> Bool {
        guard let c = lastMark(word), sentenceEnders.contains(c) else { return false }
        let lower = word.lowercased()
        if abbreviations.contains(lower) { return false }
        // Initials like "U.S." or "J." are not sentence ends.
        if lower.range(of: #"^([a-z]\.)+$"#, options: .regularExpression) != nil, c == "." { return false }
        return true
    }

    private static func endsClause(_ word: String) -> Bool {
        lastMark(word).map(clauseEnders.contains) ?? false
    }

    /// Captions this sparse in sentence punctuation (automatic captions of some languages) cannot
    /// be split into sentences locally with any confidence: Whisper does better.
    static func needsWhisper(_ words: [TimedWord]) -> Bool {
        guard words.count >= 50 else { return false }
        let ends = words.filter { endsSentence($0.text) }.count
        return ends * 40 < words.count
    }

    /// "en-US" → "en", "ja-orig" → "ja".
    static func baseLanguage(_ code: String) -> String {
        String(code.split(separator: "-").first ?? Substring(code)).lowercased()
    }

    /// Languages written without spaces between words.
    static func joinsWithoutSpaces(_ language: String?) -> Bool {
        guard let language else { return false }
        return ["ja", "zh", "th"].contains(baseLanguage(language))
    }

    // MARK: Languages without spaces

    /// How strongly the text before a gap reads as the end of a Japanese sentence.
    enum Ending: Int { case none, weak, strong }

    /// Endings that close a spoken Japanese sentence: polite forms and sentence-final particles
    /// (strong), and forms that end sentences in casual speech but also come mid-sentence (weak).
    private static let strongEndings = [
        "ます", "ました", "ません", "ましょう", "です", "でした", "でしょう", "でしょ", "ください", "だろう",
        "じゃない", "じゃん", "っけ", "かな", "かしら", "よね", "ね", "よ", "わ", "ぞ", "ぜ", "なあ",
    ]
    private static let weakEndings = ["の", "か", "な", "さ", "だ", "た", "て", "い", "る", "ん"]
    /// The tokenizer gives morphemes (失礼|し|まし|た, お|ばあ|ちゃん): no sentence starts with a
    /// particle, an auxiliary or a suffix, nor ends with an honorific prefix.
    private static let neverStarts: Set<String> = [
        "た", "だ", "て", "で", "ん", "っ", "う", "よう", "ます", "まし", "ませ", "ましょ", "です", "でし", "でしょ",
        "ない", "なかっ", "なく", "ず", "れ", "られ", "せ", "させ", "たい", "たら", "ば", "ちゃん", "さん", "くん",
        "君", "様", "たち", "達", "を", "が", "に", "は", "の", "と", "も", "へ", "や", "か", "から", "まで", "より",
        "ね", "よ", "わ", "ぞ", "ぜ", "さ", "な", "し", "けど", "けれど", "って", "ちゃ", "じゃ",
    ]
    private static let neverEnds: Set<String> = ["お", "ご", "御"]

    /// Per gap (after word i) in words written without spaces: whether it falls inside a word
    /// (Whisper and automatic captions cut words into arbitrary pieces), and, for Japanese, whether
    /// the text before it ends like a sentence.
    struct Hints {
        var insideWord: [Bool]
        var ending: [Ending]
    }

    static func hints(_ words: [TimedWord], language: String?) -> Hints? {
        guard joinsWithoutSpaces(language), let language else { return nil }
        let base = baseLanguage(language)
        let text = words.map(\.text).joined()
        // Word boundaries, as UTF-16 offsets.
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(NLLanguage(rawValue: base))
        var startsAt: [Int: String] = [:], endsAt: [Int: String] = [:]
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            startsAt[range.lowerBound.utf16Offset(in: text)] = String(text[range])
            endsAt[range.upperBound.utf16Offset(in: text)] = String(text[range])
            return true
        }
        var insideWord: [Bool] = [], ending: [Ending] = []
        var offset = 0, before = ""
        for (i, w) in words.enumerated() {
            offset += w.text.utf16.count
            before = String((before + w.text).suffix(6))
            let next = i + 1 < words.count ? words[i + 1].text.first : nil
            // Punctuation on either side is always a boundary, whatever the tokenizer says.
            let marked = (w.text.last.map { !$0.isLetter && !$0.isNumber } ?? true)
                || (next.map { !$0.isLetter && !$0.isNumber } ?? true)
            var inside = !marked && startsAt[offset] == nil && endsAt[offset] == nil
            if !marked, base == "ja" {
                inside = inside || startsAt[offset].map(neverStarts.contains) == true
                    || endsAt[offset].map(neverEnds.contains) == true
            }
            insideWord.append(inside)
            guard base == "ja" else { ending.append(.none); continue }
            let bare = String(before.reversed().drop { !$0.isLetter }.reversed())
            ending.append(strongEndings.contains { bare.hasSuffix($0) } ? .strong
                          : weakEndings.contains { bare.hasSuffix($0) } ? .weak : .none)
        }
        return Hints(insideWord: insideWord, ending: ending)
    }

    /// Groups words into sentences: split at sentence punctuation (and at long pauses), then split
    /// what is still longer than `maxSentence` at the best clause break or pause, and join pieces
    /// shorter than `minSentence` to the neighbour they are closest to.
    static func sentences(_ words: [TimedWord], params: SplitParams, language: String?) -> [SubtitleCue] {
        guard !words.isEmpty else { return [] }
        let sparse = needsWhisper(words)
        // Without punctuation, pauses are all there is to go by.
        let pauseBreak = sparse ? 0.6 : 1.2

        func gap(after i: Int) -> Double {
            i + 1 < words.count ? words[i + 1].start - words[i].end : .infinity
        }
        let hints = hints(words, language: language)
        func insideWord(_ i: Int) -> Bool { hints?.insideWord[i] ?? false }
        func ending(_ i: Int) -> Ending { hints?.ending[i] ?? .none }
        /// Unpunctuated Japanese: a sentence-final ending followed by a short pause (a turn in a
        /// conversation, a breath) closes the sentence.
        func endsBySpeech(_ i: Int) -> Bool {
            guard sparse, !insideWord(i) else { return false }
            switch ending(i) {
            case .strong: return gap(after: i) >= 0.15
            case .weak: return gap(after: i) >= 0.35
            case .none: return false
            }
        }

        // 1. Hard breaks.
        var groups: [Range<Int>] = []
        var first = 0
        for i in words.indices {
            // Unpunctuated manual subtitles (lyrics, some fansubs): each line is a phrase.
            let lineBreak = sparse && words[i].endsLine
            if i == words.count - 1 || endsSentence(words[i].text) || lineBreak || endsBySpeech(i)
                || (gap(after: i) >= pauseBreak && (!insideWord(i) || gap(after: i) >= 2)) {
                groups.append(first..<(i + 1))
                first = i + 1
            }
        }

        func length(_ r: Range<Int>) -> Double { words[r.upperBound - 1].end - words[r.lowerBound].start }

        // 2. Long sentences: split at the best place, recursively.
        func splitLong(_ r: Range<Int>) -> [Range<Int>] {
            guard length(r) > params.maxSentence, r.count >= 2 else { return [r] }
            let mid = (words[r.lowerBound].start + words[r.upperBound - 1].end) / 2
            let total = length(r)
            var best: (score: Double, at: Int)?
            for i in r.dropLast() {
                let left = words[i].end - words[r.lowerBound].start
                let right = words[r.upperBound - 1].end - words[i + 1].start
                let balanced = left >= params.minSentence && right >= params.minSentence
                var score = min(gap(after: i), 1.0)
                if endsClause(words[i].text) { score += 0.5 }
                if words[i].endsLine { score += 0.3 }
                switch ending(i) {
                case .strong: score += 0.7
                case .weak: score += 0.3
                case .none: break
                }
                if insideWord(i) { score -= 3 }
                score -= 0.6 * abs(words[i].end - mid) / total
                if !balanced { score -= 2 }
                if best == nil || score > best!.score { best = (score, i) }
            }
            guard let at = best?.at else { return [r] }
            return splitLong(r.lowerBound..<(at + 1)) + splitLong((at + 1)..<r.upperBound)
        }
        groups = groups.flatMap(splitLong)

        // 3. Short pieces: join to the closer neighbour unless that makes it too long or the gap is long.
        func isShort(_ r: Range<Int>) -> Bool { length(r) < params.minSentence || r.count < 3 }
        var changed = true
        while changed {
            changed = false
            for (k, r) in groups.enumerated() where isShort(r) {
                let gapBefore = k > 0 ? words[r.lowerBound].start - words[groups[k - 1].upperBound - 1].end : .infinity
                let gapAfter = k + 1 < groups.count ? words[groups[k + 1].lowerBound].start - words[r.upperBound - 1].end : .infinity
                let limit = params.maxSentence * 1.2
                let canPrev = gapBefore < 1.0 && k > 0 && length(groups[k - 1].lowerBound..<r.upperBound) <= limit
                let canNext = gapAfter < 1.0 && k + 1 < groups.count && length(r.lowerBound..<groups[k + 1].upperBound) <= limit
                // A sentence end followed by a short piece: the piece starts the next sentence.
                let preferNext = canNext && (!canPrev || gapAfter < gapBefore
                                             || (endsSentence(words[groups[k - 1].upperBound - 1].text)
                                                 && !endsSentence(words[r.upperBound - 1].text)))
                if preferNext {
                    groups[k] = r.lowerBound..<groups[k + 1].upperBound
                    groups.remove(at: k + 1)
                } else if canPrev {
                    groups[k - 1] = groups[k - 1].lowerBound..<r.upperBound
                    groups.remove(at: k)
                } else {
                    continue
                }
                changed = true
                break
            }
        }

        let separator = joinsWithoutSpaces(language) ? "" : " "
        return groups.map { r in
            SubtitleCue(start: words[r.lowerBound].start, end: words[r.upperBound - 1].end,
                        text: words[r].map(\.text).joined(separator: separator))
        }
    }
}
