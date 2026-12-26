import AppKit
import SwiftUI

/// Playlist ▸ Show Playlist (⇧⌘L): the named playlists, the active one's items in order.
/// Continuous mode plays on into the next item; in repeat mode the sentence keys cross items.
struct PlaylistView: View {
    static let windowID = "playlist"

    let model: ProjectModel
    @Bindable private var store = PlaylistStore.shared
    @ViewState private var selection = Set<UUID>()
    /// The name sheet: renaming a list, or naming a new one.
    @ViewState private var naming: Naming?
    @ViewState private var dropTargeted = false
    /// The playlist or category row an item is being dragged over.
    @ViewState private var dropRow: String?
    /// Spring-loading: hovering a drag over a category opens it in the middle column.
    @ViewState private var springTask: Task<Void, Never>?
    /// The Add Link sheet (the ⌘U sheet, adding instead of opening).
    @ViewState private var addingLink = false
    @Environment(\.dismissWindow) private var dismissWindow

    /// The category chosen in the left column, UserDefaults `playlistLanguage`. Always one that
    /// exists; choosing it shows its playlists, and the active one is always among them.
    @AppStorage("playlistLanguage") private var language = ""

    var body: some View {
        HSplitView {
            languageColumn
                .frame(minWidth: 180, idealWidth: 200, maxWidth: 300)
            playlistColumn
                .frame(minWidth: 160, idealWidth: 200, maxWidth: 320)
            itemColumn
                .frame(minWidth: 300, maxWidth: .infinity)
        }
        .frame(minWidth: 700, minHeight: 320)
        .glassWindowBackground()
        .sheet(item: $naming) { naming in
            NameSheet(title: naming.kind.title, name: naming.name) { name in
                if let name { commit(naming.kind, name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                self.naming = nil
            }
        }
        .sheet(isPresented: $addingLink) {
            LinkOpenSheet(adding: true) { text in
                addingLink = false
                if !add(Self.links(in: text)) { NSSound.beep() }  // already in the list
            } onCancel: {
                addingLink = false
            }
        }
        .onChange(of: store.activeID) {
            selection = []
            // Opening from elsewhere (⌘], the main window) keeps the columns on the active list.
            if let category = store.active.language, category != language { language = category }
        }
        .onAppear { language = store.active.language ?? store.languages[0] }
    }

    /// Shows a category: its playlists, and the active one moves into it (its first playlist)
    /// unless it is already there. An empty category leaves the active list as it is.
    private func choose(_ category: String) {
        language = category
        if store.active.language != category, let first = store.playlists(in: category).first {
            store.activeID = first.id
        }
    }

    /// The active playlist is the one shown (false while an empty category is chosen).
    private var showsActive: Bool { store.active.language == language }

    private func commit(_ kind: Naming.Kind, _ name: String) {
        guard !name.isEmpty else { return }
        switch kind {
        case .newPlaylist: store.create(name: name, language: language)
        case .renamePlaylist(let id): store.rename(id, to: name)
        case .newLanguage: if store.addLanguage(name) { language = name } else { NSSound.beep() }
        case .renameLanguage(let old):
            store.renameLanguage(old, to: name)
            if language == old, store.languages.contains(name) { language = name }
        }
    }

    // MARK: Left: categories (stored as `language`: English, 日本語, Music…)

    private var languageColumn: some View {
        VStack(spacing: 0) {
            List(selection: Binding<String?>(get: { language }, set: { if let c = $0 { choose(c) } })) {
                ForEach(store.languages, id: \.self) { name in
                    categoryRow(name).tag(name)
                }
                .onMove { store.moveLanguages(from: $0, to: $1) }
            }
            .contextMenu(forSelectionType: String.self) { names in
                let name = names.count == 1 ? names.first : nil
                Button(tr("이름 바꾸기…", "Rename…")) { if let name { naming = Naming(kind: .renameLanguage(name), name: name) } }
                    .disabled(name == nil)
                Button(tr("삭제…", "Delete…")) { if let name { confirmDeleteLanguage(name) } }
                    .disabled(name == nil || store.languages.count < 2)
                Divider()
                Button(tr("새 분류…", "New Category…")) { naming = Naming(kind: .newLanguage, name: "") }
            } primaryAction: { names in
                if let name = names.first { naming = Naming(kind: .renameLanguage(name), name: name) }
            }
            Divider()
            HStack(spacing: 4) {
                Button { naming = Naming(kind: .newLanguage, name: "") } label: { Image(systemName: "plus").frame(width: 16, height: 16) }
                    .help(tr("새 분류", "New category"))
                Button { confirmDeleteLanguage(language) } label: { Image(systemName: "minus").frame(width: 16, height: 16) }
                    .disabled(store.languages.count < 2)
                    .help(tr("선택한 분류와 그 재생 목록 삭제", "Delete the selected category and its playlists"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
    }

    private func categoryRow(_ name: String) -> some View {
        let key = "category:" + name
        return HStack {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(name).lineLimit(1)
            Spacer()
            Text("\(store.playlists(in: name).count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .modifier(DropHighlight(on: dropRow == key))
        .dropDestination(for: String.self) { items, _ in
            dropPlaylists(items, category: name)
        } isTargeted: { on in
            highlight(key, on)
            // Held over a category for a moment, a dragged item opens it, like a Finder folder,
            // so it can be dropped on one of its playlists.
            springTask?.cancel()
            guard on, name != language else { return }
            springTask = Task {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, dropRow == key else { return }
                language = name
            }
        }
    }

    private func confirmDeleteLanguage(_ name: String) {
        guard store.languages.count > 1, store.languages.contains(name) else { return }
        let count = store.playlists(in: name).count
        let alert = NSAlert()
        alert.messageText = tr("분류 '\(name)'을(를) 삭제할까요?", "Delete the category '\(name)'?")
        alert.informativeText = count == 0 ? tr("비어 있는 분류입니다.", "It is empty.")
            : tr("안에 있는 재생 목록 \(count)개도 함께 삭제됩니다. 파일과 학습 기록은 그대로 남습니다.",
                 "Its \(count) playlists are deleted too. Files and study data stay.")
        alert.addButton(withTitle: tr("삭제", "Delete"))
        alert.addButton(withTitle: tr("취소", "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn {
            store.deleteLanguage(name)
            if !store.languages.contains(language) { choose(store.active.language ?? store.languages[0]) }
        }
    }

    // MARK: Middle: the playlists (of the chosen language)

    private var shownPlaylists: [PlaylistStore.Playlist] { store.playlists(in: language) }

    private var playlistColumn: some View {
        VStack(spacing: 0) {
            List(selection: Binding<UUID?>(get: { store.activeID }, set: { if let id = $0 { store.activeID = id } })) {
                ForEach(shownPlaylists) { list in
                    playlistRow(list).tag(list.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                let id = ids.count == 1 ? ids.first : nil
                Button(tr("이름 바꾸기…", "Rename…")) { if let id { rename(id) } }.disabled(id == nil)
                Menu(tr("분류", "Category")) {
                    ForEach(store.languages, id: \.self) { name in
                        Button(name) { if let id { store.setLanguage(id, to: name) } }
                    }
                }
                .disabled(id == nil)
                Button(tr("삭제…", "Delete…")) { if let id { confirmDelete(id) } }.disabled(id == nil)
                Divider()
                Button(tr("새 재생 목록…", "New Playlist…")) { newPlaylist() }
            } primaryAction: { ids in
                if let id = ids.first { rename(id) }  // double-click renames
            }
            Divider()
            HStack(spacing: 4) {
                Button { newPlaylist() } label: { Image(systemName: "plus").frame(width: 16, height: 16) }
                    .help(tr("새 재생 목록", "New playlist"))
                Button { confirmDelete(store.activeID) } label: { Image(systemName: "minus").frame(width: 16, height: 16) }
                    .help(tr("선택한 재생 목록 삭제", "Delete the selected playlist"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
    }

    private func playlistRow(_ list: PlaylistStore.Playlist) -> some View {
        let key = "playlist:" + list.id.uuidString
        return HStack {
            Text(list.name).lineLimit(1)
            Spacer()
            Text("\(list.items.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .modifier(DropHighlight(on: dropRow == key))
        .itemProvider { NSItemProvider(object: Drag.playlist(list.id) as NSString) }
        .dropDestination(for: String.self) { items, _ in
            dropEntries(items, into: list.id)
        } isTargeted: { highlight(key, $0) }
    }

    // MARK: Dragging items to a playlist, playlists to a category

    /// The dragged entry, or the whole selection when it is part of it.
    private func dragged(_ id: UUID) -> Set<UUID> {
        selection.contains(id) ? selection : [id]
    }

    private func highlight(_ row: String, _ on: Bool) {
        if on { dropRow = row } else if dropRow == row { dropRow = nil }
    }

    private func dropEntries(_ payloads: [String], into playlist: UUID) -> Bool {
        let ids = Set(payloads.flatMap(Drag.entryIDs))
        guard !ids.isEmpty else { return false }
        store.moveEntries(ids, to: playlist)
        selection.subtract(ids)
        // Dropped into another category (opened by hovering): show where they went.
        if store.active.language != language { store.activeID = playlist }
        return true
    }

    /// Moves playlists into another category; if the active one left the category on show, the
    /// category's first playlist becomes active.
    private func dropPlaylists(_ payloads: [String], category: String) -> Bool {
        let ids = payloads.compactMap(Drag.playlistID)
        guard !ids.isEmpty else { return false }
        ids.forEach { store.setLanguage($0, to: category) }
        if !showsActive, let first = store.playlists(in: language).first { store.activeID = first.id }
        return true
    }

    private func newPlaylist() {
        naming = Naming(kind: .newPlaylist, name: PlaylistStore.defaultName(store.playlists.count + 1))
    }

    private func rename(_ id: UUID) {
        guard let list = store.playlists.first(where: { $0.id == id }) else { return }
        naming = Naming(kind: .renamePlaylist(id), name: list.name)
    }

    // MARK: Right: the items of the selected playlist

    private var itemColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("연속 재생: 끝나면 다음 항목 · 반복 재생: 문장 이동 키로 항목을 넘나듦",
                    "Continuous: the next item follows · Repeat: the sentence keys cross items"))
                .font(.caption).foregroundStyle(.secondary)

            List(selection: $selection) {
                ForEach(showsActive ? store.active.items : []) { entry in
                    row(entry)
                        .itemProvider { NSItemProvider(object: Drag.entries(dragged(entry.id)) as NSString) }
                        .tag(entry.id)
                }
                .onMove { store.move(from: $0, to: $1) }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                Button(tr("열기", "Open")) { open(ids) }.disabled(ids.count != 1)
                Button(tr("재생 목록에서 빼기", "Remove from Playlist")) { remove(ids) }.disabled(ids.isEmpty)
                Divider()
                Button(tr("링크 추가…", "Add Link…")) { askForLinks() }.disabled(!showsActive)
            } primaryAction: { ids in
                // Double-click / Return: open it and get back to studying.
                if open(ids) { dismissWindow(id: Self.windowID) }
            }
            .onDeleteCommand { remove(selection) }
            .onPasteCommand(of: [.plainText, .url]) { _ in pasteLinks() }  // ⌘V
            .overlay {
                if !showsActive {
                    Text(tr("이 분류에 재생 목록이 없습니다.\n가운데 칸 아래의 +로 만드세요.",
                            "This category has no playlists.\nMake one with + under the middle column."))
                        .multilineTextAlignment(.center)
                        .font(.callout).foregroundStyle(.secondary)
                } else if store.active.items.isEmpty {
                    Text(tr("비어 있습니다.\n파일·YouTube·팟캐스트 링크를 끌어다 놓거나\n붙여 넣거나(⌘V) '현재 항목 추가'(⌘D)를 누르세요.",
                            "Empty.\nDrop files or YouTube / podcast links here,\npaste them (⌘V), or press Add Current (⌘D)."))
                        .multilineTextAlignment(.center)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .overlay {
                if dropTargeted { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2) }
            }
            .dropDestination(for: URL.self) { urls, _ in showsActive && add(urls) } isTargeted: { dropTargeted = showsActive && $0 }

            HStack {
                Button { model.addCurrentToPlaylist() } label: { Label(tr("현재 항목 추가", "Add Current"), systemImage: "plus") }
                    .disabled(model.source == nil || !showsActive)
                Button { remove(selection) } label: { Image(systemName: "minus") }
                    .disabled(selection.isEmpty)
                    .help(tr("선택한 항목 빼기", "Remove the selected items"))
                Spacer()
                Button { model.openPlaylistNeighbour(offset: -1) } label: { Image(systemName: "backward.end.fill") }
                    .help(tr("이전 항목 (⌘[)", "Previous item (⌘[)"))
                Button { model.openPlaylistNeighbour(offset: 1) } label: { Image(systemName: "forward.end.fill") }
                    .help(tr("다음 항목 (⌘])", "Next item (⌘])"))
            }
        }
        .padding(12)
    }

    private func row(_ entry: PlaylistStore.Entry) -> some View {
        let source = entry.mediaSource
        let current = source != nil && source == model.source
        let missing = source?.isMissing == true
        return HStack(spacing: 8) {
            Image(systemName: current ? "speaker.wave.2.fill" : (source?.systemImage ?? "questionmark"))
                .foregroundStyle(current ? Color.accentColor : .secondary)
                .frame(width: 18)
            Text(missing ? tr("\(entry.title) (없음)", "\(entry.title) (missing)") : entry.title)
                .fontWeight(current ? .semibold : .regular)
                .lineLimit(1).truncationMode(.middle)
        }
        .opacity(missing ? 0.4 : 1)
        .help(entry.source)
    }

    @discardableResult
    private func open(_ ids: Set<UUID>) -> Bool {
        guard ids.count == 1, let entry = store.active.items.first(where: { ids.contains($0.id) }) else { return false }
        model.openPlaylistEntry(entry)  // a missing file is reported instead, and the window stays
        return entry.mediaSource?.isMissing == false
    }

    private func remove(_ ids: Set<UUID>) {
        store.remove(ids)
        selection.subtract(ids)
    }

    /// Media files and YouTube / Apple Podcasts episode links; titles are filled in once opened.
    private func add(_ urls: [URL]) -> Bool {
        var added = false
        for url in urls {
            let source: MediaSource?
            if url.isFileURL {
                source = MediaService.supportedExtensions.contains(url.pathExtension.lowercased()) ? .file(url) : nil
            } else {
                source = MediaSource(string: url.absoluteString)
            }
            guard let source else { continue }
            let title = url.isFileURL ? url.lastPathComponent : url.absoluteString
            added = store.add(source, title: title) || added
        }
        return added
    }

    /// Links (and file paths) copied as text, one per line, or copied URLs.
    /// ⌘V: adds the copied links straight away.
    private func pasteLinks() {
        guard showsActive else { NSSound.beep(); return }  // an empty category: no list to paste into
        let board = NSPasteboard.general
        var urls = (board.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        urls += Self.links(in: board.string(forType: .string) ?? "")
        if !add(urls) {
            NSSound.beep()  // nothing usable, or all already listed
        }
    }

    /// Add Link…: the ⌘U sheet, filled in from the clipboard.
    private func askForLinks() {
        guard showsActive else { NSSound.beep(); return }
        addingLink = true
    }

    /// YouTube / Apple Podcasts episode links and file paths in some text, one per line.
    static func links(in text: String) -> [URL] {
        text.split(whereSeparator: \.isNewline).compactMap { line -> URL? in
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("/") || s.hasPrefix("~") { return URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
            return MediaSource(string: s) != nil ? URL(string: s) : nil
        }
    }

    /// The last playlist is emptied rather than deleted (`PlaylistStore.delete`).
    private func confirmDelete(_ id: UUID) {
        guard let list = store.playlists.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = tr("'\(list.name)'을(를) 삭제할까요?", "Delete '\(list.name)'?")
        alert.informativeText = tr("목록만 지우며, 파일과 학습 기록은 그대로 남습니다.", "Only the list is deleted; files and study data stay.")
        alert.addButton(withTitle: tr("삭제", "Delete"))
        alert.addButton(withTitle: tr("취소", "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn {
            store.delete(id)
            selection = []
        }
    }
}

private struct Naming: Identifiable {
    enum Kind {
        case newPlaylist, renamePlaylist(UUID), newLanguage, renameLanguage(String)

        var title: String {
            switch self {
            case .newPlaylist: tr("새 재생 목록 이름", "New playlist name")
            case .renamePlaylist: tr("재생 목록 이름", "Playlist name")
            case .newLanguage: tr("새 분류 이름 (예: English, 日本語, 음악)", "New category name (e.g. English, 日本語, Music)")
            case .renameLanguage: tr("분류 이름", "Category name")
            }
        }
    }

    let id = UUID()
    var kind: Kind
    var name: String
}

private struct NameSheet: View {
    let title: String
    @ViewState var name: String
    let done: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("", text: $name).frame(width: 260).onSubmit { done(name) }
            HStack {
                Spacer()
                Button(tr("취소", "Cancel")) { done(nil) }.keyboardShortcut(.cancelAction)
                Button(tr("확인", "OK")) { done(name) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }
}

/// Playlist menu: show the window, add the open item, move to the next / previous item.
struct PlaylistCommands: View {
    let model: ProjectModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(tr("재생 목록 보기", "Show Playlist")) { openWindow(id: PlaylistView.windowID) }
            .keyboardShortcut("l", modifiers: [.command, .shift])
        Button(tr("현재 항목을 재생 목록에 추가", "Add Current Item to Playlist")) { model.addCurrentToPlaylist() }
            .keyboardShortcut("d")
            .disabled(model.source == nil)
        Divider()
        Button(tr("다음 항목", "Next Item")) { model.openPlaylistNeighbour(offset: 1) }
            .keyboardShortcut("]")
        Button(tr("이전 항목", "Previous Item")) { model.openPlaylistNeighbour(offset: -1) }
            .keyboardShortcut("[")
    }
}

/// Drag payloads inside the playlist window, as text: "cutrepeater-entries:<id>,<id>" /
/// "cutrepeater-playlist:<id>". Anything else (text dropped from outside) is ignored.
private enum Drag {
    static func entries(_ ids: Set<UUID>) -> String {
        "cutrepeater-entries:" + ids.map(\.uuidString).joined(separator: ",")
    }

    static func playlist(_ id: UUID) -> String { "cutrepeater-playlist:" + id.uuidString }

    static func entryIDs(_ payload: String) -> [UUID] {
        guard payload.hasPrefix("cutrepeater-entries:") else { return [] }
        return payload.dropFirst("cutrepeater-entries:".count).split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    }

    static func playlistID(_ payload: String) -> UUID? {
        guard payload.hasPrefix("cutrepeater-playlist:") else { return nil }
        return UUID(uuidString: String(payload.dropFirst("cutrepeater-playlist:".count)))
    }
}

/// A drop target row lights up while something is dragged over it.
private struct DropHighlight: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .background(on ? Color.accentColor.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }
}
