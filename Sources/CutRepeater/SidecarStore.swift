import Foundation

/// What is remembered about a media file between sessions, kept next to it as
/// `<file name>.cutrepeater.json` (e.g. `lesson.mp3.cutrepeater.json`).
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
}

enum SidecarStore {
    static func url(for media: URL) -> URL {
        media.deletingLastPathComponent().appendingPathComponent(media.lastPathComponent + ".cutrepeater.json")
    }

    static func load(for media: URL) -> Sidecar? {
        guard let data = try? Data(contentsOf: url(for: media)) else { return nil }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    static func save(_ sidecar: Sidecar, for media: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(sidecar).write(to: url(for: media), options: .atomic)
    }
}
