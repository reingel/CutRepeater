import Foundation
import Observation

/// The iCloud Drive folder the Mac app writes (`PhoneSync`): `playlists.json` and `Items/<key>/`.
/// The folder is chosen once with the document picker and kept as a security-scoped bookmark.
/// `-phoneFolder <path>` (launch argument) points at a folder directly, for the simulator.
@Observable
@MainActor
final class LibraryStore {
    static let shared = LibraryStore()
    static let bookmarkKey = "folderBookmark"

    private(set) var folder: URL?
    private(set) var library: PhoneFormat.Library?
    var errorMessage: String?
    /// Bumped when an item's sidecar is written, so progress shown in lists is read again.
    private(set) var revision = 0
    /// `playlists.json`'s modification time when last read or written here (the watch reloads when it moves).
    @ObservationIgnored private var fileDate: Date?
    @ObservationIgnored private var watch: Task<Void, Never>?

    /// Edits and changes made here that the Mac has not confirmed yet (`Library.applied`), kept across launches:
    /// when the Mac writes the file without them (it read an older copy before iCloud brought this one's), they are
    /// applied here again and written back in for the Mac.
    private struct Pending: Codable {
        var edits: [PhoneFormat.ListEdit] = []
        var changes: [PhoneFormat.ListChange] = []
    }
    private static let pendingKey = "pendingForMac"
    @ObservationIgnored private var pending: Pending = {
        guard let data = UserDefaults.standard.data(forKey: LibraryStore.pendingKey),
              let pending = try? JSONDecoder().decode(Pending.self, from: data) else { return Pending() }
        return pending
    }() {
        didSet {
            pending.edits = Array(pending.edits.suffix(200))
            pending.changes = Array(pending.changes.suffix(200))
            UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: Self.pendingKey)
        }
    }

    private init() {
        if let path = UserDefaults.standard.string(forKey: "phoneFolder"), !path.isEmpty {
            folder = URL(fileURLWithPath: path, isDirectory: true)
        } else if let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) {
                _ = url.startAccessingSecurityScopedResource()
                folder = url
                if stale, let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey) }
            }
        }
        reload()
        startWatch()
    }

    /// While the app runs: the Mac rewrites `playlists.json` within seconds of a playlist change there; every
    /// 3 s the newer version is asked of iCloud and read once it has arrived.
    private func startWatch() {
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, let folder = self.folder else { continue }
                let url = folder.appendingPathComponent(PhoneFormat.libraryFile)
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                let now = PhoneFormat.modificationDate(url)
                if now != nil, now != self.fileDate { self.reload() }
            }
        }
    }

    /// The folder picked in the document picker.
    func choose(_ url: URL) {
        folder?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        folder = url
        if let data = try? url.bookmarkData() { UserDefaults.standard.set(data, forKey: Self.bookmarkKey) }
        reload()
    }

    func reload() {
        guard let folder else { library = nil; return }
        let url = folder.appendingPathComponent(PhoneFormat.libraryFile)
        Task {
            // The copy on the device is shown at once; a newer one iCloud is still fetching is read when it lands
            // (`startWatch` sees its time change). Only a file never downloaded is waited for.
            if ICloud.status(url) == .notDownloaded {
                await ICloud.download(url)
            } else {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
            do {
                fileDate = PhoneFormat.modificationDate(url)
                let read = try Self.decoder.decode(PhoneFormat.Library.self, from: Data(contentsOf: url))
                #if DEBUG
                print("library: read \(read.languages), applied \(read.applied?.count ?? 0), edits \(read.edits?.count ?? 0), pending \(pending.edits.count)/\(pending.changes.count)")
                #endif
                library = reconcile(read)
                errorMessage = nil
            } catch {
                if library != nil { return }  // keep what is shown; the next version is read when it arrives
                library = nil
                errorMessage = tr("이 폴더에서 \(PhoneFormat.libraryFile)을 읽지 못했습니다. 맥의 파일 메뉴 → 아이폰 앱과 동기화를 먼저 하세요.",
                                  "Couldn't read \(PhoneFormat.libraryFile) in this folder. Use File ▸ Sync with iPhone App on the Mac first.")
            }
        }
    }

    // MARK: Lookups

    var categories: [String] { library?.languages ?? [] }

    func playlists(in category: String) -> [PlaylistStore.Playlist] {
        library?.playlists.filter { $0.language == category } ?? []
    }

    func playlist(_ id: UUID) -> PlaylistStore.Playlist? {
        library?.playlists.first { $0.id == id }
    }

    /// The item folder of an entry, if the Mac sent it.
    func itemDir(_ entry: PlaylistStore.Entry) -> URL? {
        guard let folder, let key = library?.items[entry.source] else { return nil }
        return folder.appendingPathComponent(PhoneFormat.itemsFolder).appendingPathComponent(key, isDirectory: true)
    }

    /// 0...1 from the sidecar's saved position, nil when unknown.
    func progress(_ entry: PlaylistStore.Entry) -> Double? {
        _ = revision
        guard let dir = itemDir(entry), let duration = entry.duration, duration > 0,
              let data = try? Data(contentsOf: dir.appendingPathComponent("sidecar.json")),
              let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
              let position = sidecar.position else { return nil }
        return min(max(position / duration, 0), 1)
    }

    func sidecarChanged() { revision += 1 }

    // MARK: Changes made here

    /// Sets an entry's study status and writes `playlists.json` with `modified`, so the Mac takes it.
    func setStatus(_ entryID: UUID, to status: PlaylistStore.StudyStatus) {
        guard var library else { return }
        for l in library.playlists.indices {
            for e in library.playlists[l].items.indices where library.playlists[l].items[e].id == entryID {
                library.playlists[l].items[e].status = status == .notStarted ? nil : status
            }
        }
        library.modified = Date()
        self.library = library
        write(library)
    }

    // MARK: Categories and playlists (sent to the Mac as `edits`)

    /// Applies an edit here and records it for the Mac. `apply` returns false when there is nothing to do.
    private func edit(_ edit: PhoneFormat.ListEdit, _ apply: (inout PhoneFormat.Library) -> Bool) {
        guard var library, apply(&library) else { return }
        library.edits = (library.edits ?? []) + [edit]
        pending.edits.append(edit)
        library.modified = Date()
        self.library = library
        write(library)
    }

    private static func clean(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// False when the name is empty or taken.
    @discardableResult
    func newCategory(_ name: String) -> Bool {
        let name = Self.clean(name)
        var done = false
        edit(.init(kind: .newCategory, category: name)) { library in
            guard !name.isEmpty, !library.languages.contains(name) else { return false }
            library.languages.append(name)
            done = true
            return true
        }
        if !done { errorMessage = tr("이름이 비었거나 이미 있습니다.", "The name is empty or taken.") }
        return done
    }

    func renameCategory(_ old: String, to new: String) {
        let new = Self.clean(new)
        edit(.init(kind: .renameCategory, category: old, name: new)) { library in
            guard !new.isEmpty, new != old, !library.languages.contains(new), let i = library.languages.firstIndex(of: old) else { return false }
            library.languages[i] = new
            for j in library.playlists.indices where library.playlists[j].language == old { library.playlists[j].language = new }
            return true
        }
    }

    /// Deletes a category with its playlists, as on the Mac; the last category stays.
    func deleteCategory(_ name: String) {
        guard (library?.languages.count ?? 0) > 1 else {
            errorMessage = tr("마지막 분류는 지울 수 없습니다.", "The last category can't be deleted.")
            return
        }
        edit(.init(kind: .deleteCategory, category: name)) { library in
            guard library.languages.contains(name) else { return false }
            library.languages.removeAll { $0 == name }
            library.playlists.removeAll { $0.language == name }
            return true
        }
    }

    /// Returns the new playlist's ID.
    @discardableResult
    func newPlaylist(_ name: String, in category: String) -> UUID? {
        let name = Self.clean(name)
        let list = PlaylistStore.Playlist(name: name.isEmpty ? PlaylistStore.defaultName((library?.playlists.count ?? 0) + 1) : name,
                                          language: category)
        var made = false
        edit(.init(kind: .newPlaylist, category: category, playlist: list.id, name: list.name)) { library in
            guard library.languages.contains(category) else { return false }
            library.playlists.append(list)
            made = true
            return true
        }
        return made ? list.id : nil
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        let name = Self.clean(name)
        edit(.init(kind: .renamePlaylist, playlist: id, name: name)) { library in
            guard !name.isEmpty, let i = library.playlists.firstIndex(where: { $0.id == id }), library.playlists[i].name != name else { return false }
            library.playlists[i].name = name
            return true
        }
    }

    func deletePlaylist(_ id: UUID) {
        edit(.init(kind: .deletePlaylist, playlist: id)) { library in
            let before = library.playlists.count
            library.playlists.removeAll { $0.id == id }
            return library.playlists.count < before
        }
    }

    private func record(_ change: PhoneFormat.ListChange, in library: inout PhoneFormat.Library) {
        library.changes = (library.changes ?? []) + [change]
        pending.changes.append(change)
    }

    // MARK: Not yet confirmed by the Mac

    /// The file as read, with what the Mac has not confirmed put back: confirmed ones are forgotten; ones the file
    /// lacks (the Mac wrote it without them) are applied again and the file is written back with them.
    private func reconcile(_ read: PhoneFormat.Library) -> PhoneFormat.Library {
        var library = read
        let applied = Set(library.applied ?? [])
        var left = pending
        left.edits.removeAll { applied.contains($0.id.uuidString) }
        left.changes.removeAll { $0.id.map { applied.contains($0.uuidString) } ?? true }
        let inFile = Set((library.edits ?? []).map(\.id)), changesInFile = Set((library.changes ?? []).compactMap(\.id))
        let lostEdits = left.edits.filter { !inFile.contains($0.id) }
        let lostChanges = left.changes.filter { $0.id.map { !changesInFile.contains($0) } ?? false }
        if left.edits.count != pending.edits.count || left.changes.count != pending.changes.count { pending = left }
        guard !lostEdits.isEmpty || !lostChanges.isEmpty else { return library }
        for edit in lostEdits { Self.apply(edit, to: &library) }
        for change in lostChanges { Self.apply(change, to: &library) }
        library.edits = (library.edits ?? []) + lostEdits
        library.changes = (library.changes ?? []) + lostChanges
        library.modified = Date()
        #if DEBUG
        print("library: \(lostEdits.count) edits and \(lostChanges.count) changes the Mac missed, written again")
        #endif
        write(library)
        return library
    }

    /// An edit made here, applied to a copy of the file the Mac wrote without it (as the Mac would).
    private static func apply(_ edit: PhoneFormat.ListEdit, to library: inout PhoneFormat.Library) {
        let name = clean(edit.name ?? "")
        switch edit.kind {
        case .newCategory:
            if let category = edit.category, !category.isEmpty, !library.languages.contains(category) { library.languages.append(category) }
        case .renameCategory:
            guard let old = edit.category, !name.isEmpty, !library.languages.contains(name), let i = library.languages.firstIndex(of: old) else { return }
            library.languages[i] = name
            for j in library.playlists.indices where library.playlists[j].language == old { library.playlists[j].language = name }
        case .deleteCategory:
            guard let category = edit.category, library.languages.count > 1 else { return }
            library.languages.removeAll { $0 == category }
            library.playlists.removeAll { $0.language == category }
        case .newPlaylist:
            guard let id = edit.playlist, let category = edit.category, !library.playlists.contains(where: { $0.id == id }) else { return }
            if !library.languages.contains(category) { library.languages.append(category) }
            library.playlists.append(PlaylistStore.Playlist(id: id, name: name.isEmpty ? PlaylistStore.defaultName(library.playlists.count + 1) : name,
                                                            language: category))
        case .renamePlaylist:
            guard let id = edit.playlist, !name.isEmpty, let i = library.playlists.firstIndex(where: { $0.id == id }) else { return }
            library.playlists[i].name = name
        case .deletePlaylist:
            library.playlists.removeAll { $0.id == edit.playlist }
        case .orderCategories:
            library.languages = PlaylistStore.ordered(library.languages, by: edit.order ?? []) { $0 }
        case .orderPlaylists:
            guard let category = edit.category else { return }
            let slots = library.playlists.indices.filter { library.playlists[$0].language == category }
            let new = PlaylistStore.ordered(slots.map { library.playlists[$0] }, by: edit.order ?? []) { $0.id.uuidString }
            for (slot, list) in zip(slots, new) { library.playlists[slot] = list }
        case .orderItems:
            guard let l = library.playlists.firstIndex(where: { $0.id == edit.playlist }) else { return }
            library.playlists[l].items = PlaylistStore.ordered(library.playlists[l].items, by: edit.order ?? []) { $0.source }
        }
    }

    private static func apply(_ change: PhoneFormat.ListChange, to library: inout PhoneFormat.Library) {
        switch change.kind {
        case .add:
            guard let l = library.playlists.firstIndex(where: { $0.id == change.playlist }),
                  !library.playlists[l].items.contains(where: { $0.source == change.entry.source }) else { return }
            library.playlists[l].items.append(change.entry)
        case .remove:
            guard let l = library.playlists.firstIndex(where: { $0.id == change.playlist }) else { return }
            library.playlists[l].items.removeAll { $0.source == change.entry.source }
        case .delete:
            for l in library.playlists.indices { library.playlists[l].items.removeAll { $0.source == change.entry.source } }
        }
    }

    // MARK: Order (dragged here; the Mac takes the new order as an edit)

    /// `items` with the one at `from` taken out and put in at `index` (among the others); nil when nothing moves.
    private static func moved<T>(_ items: [T], _ from: Int, to index: Int) -> [T]? {
        guard from != index else { return nil }
        var items = items
        let item = items.remove(at: from)
        items.insert(item, at: min(max(index, 0), items.count))
        return items
    }

    func moveCategory(_ name: String, to index: Int) {
        guard let all = library?.languages, let from = all.firstIndex(of: name), let new = Self.moved(all, from, to: index) else { return }
        edit(.init(kind: .orderCategories, order: new)) { library in
            library.languages = new
            return true
        }
    }

    func movePlaylist(_ id: UUID, to index: Int) {
        guard let library, let category = library.playlists.first(where: { $0.id == id })?.language else { return }
        let slots = library.playlists.indices.filter { library.playlists[$0].language == category }
        let lists = slots.map { library.playlists[$0] }
        guard let from = lists.firstIndex(where: { $0.id == id }), let new = Self.moved(lists, from, to: index) else { return }
        edit(.init(kind: .orderPlaylists, category: category, order: new.map(\.id.uuidString))) { library in
            for (slot, list) in zip(slots, new) { library.playlists[slot] = list }
            return true
        }
    }

    func moveItem(_ entryID: UUID, to index: Int, in playlistID: UUID) {
        guard let l = library?.playlists.firstIndex(where: { $0.id == playlistID }), let items = library?.playlists[l].items,
              let from = items.firstIndex(where: { $0.id == entryID }), let new = Self.moved(items, from, to: index) else { return }
        edit(.init(kind: .orderItems, playlist: playlistID, order: new.map(\.source))) { library in
            library.playlists[l].items = new
            return true
        }
    }

    /// Deletes an item: out of every playlist here, its item folder gone, and the Mac asked to delete it and all its
    /// files too (`changes`, kind `delete`).
    func deleteItem(_ entry: PlaylistStore.Entry, in playlistID: UUID) {
        guard var library else { return }
        for l in library.playlists.indices { library.playlists[l].items.removeAll { $0.source == entry.source } }
        if let key = library.items.removeValue(forKey: entry.source), let folder {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(PhoneFormat.itemsFolder).appendingPathComponent(key))
        }
        record(PhoneFormat.ListChange(kind: .delete, playlist: playlistID, entry: entry), in: &library)
        library.modified = Date()
        self.library = library
        write(library)
    }

    /// Removes an item from a playlist here and asks the Mac to do the same (`changes`).
    func remove(_ entryID: UUID, from playlistID: UUID) {
        guard var library, let l = library.playlists.firstIndex(where: { $0.id == playlistID }),
              let entry = library.playlists[l].items.first(where: { $0.id == entryID }) else { return }
        library.playlists[l].items.removeAll { $0.id == entryID }
        record(PhoneFormat.ListChange(kind: .remove, playlist: playlistID, entry: entry), in: &library)
        library.modified = Date()
        self.library = library
        write(library)
    }

    /// Adds YouTube / Apple Podcasts links to a playlist here and asks the Mac to add them too, and prepares them
    /// here (`PhonePreparer`). A YouTube playlist link is left to the Mac (`requests`): it makes a playlist of that
    /// name in this playlist's category when it next runs. Returns how many items were added.
    @discardableResult
    func addLinks(_ links: [String], to playlistID: UUID) async -> Int {
        let trimmed = links.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let lists = trimmed.filter { MediaSource.youtubePlaylistID(in: $0) != nil }
        if !lists.isEmpty, var library, let category = library.playlists.first(where: { $0.id == playlistID })?.language {
            var requests = library.requests ?? []
            for link in lists where !requests.contains(where: { $0.url == link && $0.category == category }) {
                requests.append(PhoneFormat.PlaylistRequest(url: link, category: category, requested: Date()))
            }
            library.requests = requests
            library.modified = Date()
            self.library = library
            write(library)
            errorMessage = tr("YouTube 재생 목록은 맥에서 펼칩니다. 맥 앱이 실행되면 '\(category)'에 같은 이름의 재생 목록으로 추가됩니다.",
                              "YouTube playlists are expanded on the Mac: when the Mac app runs, it adds a playlist of that name to '\(category)'.")
        }
        let sources = trimmed.filter { MediaSource.youtubePlaylistID(in: $0) == nil }.compactMap { MediaSource(string: $0) }
            .filter { $0.isOnline }
        if sources.isEmpty && !lists.isEmpty { return 0 }
        guard !sources.isEmpty else {
            errorMessage = tr("붙여 넣은 내용에 YouTube나 Apple Podcasts 링크가 없습니다.",
                              "The pasted text has no YouTube or Apple Podcasts link.")
            return 0
        }
        var added = 0
        for source in sources {
            let title = await Self.title(of: source)
            guard var library, let l = library.playlists.firstIndex(where: { $0.id == playlistID }),
                  !library.playlists[l].items.contains(where: { $0.source == source.persistString }) else { continue }
            let entry = PlaylistStore.Entry(source: source.persistString, title: title)
            library.playlists[l].items.append(entry)
            record(PhoneFormat.ListChange(kind: .add, playlist: playlistID, entry: entry), in: &library)
            library.modified = Date()
            self.library = library
            write(library)
            added += 1
            PhonePreparer.shared.prepare(entry)
        }
        if added == 0 { errorMessage = tr("이미 목록에 있습니다.", "Already in the list.") }
        return added
    }

    /// A YouTube video's title from YouTube's oEmbed (only the video's link is sent); otherwise the link.
    private static func title(of source: MediaSource) async -> String {
        if let id = source.youtubeID,
           var parts = URLComponents(string: "https://www.youtube.com/oembed") {
            parts.queryItems = [URLQueryItem(name: "url", value: source.persistString), URLQueryItem(name: "format", value: "json")]
            var request = URLRequest(url: parts.url!)
            request.timeoutInterval = 6
            if let (data, _) = try? await URLSession.shared.data(for: request),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let title = json["title"] as? String, !title.isEmpty {
                return title
            }
            return "YouTube \(id)"
        }
        return source.persistString
    }

    /// An item `PhonePreparer` wrote: listed as sent (`items`), with its length and, for a link added without one,
    /// its title.
    func markPrepared(_ source: MediaSource, key: String, title: String, duration: Double) {
        guard var library else { return }
        let link = source.persistString
        library.items[link] = key
        for l in library.playlists.indices {
            for e in library.playlists[l].items.indices where library.playlists[l].items[e].source == link {
                library.playlists[l].items[e].duration = duration
                if Self.isPlaceholder(library.playlists[l].items[e].title, for: source) {
                    library.playlists[l].items[e].title = title
                }
            }
        }
        self.library = library
        write(library)
    }

    /// A title standing in for the real one: the link, the video ID or "YouTube <ID>".
    nonisolated static func isPlaceholder(_ title: String, for source: MediaSource) -> Bool {
        title.isEmpty || title.hasPrefix("http") || title.hasPrefix("YouTube ") || title == source.youtubeID
    }

    /// Keeps the length the phone measured, for progress (not sent back as a change by itself).
    func noteDuration(_ entryID: UUID, _ duration: Double) {
        guard var library, duration > 0 else { return }
        var changed = false
        for l in library.playlists.indices {
            for e in library.playlists[l].items.indices where library.playlists[l].items[e].id == entryID
                && library.playlists[l].items[e].duration == nil {
                library.playlists[l].items[e].duration = duration
                changed = true
            }
        }
        if changed { self.library = library }
    }

    @ObservationIgnored private var writes = 0

    private func write(_ library: PhoneFormat.Library) {
        guard let folder else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = folder.appendingPathComponent(PhoneFormat.libraryFile)
        let data: Data
        do { data = try encoder.encode(library) } catch { errorMessage = error.localizedDescription; return }
        // Written now, so a reload right after reads it; then touched through file coordination (off the main
        // thread, it may wait for iCloud), so iCloud Drive sees the change and uploads it at once.
        do { try data.write(to: url, options: .atomic) } catch { errorMessage = error.localizedDescription; return }
        fileDate = PhoneFormat.modificationDate(url)
        #if DEBUG
        print("library: written \(library.languages), \(library.edits?.count ?? 0) edits, pending \(pending.edits.count)/\(pending.changes.count)")
        #endif
        writes += 1
        let write = writes
        Task.detached {
            try? ICloud.write(data, to: url)
            let date = PhoneFormat.modificationDate(url)
            await MainActor.run { if self.writes == write { self.fileDate = date } }  // our own write, not news
        }
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// Files in iCloud Drive may be placeholders until downloaded.
enum ICloud {
    /// Written through file coordination, so iCloud Drive sees the change and uploads it at once.
    static func write(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError { throw error }
    }

    static func status(_ url: URL) -> URLUbiquitousItemDownloadingStatus? {
        var u = url
        u.removeAllCachedResourceValues()
        let values = try? u.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        guard values?.isUbiquitousItem == true else { return nil }
        return values?.ubiquitousItemDownloadingStatus
    }

    /// Asks for the file and waits (up to `timeout`) until it is on the device. Returns at once for local files.
    static func download(_ url: URL, timeout: Double = 120) async {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? url.resourceValues(forKeys: keys), values.isUbiquitousItem == true else { return }
        if values.ubiquitousItemDownloadingStatus == .current { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(for: .milliseconds(300))
            var u = url
            u.removeAllCachedResourceValues()
            if (try? u.resourceValues(forKeys: keys))?.ubiquitousItemDownloadingStatus == .current { return }
        }
    }
}
