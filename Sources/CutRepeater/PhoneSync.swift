import AppKit
import CryptoKit
import Foundation

/// File ▸ Sync with iPhone App (also when the app starts and quits): keeps an iCloud Drive folder in step with
/// the iPhone app, for every item in every playlist.
///
/// `~/Library/Mobile Documents/com~apple~CloudDocs/CutRepeater/` (`CUTREPEATER_PHONE_DIR` overrides it):
/// - `Items/<key>/` per item; the key is `yt-<video id>`, `pod-<episode id>` or `file-<SHA-256 of the path>`.
///   - `item.json`: source (`MediaSource.persistString`, a link for YouTube), title, length, language, media file
///   - `sidecar.json`: the item's `Sidecar`, with the modification time of the side that wrote it
///   - `words.json`: the subtitle words, so the phone builds the same sentence texts
///   - `envelope.bin`: the waveform levels and peaks (`EnvelopeCache` format without the samples)
///   - `media.<ext>`: only for podcasts and local files. YouTube is streamed on the phone; nothing is copied.
/// - `playlists.json`: categories, playlists and study statuses.
///
/// Per item the two sidecars are merged against the version both had at the last sync (kept on the Mac,
/// `PhoneSyncBase`): the boundaries and marks, and the position and mode, are each taken from the side that
/// changed them (the more recently saved side if both did). The Mac pushes the result when the phone's copy
/// differs (with fresh words, waveform and item info) and takes it when its own does. Statuses changed on the phone (`modified` after `exported`) are merged in. Playlists
/// belong to the Mac: an item folder no playlist refers to any more is pulled if newer, then removed.
/// Items never opened on the Mac have no boundaries yet and are left out.
enum PhoneSync {
    /// `--selftest-export <source> <folder>` writes here instead (never the real iCloud folder).
    nonisolated(unsafe) static var folderOverride: URL?

    static var folder: URL {
        if let folderOverride { return folderOverride }
        if let dir = ProcessInfo.processInfo.environment["CUTREPEATER_PHONE_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/CutRepeater", isDirectory: true)
    }

    static var libraryURL: URL { folder.appendingPathComponent("playlists.json") }

    static func key(for source: MediaSource) -> String { PhoneFormat.key(for: source) }

    static func itemDir(for source: MediaSource) -> URL {
        folder.appendingPathComponent("Items/\(key(for: source))", isDirectory: true)
    }

    typealias Item = PhoneFormat.Item
    typealias PhoneWord = PhoneFormat.Word
    typealias PhoneLibrary = PhoneFormat.Library

    // MARK: Sync

    struct Entry: Sendable {
        var source: MediaSource
        var title: String
        var duration: Double?
    }

    struct Report: Sendable {
        var pushed = 0, pulled = 0, removed = 0, notPrepared = 0, missing = 0, copiedMedia = 0
        var failed: [String] = []
        /// Items whose phone sidecar was taken (the open one is reopened).
        var pulledSources: [MediaSource] = []
        /// Items whose position (or mode) was taken from the phone.
        var placeSources: [MediaSource] = []
    }

    /// Brings every item in step. Runs off the main thread: copying media can take a while.
    /// `media: false` (when quitting) leaves media copies for the next sync.
    /// `light`: the automatic sync while the app runs — only the sidecar is pushed when the phone already has
    /// the item's words and info, and folders no playlist lists are left alone.
    static func sync(_ entries: [Entry], media: Bool, light: Bool = false) -> Report {
        var report = Report()
        var keys = Set<String>()
        for entry in entries {
            let key = key(for: entry.source)
            guard keys.insert(key).inserted else { continue }
            do {
                try sync(entry, media: media, light: light, report: &report)
            } catch {
                report.failed.append("\(entry.title): \(error.localizedDescription)")
            }
        }
        if !light { removeUnlisted(keeping: keys, report: &report) }
        return report
    }

    private static func sync(_ entry: Entry, media: Bool, light: Bool, report: inout Report) throws {
        let source = entry.source
        if source.isMissing { report.missing += 1; return }
        adoptPhoneMedia(source)
        let dir = itemDir(for: source)
        let phoneURL = dir.appendingPathComponent("sidecar.json")
        let phoneHasItem = FileManager.default.fileExists(atPath: dir.appendingPathComponent("item.json").path)
        let phone = phoneHasItem ? readSidecar(phoneURL) : nil
        guard let local = SidecarStore.load(for: source) else {
            // Never opened on the Mac: only what the phone has (if anything) can be taken.
            if phone != nil, importSidecar(for: source) {
                report.pulled += 1
                report.pulledSources.append(source)
                saveBase(phone!, for: source)
            } else {
                report.notPrepared += 1
            }
            return
        }
        guard let phone else {
            if try push(entry, media: media) { report.copiedMedia += 1 }
            report.pushed += 1
            saveBase(local, for: source)
            return
        }
        let result = Sidecar.merge(base: base(for: source), local: local, localDate: modificationDate(source.sidecarURL) ?? .distantPast,
                                   other: phone, otherDate: modificationDate(phoneURL) ?? .distantPast)
        let merged = result.merged
        if !merged.sameContent(local) {
            try SidecarStore.save(merged, for: source)
            report.pulled += 1
            // The open item is reopened only for new boundaries or marks, not for a position alone.
            if result.tookStructure { report.pulledSources.append(source) }
            if result.tookPlace { report.placeSources.append(source) }
        }
        // The position goes too (as often as the watch runs): the phone keeps its own newer structure if this
        // lands on top of an edit iCloud has not brought here yet (`earlierStructures` there).
        if !merged.sameContent(phone) {
            if light, FileManager.default.fileExists(atPath: dir.appendingPathComponent("words.json").path) {
                try pushSidecar(source)
            } else if try push(entry, media: media) {
                report.copiedMedia += 1
            }
            report.pushed += 1
        } else if !light {
            if media { report.copiedMedia += try copyMedia(source, into: dir).copied ? 1 : 0 }
            try writeEnvelopeIfMissing(source, into: dir)  // analysed on the Mac since
        }
        saveBase(merged, for: source)
    }

    /// An item being deleted: its phone folder and its sync base go.
    static func forget(_ source: MediaSource) {
        try? FileManager.default.removeItem(at: itemDir(for: source))
        try? FileManager.default.removeItem(at: baseDir.appendingPathComponent(key(for: source) + ".json"))
    }

    // MARK: The version both sides had at the last sync

    /// `~/Library/Application Support/CutRepeater/PhoneSyncBase/<folder>/<key>.json`, per sync folder
    /// (so a test folder never mixes with the real one).
    private static var baseDir: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let digest = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return support.appendingPathComponent("CutRepeater/PhoneSyncBase/\(digest)", isDirectory: true)
    }

    private static func base(for source: MediaSource) -> Sidecar? {
        readSidecar(baseDir.appendingPathComponent(key(for: source) + ".json"))
    }

    private static func saveBase(_ sidecar: Sidecar, for source: MediaSource) {
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(sidecar).write(to: baseDir.appendingPathComponent(key(for: source) + ".json"), options: .atomic)
    }

    private static func readSidecar(_ url: URL) -> Sidecar? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Sidecar.self, from: $0) }
    }

    /// Before an item is opened: takes what the phone changed since the last sync (as a sync would, without
    /// writing the phone's copy). Returns true when the Mac's sidecar changed.
    @discardableResult
    static func pullPhoneChanges(for source: MediaSource) -> Bool {
        let phoneURL = itemDir(for: source).appendingPathComponent("sidecar.json")
        guard let phone = readSidecar(phoneURL) else { return false }
        guard let local = SidecarStore.load(for: source) else { return importSidecar(for: source) }
        let merged = Sidecar.merge(base: base(for: source), local: local, localDate: modificationDate(source.sidecarURL) ?? .distantPast,
                                   other: phone, otherDate: modificationDate(phoneURL) ?? .distantPast).merged
        guard !merged.sameContent(local) else { return false }
        return (try? SidecarStore.save(merged, for: source)) != nil
    }

    /// The waveform without its 8 kHz samples: the phone draws levels and peaks only (1/40 of the size).
    /// Returns the length it covers.
    @discardableResult
    private static func writeEnvelope(_ source: MediaSource, into dir: URL) throws -> Double? {
        guard let cached = EnvelopeCache.fileURL(for: source),
              let data = try? Data(contentsOf: cached, options: .mappedIfSafe),
              let env = EnvelopeCache.decode(data, samples: false) else { return nil }
        try EnvelopeCache.encode(env).write(to: dir.appendingPathComponent("envelope.bin"), options: .atomic)
        return Double(env.count) * Envelope.hop
    }

    private static func writeEnvelopeIfMissing(_ source: MediaSource, into dir: URL) throws {
        guard !FileManager.default.fileExists(atPath: dir.appendingPathComponent("envelope.bin").path) else { return }
        try writeEnvelope(source, into: dir)
    }

    /// A podcast the phone prepared (and downloaded) itself, not downloaded on the Mac: the Mac takes the phone's
    /// copy as its own (`Podcasts/<episode>/audio.<ext>` and `episode.json`), so both play the same audio. Another
    /// download could carry other ads and a different length, and the boundaries would not fit it.
    @discardableResult
    static func adoptPhoneMedia(_ source: MediaSource) -> Bool {
        guard case .podcast(let show, let episode) = source, PodcastService.local(episodeID: episode) == nil else { return false }
        let fm = FileManager.default
        let dir = itemDir(for: source)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("item.json")),
              let item = try? decoder.decode(Item.self, from: data), let name = item.media,
              fm.fileExists(atPath: dir.appendingPathComponent(name).path) else { return false }
        let target = MediaSource.podcastDir(episode)
        let ext = (name as NSString).pathExtension
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try? fm.removeItem(at: target.appendingPathComponent("audio.\(ext)"))
            try fm.copyItem(at: dir.appendingPathComponent(name), to: target.appendingPathComponent("audio.\(ext)"))
            let info = PodcastEpisode(showID: show, episodeID: episode, title: item.title, show: "", duration: item.duration,
                                      audioURL: target.appendingPathComponent("audio.\(ext)"), releaseDate: nil)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(info).write(to: target.appendingPathComponent("episode.json"), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Only the sidecar, keeping the Mac's modification time.
    private static func pushSidecar(_ source: MediaSource) throws {
        let phoneSidecar = itemDir(for: source).appendingPathComponent("sidecar.json")
        try replace(phoneSidecar, with: source.sidecarURL)
        try FileManager.default.setAttributes([.modificationDate: modificationDate(source.sidecarURL) ?? Date()], ofItemAtPath: phoneSidecar.path)
    }

    /// Items whose phone sidecar changed since `seen` (modification times by key), and the open item when its
    /// boundaries or marks on the Mac differ from the last synced version. Cheap: file times and two small reads.
    static func changedEntries(_ entries: [Entry], seen: [String: Date], open: MediaSource?) -> [Entry] {
        var keys = Set<String>()
        return entries.filter { entry in
            let key = key(for: entry.source)
            guard keys.insert(key).inserted else { return false }
            let phoneDate = modificationDate(itemDir(for: entry.source).appendingPathComponent("sidecar.json"))
            if let phoneDate, let last = seen[key], phoneDate != last { return true }
            // Opened on the Mac (it has sentences now) but not sent yet, e.g. added on the phone.
            if !isExported(entry.source), !entry.source.isMissing,
               FileManager.default.fileExists(atPath: entry.source.sidecarURL.path) { return true }
            // The open item: new boundaries or marks, or a new position (it plays, or was moved).
            if entry.source == open, let local = SidecarStore.load(for: entry.source), let base = base(for: entry.source),
               !local.sameContent(base) {
                return true
            }
            return false
        }
    }

    /// The phone sidecars' modification times now, by key (what `changedEntries` compares against).
    static func phoneDates(_ entries: [Entry]) -> [String: Date] {
        var dates: [String: Date] = [:]
        for entry in entries {
            dates[key(for: entry.source)] = modificationDate(itemDir(for: entry.source).appendingPathComponent("sidecar.json"))
        }
        return dates
    }

    /// Writes the item folder from the Mac's data. Returns true when media was copied.
    @discardableResult
    static func push(_ entry: Entry, media: Bool) throws -> Bool {
        let source = entry.source
        guard let sidecar = SidecarStore.load(for: source) else { return false }
        let fm = FileManager.default
        let dir = itemDir(for: source)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // Sidecar, keeping the Mac's modification time so the two can be compared next time.
        let phoneSidecar = dir.appendingPathComponent("sidecar.json")
        try replace(phoneSidecar, with: source.sidecarURL)
        try fm.setAttributes([.modificationDate: modificationDate(source.sidecarURL) ?? Date()], ofItemAtPath: phoneSidecar.path)

        var subs = words(for: source, sidecar: sidecar)
        let wordsURL = dir.appendingPathComponent("words.json")
        let theirs = (try? Data(contentsOf: dir.appendingPathComponent("item.json"))).flatMap { try? decoder.decode(Item.self, from: $0) }
        if subs.words.isEmpty, let theirs, let data = try? Data(contentsOf: wordsURL),
           let words = try? JSONDecoder().decode([PhoneWord].self, from: data), !words.isEmpty {
            // Prepared on the phone from YouTube captions the Mac has not fetched: keep the phone's words.
            subs = (words.map(\.timedWord), theirs.language, theirs.separator)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(subs.words.map(PhoneWord.init)).write(to: wordsURL, options: .atomic)
        }

        let envelopeDuration = try writeEnvelope(source, into: dir)

        let copy = media ? try copyMedia(source, into: dir) : (name: mediaName(source) ?? theirs?.media, copied: false)
        let item = Item(source: source.persistString, title: entry.title,
                        duration: entry.duration ?? envelopeDuration ?? subs.words.last?.end ?? 0, language: subs.language,
                        separator: subs.separator,
                        subtitleSource: sidecar.subtitleSource ?? theirs?.subtitleSource ?? (subs.words.isEmpty ? nil : "srt"),
                        media: copy.name, hasVideo: source.fileURL.map { videoExtensions.contains($0.pathExtension.lowercased()) } ?? false,
                        exported: Date())
        let pretty = JSONEncoder()
        pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
        pretty.dateEncodingStrategy = .iso8601
        try pretty.encode(item).write(to: dir.appendingPathComponent("item.json"), options: .atomic)
        return copy.copied
    }

    /// The media file a podcast or local file is copied from, nil for YouTube.
    private static func mediaFile(_ source: MediaSource) -> URL? {
        switch source {
        case .youtube: nil
        case .podcast(_, let episode): PodcastService.local(episodeID: episode)?.audioURL
        case .file(let url): url
        }
    }

    private static func mediaName(_ source: MediaSource) -> String? {
        mediaFile(source).map { "media." + $0.pathExtension.lowercased() }
    }

    /// Copies the media in if it is not there yet (or changed), and drops copies under another extension.
    private static func copyMedia(_ source: MediaSource, into dir: URL) throws -> (name: String?, copied: Bool) {
        let fm = FileManager.default
        let name = mediaName(source)
        guard let name, let file = mediaFile(source), fm.fileExists(atPath: file.path) else {
            // No copy on the Mac: keep whatever the phone has (it downloads podcasts it prepares itself).
            let theirs = (try? fm.contentsOfDirectory(atPath: dir.path))?.first { $0.hasPrefix("media.") }
            return (theirs, false)
        }
        let copied = try copyIfChanged(file, to: dir.appendingPathComponent(name))
        for old in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where old.hasPrefix("media.") && old != name {
            try? fm.removeItem(at: dir.appendingPathComponent(old))
        }
        return (name, copied)
    }

    /// Item folders no playlist refers to: their phone changes are taken first, then the folder goes.
    private static func removeUnlisted(keeping keys: Set<String>, report: inout Report) {
        let fm = FileManager.default
        let items = folder.appendingPathComponent(PhoneFormat.itemsFolder, isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: items.path)) ?? [] where !keys.contains(name) && !name.hasPrefix(".") {
            let dir = items.appendingPathComponent(name, isDirectory: true)
            if let data = try? Data(contentsOf: dir.appendingPathComponent("item.json")),
               let item = try? decoder.decode(Item.self, from: data),
               let source = MediaSource(string: item.source),
               pullPhoneChanges(for: source) {
                report.pulled += 1
            }
            if (try? fm.removeItem(at: dir)) != nil { report.removed += 1 }
        }
    }

    /// Formats AVPlayer on iOS plays as video.
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov"]

    /// Every item in every playlist (the first title wins for an item listed twice).
    @MainActor
    static var playlistEntries: [Entry] {
        PlaylistStore.shared.playlists.flatMap(\.items).compactMap { entry in
            entry.mediaSource.map { Entry(source: $0, title: entry.title, duration: entry.duration) }
        }
    }

    /// Writes `playlists.json`. Statuses changed on the phone are merged in first (`importLibrary`).
    @MainActor
    static func exportLibrary() throws {
        _ = importLibrary()
        let store = PlaylistStore.shared
        var items: [String: String] = [:]
        for list in store.playlists {
            for entry in list.items {
                if let source = entry.mediaSource, isExported(source) { items[entry.source] = key(for: source) }
            }
        }
        var library = PhoneLibrary(exported: Date(), languages: store.languages, playlists: store.playlists, items: items)
        if !PlaylistImport.pending.isEmpty { library.requests = PlaylistImport.pending }  // until they are done
        library.applied = UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try encoder.encode(library)
        // Through file coordination, so iCloud Drive uploads it at once.
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: libraryURL, options: .forReplacing, error: &coordinationError) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError { throw error }
        resolveConflicts()
    }

    static func isExported(_ source: MediaSource) -> Bool {
        FileManager.default.fileExists(atPath: itemDir(for: source).appendingPathComponent("item.json").path)
    }

    /// Synced before: automatic syncs (start, quit) only run once the folder exists.
    static var isSetUp: Bool { FileManager.default.fileExists(atPath: libraryURL.path) }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: Import

    /// Puts the phone's `sidecar.json` in place of the Mac's, keeping its time. Returns true when it was taken.
    @discardableResult
    static func importSidecar(for source: MediaSource) -> Bool {
        let phone = itemDir(for: source).appendingPathComponent("sidecar.json")
        guard let phoneDate = modificationDate(phone),
              let data = try? Data(contentsOf: phone),
              (try? JSONDecoder().decode(Sidecar.self, from: data)) != nil else { return false }
        let local = source.sidecarURL
        do {
            try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: local, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: phoneDate], ofItemAtPath: local.path)
            return true
        } catch {
            return false
        }
    }

    /// Merges the study statuses the phone changed and the items it added to or removed from playlists.
    /// Returns how many items changed.
    @MainActor
    @discardableResult
    static func importLibrary() -> Int {
        var count = importOutbox()
        // From before `phone.json`: iCloud keeps a version both sides wrote at about the same time as a conflict, out of sight of the file:
        // the edits and list changes the phone made in it are taken too (each once, by ID), its statuses are not
        // (older than the file's). The conflicts are marked resolved when the file is written (`exportLibrary`).
        let applied = Set(UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey) ?? [])
        for var library in conflictLibraries() where (library.modified ?? .distantPast) > library.exported {
            library.edits = library.edits?.filter { !applied.contains($0.id.uuidString) }
            library.changes = library.changes?.filter { $0.id.map { !applied.contains($0.uuidString) } ?? false }
            count += take(library, statuses: false)
        }
        guard let library = readLibrary(), let modified = library.modified, modified > library.exported else { return count }
        return count + take(library, statuses: true)
    }

    static var outboxURL: URL { folder.appendingPathComponent(PhoneFormat.outboxFile) }

    /// What the phone changed (`phone.json`, written only there): each edit, list change, status and request taken
    /// once, by ID, and confirmed in the next `playlists.json` (`applied`), after which the phone stops sending it.
    @MainActor
    static func importOutbox() -> Int {
        var data: Data?
        NSFileCoordinator().coordinate(readingItemAt: outboxURL, options: [], error: nil) { url in
            data = try? Data(contentsOf: url)
        }
        guard let data, let outbox = try? decoder.decode(PhoneFormat.Outbox.self, from: data) else { return 0 }
        let done = Set(UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey) ?? [])
        let statuses = outbox.statuses.filter { !done.contains($0.id.uuidString) }
        let requests = outbox.requests.filter { $0.id.map { !done.contains($0.uuidString) } ?? false }
        var library = PhoneLibrary(exported: .distantPast, languages: [], playlists: [], items: [:])
        library.edits = outbox.edits.filter { !done.contains($0.id.uuidString) }
        library.changes = outbox.changes.filter { $0.id.map { !done.contains($0.uuidString) } ?? false }
        library.requests = requests
        var count = take(library, statuses: false)
        // Statuses in the order they were set: the last one for an entry wins.
        var latest: [UUID: PlaylistStore.StudyStatus?] = [:]
        for status in statuses { latest[status.entry] = status.status }
        count += PlaylistStore.shared.mergeStatuses(latest)
        // Edits and changes were recorded as they were applied (`take`).
        var applied = UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey) ?? []
        applied += statuses.map(\.id.uuidString) + requests.compactMap { $0.id?.uuidString }
        UserDefaults.standard.set(Array(applied.suffix(PlaylistStore.appliedLimit)), forKey: PlaylistStore.appliedEditsKey)
        // Confirmation is news for the phone even when nothing changed here.
        if !statuses.isEmpty || !requests.isEmpty || !(library.edits ?? []).isEmpty || !(library.changes ?? []).isEmpty {
            count = max(count, 1)
        }
        return count
    }

    @MainActor
    private static func take(_ library: PhoneLibrary, statuses takesStatuses: Bool) -> Int {
        // List changes first: a status set on an item the phone just added then lands on it.
        // Categories and playlists first: items the phone added may go into a playlist it made.
        let edited = PlaylistStore.shared.applyPhoneEdits(library.edits ?? [])
        // Items deleted on the phone: their files go here too, once per request.
        var applied = UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey) ?? []
        let deletes = (library.changes ?? []).filter { $0.kind == .delete && !applied.contains($0.id?.uuidString ?? "") }
        if !deletes.isEmpty {
            applied += deletes.compactMap { $0.id?.uuidString }
            UserDefaults.standard.set(Array(applied.suffix(PlaylistStore.appliedLimit)), forKey: PlaylistStore.appliedEditsKey)
            MediaIndex.shared.delete(deletes.compactMap { $0.entry.mediaSource }, exportToPhone: false)  // written by the caller
        }
        let listed = edited + PlaylistStore.shared.applyPhoneChanges(library.changes ?? [])
        // Every change taken (adds and removes too), so the phone stops sending it again.
        var taken = UserDefaults.standard.stringArray(forKey: PlaylistStore.appliedEditsKey) ?? []
        let ids = (library.changes ?? []).compactMap { $0.id?.uuidString }.filter { !taken.contains($0) }
        if !ids.isEmpty {
            taken += ids
            UserDefaults.standard.set(Array(taken.suffix(PlaylistStore.appliedLimit)), forKey: PlaylistStore.appliedEditsKey)
        }
        PlaylistImport.take(library.requests ?? [])
        guard takesStatuses else { return listed }
        var statuses: [UUID: PlaylistStore.StudyStatus?] = [:]
        for list in library.playlists { for entry in list.items { statuses[entry.id] = entry.status } }
        return listed + PlaylistStore.shared.mergeStatuses(statuses)
    }

    /// Versions of `playlists.json` iCloud kept as conflicts, oldest first.
    static func conflictLibraries() -> [PhoneLibrary] {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: libraryURL) ?? [])
            .sorted { ($0.modificationDate ?? .distantPast) < ($1.modificationDate ?? .distantPast) }
            .compactMap { version in (try? Data(contentsOf: version.url)).flatMap { try? decoder.decode(PhoneLibrary.self, from: $0) } }
    }

    /// After the file was written with what the conflicts held: they are done.
    static func resolveConflicts() {
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: libraryURL) ?? [] { version.isResolved = true }
    }

    /// A conflict does not change the file's time, so the watch looks for one too.
    static var hasConflicts: Bool {
        !(NSFileVersion.unresolvedConflictVersionsOfItem(at: libraryURL) ?? []).isEmpty
    }

    static func readLibrary() -> PhoneLibrary? {
        var data: Data?
        NSFileCoordinator().coordinate(readingItemAt: libraryURL, options: [], error: nil) { url in
            data = try? Data(contentsOf: url)
        }
        guard let data else { return nil }
        return try? decoder.decode(PhoneLibrary.self, from: data)
    }

    // MARK: Subtitle words

    /// The words the item's sentences were made from, read from the caches the Mac keeps
    /// (YouTube json3, Whisper output, the .srt next to a file).
    static func words(for source: MediaSource, sidecar: Sidecar?) -> (words: [TimedWord], language: String?, separator: String) {
        func result(_ words: [TimedWord], _ language: String?) -> ([TimedWord], String?, String) {
            (words, language, SentenceSegmenter.joinsWithoutSpaces(language) ? "" : " ")
        }
        switch source {
        case .file(let url):
            guard let subs = Subtitles.load(for: url) else { return ([], nil, " ") }
            let timed = subs.timedWords()
            return (timed.words, nil, timed.separator)
        case .podcast(_, let episode):
            let dir = MediaSource.podcastDir(episode)
            return result(WhisperService.cached(dir) ?? [], WhisperService.language(dir))
        case .youtube(let id):
            let dir = MediaSource.youtubeDir(id)
            let tag = sidecar?.subtitleSource ?? ""
            if tag.hasPrefix("whisper") || tag.isEmpty, let words = WhisperService.cached(dir) {
                return result(words, WhisperService.language(dir))
            }
            let parts = tag.split(separator: ":", maxSplits: 1).map(String.init)
            let stems = parts.first == "auto" ? ["auto"] : parts.first == "youtube" ? ["subs"] : ["subs", "auto"]
            let language = parts.count == 2 ? parts[1] : nil
            let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for stem in stems {
                let keys = files.filter { $0.hasPrefix(stem + ".") && $0.hasSuffix(".json3") }
                    .map { String($0.dropFirst(stem.count + 1).dropLast(".json3".count)) }
                    .filter { language == nil || YouTubeService.baseLanguage($0) == language }
                    .sorted { $0.hasSuffix("-orig") && !$1.hasSuffix("-orig") }
                for key in keys {
                    guard let data = try? Data(contentsOf: dir.appendingPathComponent("\(stem).\(key).json3")) else { continue }
                    let words = SentenceSegmenter.parseJSON3(data)
                    if !words.isEmpty { return result(words, language ?? YouTubeService.baseLanguage(key)) }
                }
            }
            return ([], language, " ")
        }
    }

    // MARK: Helpers

    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func replace(_ target: URL, with source: URL) throws {
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }

    /// Copies unless the target already has the same size and is not older. Returns true when it copied.
    private static func copyIfChanged(_ source: URL, to target: URL) throws -> Bool {
        let fm = FileManager.default
        if let s = try? fm.attributesOfItem(atPath: source.path), let t = try? fm.attributesOfItem(atPath: target.path),
           (s[.size] as? NSNumber) == (t[.size] as? NSNumber),
           let sd = s[.modificationDate] as? Date, let td = t[.modificationDate] as? Date, td >= sd {
            return false
        }
        try replace(target, with: source)
        return true
    }
}

// MARK: - Self test

extension PhoneSync {
    static var isExportTest: Bool {
        CommandLine.arguments.contains("--selftest-export") || CommandLine.arguments.contains("--selftest-sync")
    }

    /// `CutRepeater --selftest-sync <folder> <source>...`: syncs just those items with a scratch folder (no
    /// playlists, so the user's own are not touched) and prints the report.
    static func syncOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-sync"), args.count > i + 2 else { return false }
        folderOverride = URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath, isDirectory: true)
        let entries = args[(i + 2)...].map { arg in
            Entry(source: MediaSource(string: arg) ?? .file(URL(fileURLWithPath: arg)), title: arg, duration: nil)
        }
        NSApp.windows.forEach { $0.orderOut(nil) }
        let r = sync(entries, media: true)
        print("pushed \(r.pushed) pulled \(r.pulled) removed \(r.removed) notPrepared \(r.notPrepared) missing \(r.missing) media \(r.copiedMedia)")
        r.failed.forEach { print("failed:", $0) }
        fflush(stdout)
        exit(r.failed.isEmpty ? 0 : 1)
    }

    /// `CutRepeater --selftest-export <file | YouTube | podcast link> <folder>`: exports one item into a scratch
    /// folder, prints what was written and checks it reads back. Returns false when not asked to.
    static func exportOnly() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-export"), args.count > i + 2 else { return false }
        let arg = args[i + 1]
        let source = MediaSource(string: arg) ?? .file(URL(fileURLWithPath: arg))
        folderOverride = URL(fileURLWithPath: (args[i + 2] as NSString).expandingTildeInPath, isDirectory: true)
        NSApp.windows.forEach { $0.orderOut(nil) }
        var status: Int32 = 0
        do {
            guard SidecarStore.load(for: source) != nil else { print("not prepared (never opened)"); exit(1) }
            let copied = try push(Entry(source: source, title: arg, duration: nil), media: true)
            print("pushed, media copied:", copied)
            let dir = itemDir(for: source)
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where !name.hasPrefix(".") {
                let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.size] as? NSNumber
                print("  \(name)  \(size?.intValue ?? 0) bytes")
            }
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let item = try decoder.decode(Item.self, from: Data(contentsOf: dir.appendingPathComponent("item.json")))
                let words = try JSONDecoder().decode([PhoneWord].self, from: Data(contentsOf: dir.appendingPathComponent("words.json")))
                let sidecar = try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: dir.appendingPathComponent("sidecar.json")))
                let env = (try? Data(contentsOf: dir.appendingPathComponent("envelope.bin"))).flatMap { EnvelopeCache.decode($0) }
                print("item:", item.source, "|", String(format: "%.1fs", item.duration), "| language", item.language ?? "?",
                      "| subtitles", item.subtitleSource ?? "none", "| media", item.media ?? "none (streamed)")
                print("words:", words.count, words.prefix(8).map(\.text).joined(separator: item.separator))
                print("sidecar:", sidecar.cuts.count, "cuts,", sidecar.bookmarked?.filter { $0 }.count ?? 0, "bookmarks")
                print("envelope:", env.map { "\($0.count) frames" } ?? "none")
                if case .youtube = source, item.media != nil { print("FAIL: YouTube item has media"); status = 1 }
                if !source.isOnline || source.isPodcast, item.media == nil { print("FAIL: no media"); status = 1 }
            }
        } catch {
            print("error:", error)
            status = 1
        }
        fflush(stdout)
        exit(status)
    }
}

// MARK: - Menu actions

extension ProjectModel {
    /// File ▸ Sync with iPhone App, and the automatic sync when the app starts (`quiet`: no message unless
    /// something happened or failed).
    func syncWithPhone(quiet: Bool = false) {
        guard !phoneSyncing else { return }
        if quiet && !PhoneSync.isSetUp { return }
        phoneSyncing = true
        flushSave()
        if !quiet { infoMessage = tr("아이폰과 동기화하는 중…", "Syncing with iPhone…") }
        // The phone's list changes first: an item it added (and perhaps prepared itself) must be listed, or its
        // folder would be cleaned up as unlisted.
        let earlyStatuses = PhoneSync.importLibrary()
        let entries = PhoneSync.playlistEntries
        Task {
            var report = await Task.detached(priority: quiet ? .utility : .userInitiated) {
                PhoneSync.sync(entries, media: true)
            }.value
            let statuses = earlyStatuses + PhoneSync.importLibrary()
            do { try PhoneSync.exportLibrary() } catch { report.failed.append("playlists.json: \(error.localizedDescription)") }
            phoneSyncing = false
            phoneSeen = PhoneSync.phoneDates(entries)
            startPhoneWatch()
            followPhonePosition(report)
            if let source, report.pulledSources.contains(source) {
                takeSidecarFromDisk()  // the phone's boundaries and marks
            } else {
                flushSave()  // what was not saved during the sync
            }
            showSyncReport(report, statuses: statuses, quiet: quiet)
        }
    }

    /// While the app runs (once synced before): every few seconds, items the phone changed and the open item's
    /// new boundaries or marks are synced on their own (sidecars only), so neither side has to ask.
    func startPhoneWatch() {
        guard phoneWatch == nil, PhoneSync.isSetUp, !PhoneSync.isExportTest else { return }
        phoneWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self else { return }
                await self.syncChangedItems()
            }
        }
    }

    private func syncChangedItems() async {
        guard !phoneSyncing, PhoneSync.isSetUp else { return }
        if playback.isPlaying { flushSave() }  // the position now, to send
        // Statuses and list changes made on the phone (`playlists.json` rewritten there).
        let libraryDate = PhoneSync.modificationDate(PhoneSync.libraryURL)
        let conflicts = PhoneSync.hasConflicts
        if libraryDate != phoneLibrarySeen || conflicts {
            if phoneLibrarySeen != nil, PhoneSync.importLibrary() > 0 {
                try? PhoneSync.exportLibrary()
                infoMessage = tr("아이폰과 동기화 완료", "Synced with iPhone")
            } else if conflicts {
                PhoneSync.resolveConflicts()  // nothing new in them
            }
            phoneLibrarySeen = PhoneSync.modificationDate(PhoneSync.libraryURL)
        }
        // What the phone changed since (`phone.json`): taken, and confirmed in `playlists.json`.
        try? FileManager.default.startDownloadingUbiquitousItem(at: PhoneSync.outboxURL)
        let outboxDate = PhoneSync.modificationDate(PhoneSync.outboxURL)
        if outboxDate != phoneOutboxSeen {
            if outboxDate != nil, PhoneSync.importLibrary() > 0 {
                try? PhoneSync.exportLibrary()
                infoMessage = tr("아이폰과 동기화 완료", "Synced with iPhone")
            }
            phoneOutboxSeen = outboxDate
            phoneLibrarySeen = PhoneSync.modificationDate(PhoneSync.libraryURL)
        }
        // Playlists changed here (items added or removed, lists made or renamed, statuses): written for the phone.
        if PlaylistStore.shared.revision != phoneListRevision {
            if phoneListRevision >= 0 { try? PhoneSync.exportLibrary() }
            phoneListRevision = PlaylistStore.shared.revision
            phoneLibrarySeen = PhoneSync.modificationDate(PhoneSync.libraryURL)
        }
        let entries = PhoneSync.playlistEntries
        let open = source
        let seen = phoneSeen
        let changed = await Task.detached(priority: .utility) {
            PhoneSync.changedEntries(entries, seen: seen, open: open)
        }.value
        phoneSeen.merge(PhoneSync.phoneDates(entries.filter { phoneSeen[PhoneSync.key(for: $0.source)] == nil })) { a, _ in a }
        guard !changed.isEmpty, !phoneSyncing else { return }
        phoneSyncing = true
        flushSave()
        let new = changed.filter { !PhoneSync.isExported($0.source) }
        // New items get their media too (a podcast added on the phone), so they can be played there.
        let report = await Task.detached(priority: .utility) { () -> PhoneSync.Report in
            var report = PhoneSync.sync(changed.filter { PhoneSync.isExported($0.source) }, media: false, light: true)
            let first = PhoneSync.sync(new, media: true, light: true)
            report.pushed += first.pushed
            report.failed += first.failed
            report.placeSources += first.placeSources
            return report
        }.value
        if !new.isEmpty {
            try? PhoneSync.exportLibrary()  // the phone sees them as sent
            phoneLibrarySeen = PhoneSync.modificationDate(PhoneSync.libraryURL)
        }
        phoneSyncing = false
        phoneSeen.merge(PhoneSync.phoneDates(changed)) { _, b in b }
        followPhonePosition(report)
        if let source, report.pulledSources.contains(source) {
            takeSidecarFromDisk()
            infoMessage = tr("아이폰과 동기화 완료", "Synced with iPhone")
        } else {
            flushSave()
            if !report.pulledSources.isEmpty {
                infoMessage = tr("아이폰과 동기화 완료", "Synced with iPhone")
            }
        }
        if !report.failed.isEmpty { errorMessage = report.failed.joined(separator: "\n") }
    }

    /// The open item was played on to another position on the phone: while it is paused here, the playhead goes
    /// there too (otherwise the next save here would send the old position back).
    private func followPhonePosition(_ report: PhoneSync.Report) {
        guard let source, report.placeSources.contains(source), !playback.isPlaying,
              let saved = SidecarStore.load(for: source), let position = saved.position,
              abs(position - playback.currentTime) > 0.5 else { return }
        playback.seek(to: position)
        if repeatMode != saved.repeatMode { repeatMode = saved.repeatMode }
    }

    /// When the app quits: boundaries, marks and statuses only (media waits for the next sync), right away.
    func syncWithPhoneAtQuit() {
        guard PhoneSync.isSetUp, !PhoneSync.isExportTest else { return }
        phoneWatch?.cancel()
        // A sync still running (the watch's) finishes first: its result comes back on the main thread.
        let deadline = Date().addingTimeInterval(5)
        while phoneSyncing, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        phoneSyncing = false
        flushSave()
        PhoneSync.importLibrary()
        _ = PhoneSync.sync(PhoneSync.playlistEntries, media: false)
        try? PhoneSync.exportLibrary()
    }

    private func showSyncReport(_ r: PhoneSync.Report, statuses: Int, quiet: Bool) {
        var parts: [String] = []
        if r.pushed > 0 { parts.append(tr("보냄 \(r.pushed)", "sent \(r.pushed)")) }
        if r.pulled > 0 { parts.append(tr("받음 \(r.pulled)", "received \(r.pulled)")) }
        if statuses > 0 { parts.append(tr("학습 상태 \(statuses)", "statuses \(statuses)")) }
        if r.copiedMedia > 0 { parts.append(tr("미디어 복사 \(r.copiedMedia)", "media copied \(r.copiedMedia)")) }
        if r.removed > 0 { parts.append(tr("정리 \(r.removed)", "removed \(r.removed)")) }
        var lines = [parts.isEmpty ? tr("아이폰과 동기화했습니다(바뀐 것 없음).", "Synced with iPhone (nothing changed).")
                                   : tr("아이폰과 동기화했습니다: ", "Synced with iPhone: ") + parts.joined(separator: ", ") + "."]
        if r.notPrepared > 0 {
            lines.append(tr("\(r.notPrepared)개는 맥에서 한 번도 열지 않아 빠졌습니다(열어서 문장을 나누면 다음 동기화 때 갑니다).",
                            "\(r.notPrepared) never opened on the Mac, left out (open them once to include them)."))
        }
        if r.missing > 0 { lines.append(tr("\(r.missing)개는 파일이 없습니다.", "\(r.missing) file(s) missing.")) }
        if !r.failed.isEmpty {
            errorMessage = (lines + r.failed).joined(separator: "\n")
            if !quiet { infoMessage = nil }
        } else if !quiet || !parts.isEmpty {
            infoMessage = lines.joined(separator: " ")
        }
    }
}
