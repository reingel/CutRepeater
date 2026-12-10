import Foundation

/// What is being studied: a local media file or a YouTube video played online.
enum MediaSource: Hashable, Sendable {
    case file(URL)
    case youtube(id: String)

    /// A file path, a file URL, or a YouTube URL / bare video ID.
    init?(string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let id = Self.youtubeID(in: s) {
            self = .youtube(id: id)
        } else if s.hasPrefix("file://"), let url = URL(string: s) {
            self = .file(url)
        } else if s.hasPrefix("/") || s.hasPrefix("~") {
            self = .file(URL(fileURLWithPath: (s as NSString).expandingTildeInPath))
        } else {
            return nil
        }
    }

    /// The video ID in a YouTube URL (watch?v=, youtu.be/, shorts/, live/, embed/) or a bare 11-character ID.
    static func youtubeID(in s: String) -> String? {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.range(of: #"^[\w-]{11}$"#, options: .regularExpression) != nil, !text.hasPrefix("/") {
            return text
        }
        guard text.contains("youtu") else { return nil }
        let pattern = #"(?:youtu\.be/|[?&]v=|shorts/|live/|embed/)([\w-]{11})"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    /// Stored in UserDefaults (last file, recent items) and turned back into a source with `init(string:)`.
    var persistString: String {
        switch self {
        case .file(let url): url.path
        case .youtube(let id): Self.watchURL(id).absoluteString
        }
    }

    static func watchURL(_ id: String) -> URL {
        URL(string: "https://www.youtube.com/watch?v=\(id)")!
    }

    var fileURL: URL? {
        if case .file(let url) = self { return url }
        return nil
    }

    var youtubeID: String? {
        if case .youtube(let id) = self { return id }
        return nil
    }

    /// A local file that is gone (YouTube sources always count as available).
    var isMissing: Bool {
        if case .file(let url) = self { return !FileManager.default.fileExists(atPath: url.path) }
        return false
    }

    /// Per-video folder for YouTube sources: project file, downloaded captions, Whisper output.
    /// `~/Library/Application Support/CutRepeater/YouTube/<id>/`
    static func youtubeDir(_ id: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("CutRepeater/YouTube/\(id)", isDirectory: true)
    }

    /// Where the project (cuts, marks, position) is kept: next to a file, or in the video's folder.
    var sidecarURL: URL {
        switch self {
        case .file(let media):
            media.deletingLastPathComponent().appendingPathComponent(media.lastPathComponent + ".cutrepeater.json")
        case .youtube(let id):
            Self.youtubeDir(id).appendingPathComponent("project.cutrepeater.json")
        }
    }
}
