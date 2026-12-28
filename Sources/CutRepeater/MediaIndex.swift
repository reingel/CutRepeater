import CryptoKit
import Foundation
import Observation

/// Every item the app knows, in a playlist or not: the playlist window's "All Items".
/// - Items in playlists, as they are now.
/// - Items that were ever in a playlist or opened (UserDefaults `knownMedia`, with title and length), so an item
///   whose playlist was deleted can still be found.
/// - YouTube videos and podcast episodes with a data folder in Application Support (from before `knownMedia`).
/// An item that is in no playlist can be hidden (`hiddenMedia`); it shows again once it is put in a playlist.
@Observable
@MainActor
final class MediaIndex {
    static let shared = MediaIndex()
    static let knownKey = "knownMedia"
    static let hiddenKey = "hiddenMedia"

    struct Known: Codable, Equatable {
        var title: String
        var duration: Double?
    }

    private(set) var known: [String: Known] = [:]
    private(set) var hidden: Set<String> = []
    /// Sources found in the data folders, by `persistString` (title when it is known there).
    private var onDisk: [String: String?] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.knownKey),
           let saved = try? JSONDecoder().decode([String: Known].self, from: data) {
            known = saved
        }
        hidden = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
        PlaylistStore.onSave = { [weak self] lists in self?.remember(lists.flatMap(\.items)) }
        remember(PlaylistStore.shared.playlists.flatMap(\.items))
        scanDisk()
    }

    // MARK: Remembering

    func remember(_ entries: [PlaylistStore.Entry]) {
        var changed = false
        for entry in entries {
            let new = Known(title: entry.title, duration: entry.duration ?? known[entry.source]?.duration)
            if known[entry.source] != new, !(LibraryTitle.isPlaceholder(entry.title) && known[entry.source] != nil) {
                known[entry.source] = new
                changed = true
            }
        }
        if changed { save() }
    }

    func remember(_ source: MediaSource, title: String) {
        let key = source.persistString
        guard !LibraryTitle.isPlaceholder(title) || known[key] == nil, known[key]?.title != title else { return }
        known[key] = Known(title: title, duration: known[key]?.duration)
        save()
    }

    func hide(_ sources: [String]) {
        hidden.formUnion(sources)
        UserDefaults.standard.set(Array(hidden), forKey: Self.hiddenKey)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(known) { UserDefaults.standard.set(data, forKey: Self.knownKey) }
    }

    /// YouTube and podcast data folders that hold a project file (or a downloaded episode).
    func scanDisk() {
        let fm = FileManager.default
        var found: [String: String?] = [:]
        let youtube = MediaSource.youtubeDir("x").deletingLastPathComponent()
        for id in (try? fm.contentsOfDirectory(atPath: youtube.path)) ?? [] where id.count == 11 {
            if fm.fileExists(atPath: youtube.appendingPathComponent("\(id)/project.cutrepeater.json").path) {
                found[MediaSource.youtube(id: id).persistString] = String?.none
            }
        }
        let podcasts = MediaSource.podcastDir("x").deletingLastPathComponent()
        for id in (try? fm.contentsOfDirectory(atPath: podcasts.path)) ?? [] {
            if let episode = PodcastService.local(episodeID: id) {
                found[episode.source.persistString] = episode.title
            }
        }
        onDisk = found
    }

    // MARK: Listing

    enum Filter: String {
        case all, unlisted
    }

    /// One entry per item, newest knowledge first: the playlist's own entry (status, length) when it is in one.
    /// IDs are made from the source, so a selection holds across refreshes.
    func entries(_ filter: Filter) -> [PlaylistStore.Entry] {
        var listed: [String: PlaylistStore.Entry] = [:]
        for list in PlaylistStore.shared.playlists {
            for entry in list.items where listed[entry.source] == nil { listed[entry.source] = entry }
        }
        var titles: [String: String] = [:]
        for item in RecentStore.shared.items { titles[item.source] = item.title }
        for (source, title) in onDisk { if let title { titles[source] = title } }
        for (source, k) in known { titles[source] = k.title }

        let sources = Set(listed.keys).union(known.keys).union(onDisk.keys).union(RecentStore.shared.items.map(\.source))
        var result: [PlaylistStore.Entry] = []
        for source in sources {
            if let entry = listed[source] {
                guard filter == .all else { continue }
                var e = entry
                e.id = Self.id(for: source)
                result.append(e)
            } else {
                guard !hidden.contains(source), MediaSource(string: source) != nil else { continue }
                let title = titles[source] ?? MediaSource(string: source)?.youtubeID.map { "YouTube \($0)" } ?? source
                result.append(PlaylistStore.Entry(id: Self.id(for: source), source: source, title: title, duration: known[source]?.duration))
            }
        }
        return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The playlists holding an item.
    func playlists(containing source: String) -> [PlaylistStore.Playlist] {
        PlaylistStore.shared.playlists.filter { $0.items.contains { $0.source == source } }
    }

    static func id(for source: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(source.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// YouTube titles not known yet ("YouTube <id>"), from YouTube's oEmbed (only the video link is sent).
    func fetchMissingTitles(_ entries: [PlaylistStore.Entry]) async {
        for entry in entries where entry.title.hasPrefix("YouTube ") {
            guard let source = entry.mediaSource, source.youtubeID != nil,
                  var parts = URLComponents(string: "https://www.youtube.com/oembed") else { continue }
            parts.queryItems = [URLQueryItem(name: "url", value: entry.source), URLQueryItem(name: "format", value: "json")]
            guard let (data, _) = try? await URLSession.shared.data(from: parts.url!),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let title = json["title"] as? String, !title.isEmpty else { continue }
            remember(source, title: title)
        }
    }
}

// MARK: - Deleting an item and everything kept for it

extension MediaIndex {
    /// Closes the item if it is open (set by `ProjectModel`), so it is not saved again after its files went.
    static var closeIfOpen: ((MediaSource) -> Void)?

    /// What goes, for the confirmation.
    static func deletionNote(_ sources: [MediaSource]) -> String {
        var parts = [tr("모든 재생 목록에서 제거하고 구분선·북마크·자막·받아쓰기·파형과 아이폰 사본을 지웁니다.",
                        "It leaves every playlist, and its boundaries, bookmarks, subtitles, transcript, waveform and iPhone copy are deleted.")]
        if sources.contains(where: \.isPodcast) { parts.append(tr("팟캐스트는 내려받은 오디오도 지웁니다.", "Podcasts lose their downloaded audio too.")) }
        if sources.contains(where: { !$0.isOnline }) {
            parts.append(tr("파일은 미디어 파일과 같은 이름의 자막(.srt)도 지웁니다.", "Files go with their media file and its .srt subtitles."))
        }
        parts.append(tr("맥의 파일은 휴지통으로 갑니다.", "Files on the Mac go to the Trash."))
        return parts.joined(separator: " ")
    }

    /// Deletes items: out of every playlist, out of All Items and Open Recent, and their files (the data folder or
    /// the file's sidecar, media and .srt to the Trash; the waveform cache, the phone's copy and the sync base
    /// removed). Returns the failures.
    @discardableResult
    func delete(_ sources: [MediaSource], exportToPhone: Bool = true) -> [String] {
        let fm = FileManager.default
        var failed: [String] = []
        for source in sources {
            Self.closeIfOpen?(source)
            let key = source.persistString
            let envelope = EnvelopeCache.fileURL(for: source)  // before a file goes: its key needs the file's date
            var trash: [URL] = []
            switch source {
            case .youtube, .podcast:
                if let dir = source.dataDir { trash.append(dir) }
            case .file(let url):
                trash += [source.sidecarURL, url]
                if let srt = Subtitles.url(for: url) { trash.append(srt) }
            }
            for url in trash where fm.fileExists(atPath: url.path) {
                do { try fm.trashItem(at: url, resultingItemURL: nil) } catch { failed.append("\(url.lastPathComponent): \(error.localizedDescription)") }
            }
            if let envelope { try? fm.removeItem(at: envelope) }
            PhoneSync.forget(source)
            PlaylistStore.shared.removeEverywhere(key)
            RecentStore.shared.remove(source)
            known.removeValue(forKey: key)
            hidden.remove(key)
            if UserDefaults.standard.string(forKey: ProjectModel.lastFileKey) == key
                || UserDefaults.standard.string(forKey: ProjectModel.lastFileKey) == source.fileURL?.path {
                UserDefaults.standard.removeObject(forKey: ProjectModel.lastFileKey)
            }
        }
        save()
        UserDefaults.standard.set(Array(hidden), forKey: Self.hiddenKey)
        scanDisk()
        if exportToPhone, PhoneSync.isSetUp { try? PhoneSync.exportLibrary() }
        return failed
    }
}

extension MediaIndex {
    /// `CutRepeater --selftest-delete <file>`: deletes a (scratch) file item and lists what is left beside it.
    static func deleteOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-delete"), args.count > i + 1 else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        let source = MediaSource.file(url)
        PlaylistStore.shared.add(source, title: url.lastPathComponent)
        print("before: listed", MediaIndex.shared.playlists(containing: source.persistString).count,
              "known", MediaIndex.shared.known[source.persistString] != nil)
        print("failed:", MediaIndex.shared.delete([source]))
        print("after: listed", MediaIndex.shared.playlists(containing: source.persistString).count,
              "known", MediaIndex.shared.known[source.persistString] != nil)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        print("left in folder:", left.sorted())
        fflush(stdout)
        exit(0)
    }

    /// `CutRepeater --selftest-allitems`: counts and a few items not in any playlist (reads only).
    static func listOnly() -> Bool {
        guard CommandLine.arguments.contains("--selftest-allitems") else { return false }
        let index = MediaIndex.shared
        let all = index.entries(.all), unlisted = index.entries(.unlisted)
        print("all", all.count, "unlisted", unlisted.count, "known", index.known.count)
        unlisted.prefix(8).forEach { print(" ", $0.title, "|", $0.source) }
        fflush(stdout)
        exit(0)
    }
}

enum LibraryTitle {
    /// A title standing in for the real one: a link or "YouTube <id>".
    static func isPlaceholder(_ title: String) -> Bool {
        title.isEmpty || title.hasPrefix("http") || title.hasPrefix("YouTube ")
    }
}
