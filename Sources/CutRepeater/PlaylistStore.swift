import Foundation
import SwiftUI
import Observation

/// Named lists of files, YouTube videos and podcast episodes to study in order, kept in
/// UserDefaults `playlists`; the one in use is `activePlaylist`. Continuous mode plays on into the
/// next item; in repeat mode the sentence keys cross into the neighbouring item (`ProjectModel`).
@Observable
@MainActor
final class PlaylistStore {
    struct Entry: Codable, Hashable, Identifiable {
        var id = UUID()
        /// `MediaSource.persistString`.
        var source: String
        var title: String
        /// Seconds, known once the item has been opened (nil before; older lists have none).
        var duration: Double?
        /// Chosen from the item's context menu; nil = not started.
        var status: StudyStatus?

        var mediaSource: MediaSource? { MediaSource(string: source) }
        var studyStatus: StudyStatus { status ?? .notStarted }
    }

    /// How far the study of an item has got, set by hand in the playlist window.
    enum StudyStatus: String, Codable, CaseIterable, Identifiable {
        case notStarted, studying, done
        var id: String { rawValue }
        var title: String {
            switch self {
            case .notStarted: tr("학습 전", "Not Started")
            case .studying: tr("학습 중", "Studying")
            case .done: tr("학습 완료", "Done")
            }
        }
        var systemImage: String {
            switch self {
            case .notStarted: "circle"
            case .studying: "circle.lefthalf.filled"
            case .done: "checkmark.circle.fill"
            }
        }
        var color: Color {
            switch self {
            case .notStarted: .secondary
            case .studying: .orange
            case .done: .green
            }
        }
    }

    struct Playlist: Codable, Hashable, Identifiable {
        var id = UUID()
        var name: String
        var items: [Entry] = []
        /// The category it belongs to (English, 日本語, Music…). Every playlist has one, like a file
        /// in a folder; saved as `language` (older lists without one join the first category).
        var language: String?
    }

    static let shared = PlaylistStore()
    static let key = "playlists"
    static let activeKey = "activePlaylist"
    static let languagesKey = "playlistLanguages"
    /// IDs of the iPhone's category / playlist edits already applied (`applyPhoneEdits`).
    static let appliedEditsKey = "phoneEditsApplied"
    /// The phone keeps sending what it has not seen confirmed: enough IDs that one is not dropped before it is seen.
    static let appliedLimit = 1000

    /// The playlist window's left column (UserDefaults `playlistLanguages`).
    private(set) var languages: [String] = [] {
        didSet { UserDefaults.standard.set(languages, forKey: Self.languagesKey) }
    }

    private(set) var playlists: [Playlist] = []
    var activeID: UUID {
        didSet { UserDefaults.standard.set(activeID.uuidString, forKey: Self.activeKey) }
    }

    private init() {
        var lists = [Playlist(name: Self.defaultName(1))]
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Playlist].self, from: data), !saved.isEmpty {
            lists = saved
        }
        let saved = UserDefaults.standard.string(forKey: Self.activeKey).flatMap(UUID.init(uuidString:))
        // Every playlist sits in a category: there is always one, and lists without one join the first.
        var categories = UserDefaults.standard.stringArray(forKey: Self.languagesKey) ?? []
        if categories.isEmpty { categories = [Self.defaultCategory] }
        for i in lists.indices where !categories.contains(lists[i].language ?? "") {
            lists[i].language = categories[0]
        }
        languages = categories
        UserDefaults.standard.set(categories, forKey: Self.languagesKey)  // didSet does not run in init
        playlists = lists
        activeID = lists.contains { $0.id == saved } ? saved! : lists[0].id
        save()
    }

    static var defaultCategory: String { tr("기본", "General") }

    func playlists(in category: String) -> [Playlist] {
        playlists.filter { $0.language == category }
    }

    static func defaultName(_ n: Int) -> String { tr("재생 목록 \(n)", "Playlist \(n)") }

    var active: Playlist { playlists.first { $0.id == activeID } ?? playlists[0] }
    private var activeIndex: Int { playlists.firstIndex { $0.id == activeID } ?? 0 }

    /// Study statuses changed on the iPhone (`PhoneSync.importLibrary`), by entry ID. Returns how many changed.
    @discardableResult
    func mergeStatuses(_ statuses: [UUID: StudyStatus?]) -> Int {
        var changed = 0
        for l in playlists.indices {
            for e in playlists[l].items.indices {
                let entry = playlists[l].items[e]
                if let status = statuses[entry.id], status != entry.status {
                    playlists[l].items[e].status = status
                    changed += 1
                }
            }
        }
        if changed > 0 { save() }
        return changed
    }

    /// Items the iPhone added to or removed from playlists. Adding an item a list has already, or removing one it
    /// no longer has, does nothing, so a change seen twice is harmless. Returns how many changed.
    @discardableResult
    func applyPhoneChanges(_ changes: [PhoneFormat.ListChange]) -> Int {
        var changed = 0
        for change in changes {
            if change.kind == .delete { changed += removeEverywhere(change.entry.source); continue }
            guard let l = playlists.firstIndex(where: { $0.id == change.playlist }) else { continue }
            switch change.kind {
            case .add:
                guard !playlists[l].items.contains(where: { $0.source == change.entry.source || $0.id == change.entry.id }) else { continue }
                playlists[l].items.append(change.entry)
                changed += 1
            case .delete:
                changed += removeEverywhere(change.entry.source)
            case .remove:
                let before = playlists[l].items.count
                playlists[l].items.removeAll { $0.id == change.entry.id }
                changed += before - playlists[l].items.count
            }
        }
        if changed > 0 { save() }
        return changed
    }

    /// A YouTube playlist's videos as a playlist named after it in `category` (made if missing). If a list of that
    /// name is there already, only the videos it lacks are added. The active list stays as it is.
    @discardableResult
    func addYouTubePlaylist(name: String, category: String, videos: [(id: String, title: String, duration: Double?)])
        -> (id: UUID, added: Int, created: Bool) {
        if !languages.contains(category) { languages.append(category) }
        var created = false
        let index: Int
        if let i = playlists.firstIndex(where: { $0.name == name && $0.language == category }) {
            index = i
        } else {
            playlists.append(Playlist(name: name, language: category))
            index = playlists.count - 1
            created = true
        }
        var added = 0
        for video in videos {
            let key = MediaSource.youtube(id: video.id).persistString
            guard !playlists[index].items.contains(where: { $0.source == key }) else { continue }
            playlists[index].items.append(Entry(source: key, title: video.title, duration: video.duration))
            added += 1
        }
        save()
        return (playlists[index].id, added, created)
    }

    /// Categories and playlists made, renamed or deleted on the iPhone, in order. Each does nothing when already
    /// done (or no longer possible), and each is applied once (by ID), so seeing an edit twice is harmless. Returns how many changed something.
    @discardableResult
    func applyPhoneEdits(_ edits: [PhoneFormat.ListEdit]) -> Int {
        var changed = 0
        var applied = UserDefaults.standard.stringArray(forKey: Self.appliedEditsKey) ?? []
        defer { UserDefaults.standard.set(Array(applied.suffix(PlaylistStore.appliedLimit)), forKey: Self.appliedEditsKey) }
        for edit in edits where !applied.contains(edit.id.uuidString) {
            applied.append(edit.id.uuidString)
            let name = edit.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch edit.kind {
            case .newCategory:
                if let category = edit.category, addLanguage(category) { changed += 1 }
            case .renameCategory:
                guard let old = edit.category, languages.contains(old), !name.isEmpty, !languages.contains(name) else { continue }
                renameLanguage(old, to: name)
                changed += 1
            case .deleteCategory:
                guard let category = edit.category, languages.contains(category), languages.count > 1 else { continue }
                deleteLanguage(category)
                changed += 1
            case .newPlaylist:
                guard let id = edit.playlist, !playlists.contains(where: { $0.id == id }), let category = edit.category else { continue }
                if !languages.contains(category) { languages.append(category) }
                playlists.append(Playlist(id: id, name: name.isEmpty ? Self.defaultName(playlists.count + 1) : name, language: category))
                save()
                changed += 1
            case .renamePlaylist:
                guard let id = edit.playlist, !name.isEmpty, let list = playlists.first(where: { $0.id == id }), list.name != name else { continue }
                rename(id, to: name)
                changed += 1
            case .deletePlaylist:
                guard let id = edit.playlist, playlists.contains(where: { $0.id == id }) else { continue }
                delete(id)
                changed += 1
            case .orderCategories:
                let new = Self.ordered(languages, by: edit.order ?? []) { $0 }
                guard new != languages else { continue }
                languages = new
                changed += 1
            case .orderPlaylists:
                // The category's playlists take the new order in the places they hold among all the playlists.
                guard let category = edit.category else { continue }
                let slots = playlists.indices.filter { playlists[$0].language == category }
                let new = Self.ordered(slots.map { playlists[$0] }, by: edit.order ?? []) { $0.id.uuidString }
                guard new.map(\.id) != slots.map({ playlists[$0].id }) else { continue }
                for (slot, list) in zip(slots, new) { playlists[slot] = list }
                save()
                changed += 1
            case .orderItems:
                guard let id = edit.playlist, let l = playlists.firstIndex(where: { $0.id == id }) else { continue }
                let new = Self.ordered(playlists[l].items, by: edit.order ?? []) { $0.source }
                guard new.map(\.source) != playlists[l].items.map(\.source) else { continue }
                playlists[l].items = new
                save()
                changed += 1
            }
        }
        return changed
    }

    /// `items` in the order of their keys in `order`; those not in it keep their order after them.
    static func ordered<T>(_ items: [T], by order: [String], key: (T) -> String) -> [T] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated().sorted { a, b in
            let ra = rank[key(a.element)] ?? Int.max, rb = rank[key(b.element)] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: Lists

    @discardableResult
    func create(name: String? = nil, language: String) -> UUID {
        let list = Playlist(name: name ?? Self.defaultName(playlists.count + 1), language: language)
        playlists.append(list)
        activeID = list.id
        save()
        return list.id
    }

    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].name = name
        save()
    }

    /// The last list cannot go: it is emptied instead.
    func delete(_ id: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        if playlists.count == 1 {
            playlists[0].items = []
        } else {
            let category = playlists[i].language
            playlists.remove(at: i)
            if activeID == id {
                // The next list of the same category (or the one before), so the window stays on it.
                let same = playlists.indices.filter { playlists[$0].language == category }
                let next = same.first { $0 >= i } ?? same.last ?? min(i, playlists.count - 1)
                activeID = playlists[next].id
            }
        }
        save()
    }

    /// Moves entries (from whichever lists hold them) to the end of another list. One whose media
    /// is in that list already just leaves its old list.
    func moveEntries(_ ids: Set<UUID>, to target: UUID) {
        guard let t = playlists.firstIndex(where: { $0.id == target }) else { return }
        var moving: [Entry] = []
        for i in playlists.indices where i != t {
            moving += playlists[i].items.filter { ids.contains($0.id) }
            playlists[i].items.removeAll { ids.contains($0.id) }
        }
        for entry in moving where !playlists[t].items.contains(where: { $0.source == entry.source }) {
            playlists[t].items.append(entry)
        }
        save()
    }

    /// The category finished items are put away in ("Move to Archive").
    static let archiveCategory = "Archive"

    /// Moves entries into the Archive category (made if missing), each into a playlist there named after the
    /// category it was in (made if missing). The active list stays as it is.
    func moveToArchive(_ ids: Set<UUID>) {
        let archive = Self.archiveCategory
        let groups = playlists.filter { $0.language != archive }
            .map { list in (list.language ?? list.name, Set(list.items.filter { ids.contains($0.id) }.map(\.id))) }
            .filter { !$0.1.isEmpty }
        guard !groups.isEmpty else { return }
        addLanguage(archive)
        for (name, moving) in groups {
            let target: UUID
            if let list = playlists.first(where: { $0.language == archive && $0.name == name }) {
                target = list.id
            } else {
                let list = Playlist(name: name, language: archive)
                playlists.append(list)
                target = list.id
            }
            moveEntries(moving, to: target)
        }
    }

    func setLanguage(_ id: UUID, to language: String) {
        guard languages.contains(language), let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].language = language
        save()
    }

    // MARK: Languages

    /// Adds a language; false when the name is empty or taken.
    @discardableResult
    func addLanguage(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !languages.contains(name) else { return false }
        languages.append(name)
        return true
    }

    func renameLanguage(_ old: String, to new: String) {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new != old, !languages.contains(new), let i = languages.firstIndex(of: old) else { return }
        languages[i] = new
        for j in playlists.indices where playlists[j].language == old { playlists[j].language = new }
        save()
    }

    /// Deletes a category with its playlists, like a folder. The last category stays, and if no
    /// playlist is left an empty one is made in the first remaining category.
    func deleteLanguage(_ name: String) {
        guard languages.count > 1, languages.contains(name) else { return }
        languages.removeAll { $0 == name }
        playlists.removeAll { $0.language == name }
        if playlists.isEmpty { playlists = [Playlist(name: Self.defaultName(1), language: languages[0])] }
        if !playlists.contains(where: { $0.id == activeID }) { activeID = playlists[0].id }
        save()
    }

    func moveLanguages(from offsets: IndexSet, to destination: Int) {
        languages.move(fromOffsets: offsets, toOffset: destination)
        save()  // written for the phone
    }

    /// The categories in this order (those not in it keep their order after them).
    func setLanguageOrder(_ names: [String]) {
        let new = Self.ordered(languages, by: names) { $0 }
        guard new != languages else { return }
        languages = new
        save()  // written for the phone
    }

    /// A category's playlists in this order of IDs, in the places they hold among all the playlists.
    func setPlaylistOrder(in category: String, _ ids: [UUID]) {
        let slots = playlists.indices.filter { playlists[$0].language == category }
        let new = Self.ordered(slots.map { playlists[$0] }, by: ids.map(\.uuidString)) { $0.id.uuidString }
        guard new.map(\.id) != slots.map({ playlists[$0].id }) else { return }
        for (slot, list) in zip(slots, new) { playlists[slot] = list }
        save()
    }

    // MARK: Items (of the active list)

    /// Adds to the end of the active list; false when it is there already.
    @discardableResult
    func add(_ source: MediaSource, title: String) -> Bool {
        let key = source.persistString
        let i = activeIndex
        guard !playlists[i].items.contains(where: { $0.source == key }) else { return false }
        playlists[i].items.append(Entry(source: key, title: title))
        save()
        return true
    }

    /// Copies of entries (new IDs) at the end of a list, leaving out those it has already. Returns how many.
    @discardableResult
    func append(_ entries: [Entry], to target: UUID) -> Int {
        guard let t = playlists.firstIndex(where: { $0.id == target }) else { return 0 }
        var added = 0
        for entry in entries where !playlists[t].items.contains(where: { $0.source == entry.source }) {
            playlists[t].items.append(Entry(source: entry.source, title: entry.title, duration: entry.duration, status: entry.status))
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    /// Takes an item out of every playlist (it is being deleted). Returns how many entries went.
    @discardableResult
    func removeEverywhere(_ source: String) -> Int {
        var removed = 0
        for i in playlists.indices {
            let before = playlists[i].items.count
            playlists[i].items.removeAll { $0.source == source }
            removed += before - playlists[i].items.count
        }
        if removed > 0 { save() }
        return removed
    }

    func remove(_ ids: Set<UUID>) {
        playlists[activeIndex].items.removeAll { ids.contains($0.id) }
        save()
    }

    /// Sets the study status of entries in the active list.
    func setStatus(_ ids: Set<UUID>, to status: StudyStatus) {
        for j in playlists[activeIndex].items.indices where ids.contains(playlists[activeIndex].items[j].id) {
            playlists[activeIndex].items[j].status = status == .notStarted ? nil : status
        }
        save()
    }

    /// Records an item's length once it is open, in every list that holds it.
    func updateDuration(_ source: MediaSource, duration: Double) {
        guard duration > 0 else { return }
        let key = source.persistString
        var changed = false
        for i in playlists.indices {
            for j in playlists[i].items.indices where playlists[i].items[j].source == key
                && abs((playlists[i].items[j].duration ?? -1) - duration) > 0.5 {
                playlists[i].items[j].duration = duration
                changed = true
            }
        }
        if changed { save() }
    }

    /// The active list's items in this order of IDs (those not in it keep their order after them).
    func setActiveOrder(_ ids: [UUID]) {
        let new = Self.ordered(playlists[activeIndex].items, by: ids.map(\.uuidString)) { $0.id.uuidString }
        guard new.map(\.id) != playlists[activeIndex].items.map(\.id) else { return }
        playlists[activeIndex].items = new
        save()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        playlists[activeIndex].items.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    /// A link added before it was opened gets its real title once it is opened (in every list).
    func updateTitle(_ source: MediaSource, title: String) {
        let key = source.persistString
        var changed = false
        for i in playlists.indices {
            for j in playlists[i].items.indices where playlists[i].items[j].source == key && playlists[i].items[j].title != title {
                playlists[i].items[j].title = title
                changed = true
            }
        }
        if changed { save() }
    }

    /// Where `source` is in the active list.
    func position(of source: MediaSource?) -> Int? {
        guard let key = source?.persistString else { return nil }
        return active.items.firstIndex { $0.source == key }
    }

    /// Told the lists on every save (the Mac's `MediaIndex` remembers every item ever listed).
    static var onSave: (([Playlist]) -> Void)?
    /// Counts saves, so the Mac's phone watch sends playlist changes (`ProjectModel.syncChangedItems`).
    @ObservationIgnored private(set) var revision = 0

    private func save() {
        revision += 1
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
        Self.onSave?(playlists)
    }
}

extension MediaSource {
    /// Menu / list icon: file, YouTube video or podcast episode.
    var systemImage: String {
        switch self {
        case .youtube: "play.rectangle"
        case .podcast: "mic"
        case .file: "doc"
        }
    }
}
