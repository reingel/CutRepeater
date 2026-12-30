import AppKit
import Foundation

/// A YouTube playlist link turned into a playlist: `yt-dlp --flat-playlist` lists its videos, which go into a
/// playlist of the same name in the chosen category (only the new ones when that list exists already).
/// Links pasted in the playlist window are expanded at once; links pasted on the iPhone arrive as requests in
/// `playlists.json` (`PhoneFormat.Library.requests`) and are expanded when the Mac app reads the file.
@MainActor
enum PlaylistImport {
    struct Video: Sendable {
        var id: String
        var title: String
        var duration: Double?
    }

    struct Listing: Sendable {
        var title: String
        var videos: [Video]
    }

    /// Asked before adding more than this many videos at once.
    static let confirmAbove = 200

    /// Requests from the phone not done yet. Written back into `playlists.json` (`PhoneSync.exportLibrary`) so a
    /// request is not lost if the app quits before it is done.
    private(set) static var pending: [PhoneFormat.PlaylistRequest] = []
    /// Where messages go (the main window's status line).
    static var report: ((_ message: String, _ isError: Bool) -> Void)?

    /// The playlist's title and videos (private and deleted videos left out).
    nonisolated static func fetch(_ url: String) async throws -> Listing {
        let result = try await FFmpeg.run("yt-dlp", ["--flat-playlist", "-J", "--no-warnings", url])
        guard let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw PodcastError.unavailable(tr("재생 목록을 읽지 못했습니다.", "Couldn't read the playlist."))
        }
        let entries = json["entries"] as? [[String: Any]] ?? []
        let videos = entries.compactMap { e -> Video? in
            guard let id = e["id"] as? String, id.count == 11 else { return nil }
            let title = e["title"] as? String ?? id
            if title == "[Private video]" || title == "[Deleted video]" { return nil }
            return Video(id: id, title: title, duration: (e["duration"] as? NSNumber)?.doubleValue)
        }
        guard !videos.isEmpty else {
            throw PodcastError.unavailable(tr("재생 목록에 볼 수 있는 영상이 없습니다.", "The playlist has no videos that can be watched."))
        }
        return Listing(title: (json["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tr("YouTube 재생 목록", "YouTube Playlist"),
                       videos: videos)
    }

    /// Fetches and adds a playlist link. Returns a message saying what happened and the playlist, nil when the user
    /// declined.
    static func add(_ url: String, category: String) async throws -> (message: String, playlist: UUID)? {
        let listing = try await fetch(url)
        if listing.videos.count > confirmAbove {
            let alert = NSAlert()
            alert.messageText = tr("'\(listing.title)'에 영상이 \(listing.videos.count)개 있습니다. 모두 추가할까요?",
                                   "'\(listing.title)' has \(listing.videos.count) videos. Add them all?")
            alert.informativeText = tr("분류 '\(category)'에 같은 이름의 재생 목록으로 추가합니다.",
                                       "They go into a playlist of that name in '\(category)'.")
            alert.addButton(withTitle: tr("추가", "Add"))
            alert.addButton(withTitle: tr("취소", "Cancel"))
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        let result = PlaylistStore.shared.addYouTubePlaylist(
            name: listing.title, category: category,
            videos: listing.videos.map { ($0.id, $0.title, $0.duration) })
        let message = result.created
            ? tr("재생 목록 '\(listing.title)'을(를) 만들고 영상 \(result.added)개를 추가했습니다.",
                 "Made the playlist '\(listing.title)' with \(result.added) videos.")
            : tr("재생 목록 '\(listing.title)'에 새 영상 \(result.added)개를 추가했습니다.",
                 "Added \(result.added) new videos to '\(listing.title)'.")
        return (message, result.id)
    }

    /// Requests found in `playlists.json`: each one not under way already is expanded, then the file is written
    /// again without it.
    static func take(_ requests: [PhoneFormat.PlaylistRequest]) {
        for request in requests where !pending.contains(where: { $0.url == request.url && $0.category == request.category }) {
            pending.append(request)
            Task {
                do {
                    if let done = try await add(request.url, category: request.category) {
                        report?(tr("아이폰에서 넣은 ", "From iPhone: ") + done.message, false)
                    }
                } catch {
                    report?(tr("아이폰에서 넣은 재생 목록을 추가하지 못했습니다: \(error.localizedDescription)",
                               "Couldn't add the playlist pasted on the iPhone: \(error.localizedDescription)"), true)
                }
                pending.removeAll { $0.url == request.url && $0.category == request.category }
                try? PhoneSync.exportLibrary()
            }
        }
    }

    /// `CutRepeater --selftest-playlist <link>`: prints the playlist's title and videos (adds nothing).
    static func listOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-playlist"), args.count > i + 1 else { return false }
        NSApp.windows.forEach { $0.orderOut(nil) }
        print("playlist id:", MediaSource.youtubePlaylistID(in: args[i + 1]) ?? "none")
        // Synchronously: the app's start-up would otherwise go on (and quit next to a running copy).
        let done = DispatchSemaphore(value: 0)
        let link = args[i + 1]
        Task.detached {
            do {
                let listing = try await fetch(link)
                print(listing.title, "|", listing.videos.count, "videos")
                listing.videos.prefix(3).forEach { print(" ", $0.id, $0.title, $0.duration ?? -1) }
            } catch {
                print("error:", error.localizedDescription)
            }
            done.signal()
        }
        done.wait()
        fflush(stdout)
        exit(0)
        return true
    }

    /// `CutRepeater --selftest-edits <folder>`: applies the category / playlist edits and list changes in the folder's
    /// `playlists.json` to this build's own lists and prints them (the folder is not written).
    static func editsOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-edits"), args.count > i + 1 else { return false }
        NSApp.windows.forEach { $0.orderOut(nil) }
        PhoneSync.folderOverride = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        guard let library = PhoneSync.readLibrary() else { print("no playlists.json"); exit(1) }
        let store = PlaylistStore.shared
        for _ in 0..<2 {  // twice: the second pass must change nothing
            print("edits changed", store.applyPhoneEdits(library.edits ?? []), "items changed", store.applyPhoneChanges(library.changes ?? []))
        }
        for category in store.languages {
            print(category, store.playlists(in: category).map { "\($0.name)(\($0.items.count)): " + $0.items.map { String($0.title.prefix(16)) }.joined(separator: " | ") })
        }
        fflush(stdout)
        exit(0)
    }

    /// `CutRepeater --selftest-outbox <folder>`: takes the folder's `phone.json` into this build's own lists (twice:
    /// the second time must take nothing), writes the folder's `playlists.json` with `applied`, and prints the lists.
    static func outboxOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-outbox"), args.count > i + 1 else { return false }
        NSApp.windows.forEach { $0.orderOut(nil) }
        PhoneSync.folderOverride = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        for _ in 0..<2 { print("taken", PhoneSync.importOutbox()) }
        do { try PhoneSync.exportLibrary() } catch { print("export failed", error) }
        let store = PlaylistStore.shared
        for category in store.languages {
            print(category, store.playlists(in: category).map { "\($0.name)(\($0.items.count)): " + $0.items.map { "\(String($0.title.prefix(16)))[\($0.status?.rawValue ?? "-")]" }.joined(separator: " | ") })
        }
        print("applied", PhoneSync.readLibrary()?.applied?.count ?? -1)
        fflush(stdout)
        exit(0)
    }
}
