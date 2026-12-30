import Foundation

/// What is being studied: a local media file, or a YouTube video or Apple Podcasts episode
/// played online.
enum MediaSource: Hashable, Sendable {
    case file(URL)
    case youtube(id: String)
    case podcast(showID: String, episodeID: String)

    /// A file path, a file URL, a YouTube URL / bare video ID, or an Apple Podcasts episode link.
    init?(string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let ids = Self.podcastIDs(in: s), let episode = ids.episode {
            self = .podcast(showID: ids.show, episodeID: episode)
        } else if let id = Self.youtubeID(in: s) {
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

    /// The playlist ID in a YouTube playlist link (`playlist?list=`), nil for a video link (a `watch?v=…&list=…`
    /// link is the video).
    static func youtubePlaylistID(in s: String) -> String? {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains("youtu"), youtubeID(in: text) == nil,
              let list = URLComponents(string: text)?.queryItems?.first(where: { $0.name == "list" })?.value,
              list.range(of: #"^[\w-]{10,}$"#, options: .regularExpression) != nil else { return nil }
        return list
    }

    /// The show and (for an episode link) episode IDs in an Apple Podcasts link:
    /// `https://podcasts.apple.com/<country>/podcast/<slug>/id<show>?i=<episode>`.
    static func podcastIDs(in s: String) -> (show: String, episode: String?)? {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains("podcasts.apple.com"),
              let show = text.range(of: #"/id(\d+)"#, options: .regularExpression)
                .map({ String(text[$0].dropFirst(3)) }) else { return nil }
        let episode = URLComponents(string: text)?.queryItems?.first(where: { $0.name == "i" })?.value
            .flatMap { $0.allSatisfy(\.isNumber) && !$0.isEmpty ? $0 : nil }
        return (show, episode)
    }

    /// Stored in UserDefaults (last file, recent items) and turned back into a source with `init(string:)`.
    var persistString: String {
        switch self {
        case .file(let url): url.path
        case .youtube(let id): Self.watchURL(id).absoluteString
        case .podcast(let show, let episode): "https://podcasts.apple.com/podcast/id\(show)?i=\(episode)"
        }
    }

    /// Streamed rather than read from disk (YouTube, podcasts).
    var isOnline: Bool {
        if case .file = self { return false }
        return true
    }

    var isPodcast: Bool {
        if case .podcast = self { return true }
        return false
    }

    /// Where the item lives online, opened in the YouTube or Podcasts app ("Open in YouTube / Podcasts").
    /// On the Mac the `podcasts:` scheme goes straight to the Podcasts app (an https link opens a web page);
    /// on the iPhone the https link is a universal link into the app.
    var externalURL: URL? {
        switch self {
        case .file: return nil
        case .youtube(let id): return Self.watchURL(id)
        case .podcast(let show, let episode):
            #if os(iOS)
            return URL(string: "https://podcasts.apple.com/podcast/id\(show)?i=\(episode)")
            #else
            return URL(string: "podcasts://podcasts.apple.com/podcast/id\(show)?i=\(episode)")
            #endif
        }
    }

    /// "YouTube에서 열기" / "Podcasts에서 열기" for an online source.
    var externalTitle: String? {
        switch self {
        case .file: nil
        case .youtube: tr("YouTube에서 열기", "Open in YouTube")
        case .podcast: tr("Podcasts에서 열기", "Open in Podcasts")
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

    /// Per-episode folder for podcasts: project file and Whisper output.
    /// `~/Library/Application Support/CutRepeater/Podcasts/<episode id>/`
    static func podcastDir(_ episodeID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("CutRepeater/Podcasts/\(episodeID)", isDirectory: true)
    }

    /// The folder kept for an online source (nil for local files, whose project sits next to them).
    var dataDir: URL? {
        switch self {
        case .file: nil
        case .youtube(let id): Self.youtubeDir(id)
        case .podcast(_, let episode): Self.podcastDir(episode)
        }
    }

    /// Where the project (cuts, marks, position) is kept: next to a file, or in the online source's folder.
    var sidecarURL: URL {
        switch self {
        case .file(let media):
            media.deletingLastPathComponent().appendingPathComponent(media.lastPathComponent + ".cutrepeater.json")
        case .youtube, .podcast:
            dataDir!.appendingPathComponent("project.cutrepeater.json")
        }
    }
}
