import Foundation

/// What is remembered about a media file between sessions. For a local file it is kept next to it
/// as `<file name>.cutrepeater.json` (e.g. `lesson.mp3.cutrepeater.json`); for a YouTube video in
/// the video's folder under Application Support (see `MediaSource.sidecarURL`).
struct Sidecar: Codable {
    var version = 1
    var cuts: [Double]
    var params: SplitParams
    var repeatMode: Bool
    /// True once boundaries were changed by hand (re-splitting then asks first).
    var edited: Bool
    /// Where playback was last (seconds); restored when the file is opened again.
    var position: Double?
    /// Sentences marked with X (one flag per sentence).
    var skipped: [Bool]?
    /// Bookmarked sentences (B), one flag per sentence.
    var bookmarked: [Bool]?
    /// YouTube: the subtitles the cuts were made from ("youtube:en", "auto:en", "whisper:small").
    var subtitleSource: String?
}

extension Sidecar {
    /// The sentence the saved position is in (from 1) and how many there are; nil before it was split.
    var savedSentence: (number: Int, count: Int)? {
        guard !cuts.isEmpty || edited else { return nil }
        let p = position ?? 0
        return (cuts.filter { $0 <= p }.count + 1, cuts.count + 1)
    }
}

enum SidecarStore {
    static func load(for source: MediaSource) -> Sidecar? {
        guard let data = try? Data(contentsOf: source.sidecarURL) else { return nil }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    static func save(_ sidecar: Sidecar, for source: MediaSource) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = source.sidecarURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(sidecar).write(to: url, options: .atomic)
    }
}
