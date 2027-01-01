import AppKit
import AVFoundation
import SwiftUI
import os

/// Playlist ▸ Show Playlist (⇧⌘L): the named playlists, the active one's items in order.
/// Continuous mode plays on into the next item; in repeat mode the sentence keys cross items.
struct PlaylistView: View {
    static let windowID = "playlist"

    let model: ProjectModel
    /// Shown in the main window (`DockedPlaylist`) rather than in its own window.
    var docked = false
    @Bindable fileprivate var store = PlaylistStore.shared
    @ViewState fileprivate var selection = Set<UUID>()
    /// The name sheet: renaming a list, or naming a new one.
    @ViewState private var naming: Naming?
    @ViewState private var dropTargeted = false
    /// Spring-loading: hovering a drag over a category opens it in the middle column.
    @ViewState private var springTask: Task<Void, Never>?
    /// The Add Link sheet (the ⌘U sheet, adding instead of opening).
    @ViewState private var addingLink = false
    /// Filters the items shown by title or link.
    @ViewState fileprivate var search = ""
    /// A playlist was deleted here: the active list changing does not show another category.
    @ViewState private var keepsCategory = false
    /// Dragging in the left and middle columns (reordering, or dropping on a row).
    @ViewState fileprivate var categoryDrag = ColumnDrag()
    @ViewState fileprivate var playlistDrag = ColumnDrag()
    /// The items have the keyboard (⌘V pastes links into the playlist, Delete removes).
    @FocusState fileprivate var itemsFocused: Bool
    /// The item a ⇧-click selects from.
    @ViewState fileprivate var selectionAnchor: UUID?
    /// The dragged item as drawn here under the pointer (the system's drag picture is empty, so a drop shows
    /// only this moving into its place).
    @ViewState fileprivate var ghost = WindowGhost()
    /// Items are being reordered by dragging (those dragged are dimmed).
    @ViewState fileprivate var reordering = false
    /// Where each item is shown, in `itemSpace` (kept out of the view's state: it changes as they move).
    @ViewState fileprivate var itemFrames = FrameBox()
    fileprivate static let itemSpace = "playlistItems"
    @Environment(\.dismissWindow) private var dismissWindow

    /// The category chosen in the left column, UserDefaults `playlistLanguage`. Always one that
    /// exists; choosing it shows its playlists, and the active one is always among them.
    @AppStorage("playlistLanguage") private var language = ""
    /// "All Items" (the fixed first row of the left column) shows every item the app knows (`MediaIndex`):
    /// all of them, or only those in no playlist (UserDefaults `playlistAllFilter`).
    static let allKey = "\u{1}all"
    @AppStorage("playlistAllFilter") private var allFilter: MediaIndex.Filter = .all
    fileprivate var showsAll: Bool { language == Self.allKey }
    private var index: MediaIndex { MediaIndex.shared }
    /// How the right column shows the items (UserDefaults `playlistViewMode`).
    @AppStorage("playlistViewMode") fileprivate var viewMode: ViewMode = .list
    /// Details column widths, dragged in the header (UserDefaults `playlistColumn…`).
    @AppStorage("playlistColumnSource") private var sourceWidth = Double(Column.source)
    @AppStorage("playlistColumnTime") private var timeWidth = Double(Column.time)
    @AppStorage("playlistColumnSentence") private var sentenceWidth = Double(Column.sentence)
    @AppStorage("playlistColumnPercent") private var percentWidth = Double(Column.percent)
    @AppStorage("playlistColumnProgress") private var progressWidth = Double(Column.progress)
    @AppStorage("playlistColumnStatus") private var statusWidth = Double(Column.status)
    @ViewState private var resizeStart: Double?
    /// The first two columns' widths (UserDefaults `playlistCategoryWidth`, `playlistListWidth`).
    @AppStorage("playlistCategoryWidth") private var categoryWidth: Double = 200
    @AppStorage("playlistListWidth") private var listWidth: Double = 200
    @ViewState private var columnResizeStart: Double?

    private var widths: DetailWidths {
        DetailWidths(source: sourceWidth, time: timeWidth, sentence: sentenceWidth, percent: percentWidth,
                     progress: progressWidth, status: statusWidth)
    }

    enum ViewMode: String, CaseIterable, Identifiable {
        case list, details, thumbnails
        var id: String { rawValue }
        var title: String {
            switch self {
            case .list: tr("목록", "List")
            case .details: tr("자세히", "Details")
            case .thumbnails: tr("썸네일", "Thumbnails")
            }
        }
        var systemImage: String {
            switch self {
            case .list: "list.bullet"
            case .details: "list.bullet.rectangle"
            case .thumbnails: "square.grid.2x2"
            }
        }
    }

    var body: some View {
        // Three columns with dividers of our own (an HSplitView would not keep its widths):
        // the first two keep the widths dragged to, the items column takes the rest.
        HStack(spacing: 0) {
            languageColumn
                .frame(width: categoryWidth)
            columnDivider($categoryWidth, range: 180...300)
            playlistColumn
                .frame(width: listWidth)
            columnDivider($listWidth, range: 160...320)
            itemColumn
                .frame(minWidth: viewMode == .details ? widths.minWidth : 300, maxWidth: .infinity)
        }
        .frame(minWidth: docked ? 0 : categoryWidth + listWidth + 2 + (viewMode == .details ? widths.minWidth : 300),
               minHeight: docked ? 0 : 320, alignment: .leading)
        .clipped()
        // What is dragged is drawn here, over every column, under the pointer (`WindowGhost`).
        .overlay(alignment: .topLeading) { WindowGhostView(ghost: ghost) }
        .coordinateSpace(.named(WindowGhost.space))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { ghost.rootGlobal = $0 }
        .modifier(PlaylistWindowChrome(docked: docked))
        .sheet(item: $naming) { naming in
            NameSheet(title: naming.kind.title, name: naming.name) { name in
                if let name { commit(naming.kind, name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                self.naming = nil
            }
        }
        .sheet(isPresented: $addingLink) {
            LinkOpenSheet(adding: true) { text in
                addingLink = false
                let lists = importPlaylists(in: text)
                if !add(Self.links(in: text)) && !lists { NSSound.beep() }  // already in the list
            } onCancel: {
                addingLink = false
            }
        }
        .onChange(of: store.activeID) {
            selection = []
            // Opening from elsewhere (⌘], the main window) keeps the columns on the active list.
            if keepsCategory { keepsCategory = false; return }
            if let category = store.active.language, category != language { language = category }
        }
        .onAppear {
            itemsFocused = true  // ⌘V works as soon as the window opens
            if !showsAll { language = store.active.language ?? store.languages[0] }
            index.scanDisk()
        }
    }

    /// Shows a category: its playlists, and the active one moves into it (its first playlist)
    /// unless it is already there. An empty category leaves the active list as it is.
    private func choose(_ category: String) {
        language = category
        if category == Self.allKey { selection = []; return }
        if store.active.language != category, let first = store.playlists(in: category).first {
            store.activeID = first.id
        }
    }

    /// The active playlist is the one shown (false while an empty category is chosen).
    fileprivate var showsActive: Bool { store.active.language == language }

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
            ScrollView(.vertical) {
                VStack(spacing: 1) {
                    columnRow(selected: language == Self.allKey) { allRow }
                        .onTapGesture { choose(Self.allKey) }
                    ForEach(store.languages, id: \.self) { name in
                        categoryRow(name)
                    }
                }
                .coordinateSpace(.named("categories"))
                .onDrop(of: [.plainText, .utf8PlainText, .text], delegate: categoryDrop)
                .padding(.vertical, 6)
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button(tr("새 분류…", "New Category…")) { naming = Naming(kind: .newLanguage, name: "") }
            }
            Divider()
            HStack(spacing: 4) {
                Button { naming = Naming(kind: .newLanguage, name: "") } label: { Image(systemName: "plus").frame(width: 16, height: 16) }
                    .help(tr("새 분류", "New category"))
                Button { confirmDeleteLanguage(language) } label: { Image(systemName: "minus").frame(width: 16, height: 16) }
                    .disabled(store.languages.count < 2 || showsAll)
                    .help(tr("선택한 분류와 그 재생 목록 삭제", "Delete the selected category and its playlists"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
    }

    private var allRow: some View {
        HStack {
            Image(systemName: "tray.full").foregroundStyle(.secondary)
            Text(tr("모든 항목", "All Items")).lineLimit(1)
            Spacer()
        }
    }

    private func categoryLabel(_ name: String) -> some View {
        HStack {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(name).lineLimit(1)
            Spacer()
            Text("\(store.playlists(in: name).count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func categoryRow(_ name: String) -> some View {
        let key = "category:" + name
        return columnRow(selected: language == name, target: categoryDrag.hover == key) { categoryLabel(name) }
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded { naming = Naming(kind: .renameLanguage(name), name: name) }
                .exclusively(before: TapGesture().onEnded { choose(name) }))
            .contextMenu {
                Button(tr("이름 바꾸기…", "Rename…")) { naming = Naming(kind: .renameLanguage(name), name: name) }
                Button(tr("삭제…", "Delete…")) { confirmDeleteLanguage(name) }.disabled(store.languages.count < 2)
                Divider()
                Button(tr("새 분류…", "New Category…")) { naming = Naming(kind: .newLanguage, name: "") }
            }
            .modifier(ColumnDragSource(state: categoryDrag, ghost: ghost, key: key, space: "categories", kind: .category(name)) {
                AnyView(columnRow(selected: false) { categoryLabel(name) })
            })
    }

    /// A row of the left or middle column, as a list row: the selected one filled, a drop target outlined.
    private func columnRow<Content: View>(selected: Bool, target: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.3) : target ? Color.accentColor.opacity(0.2) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay { if target { RoundedRectangle(cornerRadius: 5).stroke(Color.accentColor, lineWidth: 1.5) } }
            .padding(.horizontal, 6)
    }

    /// Categories: dragged ones are reordered; a playlist dropped on one moves into it; held over one, a dragged
    /// playlist or item opens it (like a Finder folder), so it can then be dropped on one of its playlists.
    private var categoryDrop: ColumnDrop {
        ColumnDrop(
            state: categoryDrag, ghost: ghost, space: "categories",
            reorders: { if case .category = $0 { true } else { false } },
            keys: { store.languages.map { "category:" + $0 } },
            apply: { store.setLanguageOrder($0.map { String($0.dropFirst("category:".count)) }) },
            accepts: { kind in
                switch kind {
                case .playlist, .entries: true
                default: false
                }
            },
            hovered: { key in
                springTask?.cancel()
                guard let key, key.hasPrefix("category:") else { return }
                let name = String(key.dropFirst("category:".count))
                guard name != language else { return }
                springTask = Task {
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled, categoryDrag.hover == key else { return }
                    language = name
                }
            },
            dropped: { key in
                guard key.hasPrefix("category:"), case .playlist(let id) = Drag.kind else { return false }
                return dropPlaylists([Drag.playlist(id)], category: String(key.dropFirst("category:".count)))
            })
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

    @ViewBuilder
    private var playlistColumn: some View {
        if showsAll { allColumn } else { listColumn }
    }

    /// The middle column for "All Items": everything, or only what is in no playlist.
    private var allColumn: some View {
        List(selection: Binding<MediaIndex.Filter?>(get: { allFilter }, set: { if let f = $0 { allFilter = f; selection = [] } })) {
            HStack {
                Text(tr("전체", "All")).lineLimit(1)
                Spacer()
                Text("\(index.entries(.all).count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .tag(MediaIndex.Filter.all)
            HStack {
                Text(tr("재생 목록에 없음", "In No Playlist")).lineLimit(1)
                Spacer()
                Text("\(index.entries(.unlisted).count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .tag(MediaIndex.Filter.unlisted)
        }
    }

    private var listColumn: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 1) {
                    ForEach(shownPlaylists) { list in
                        playlistRow(list)
                    }
                }
                .coordinateSpace(.named("playlists"))
                .onDrop(of: [.plainText, .utf8PlainText, .text], delegate: playlistDrop)
                .padding(.vertical, 6)
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button(tr("새 재생 목록…", "New Playlist…")) { newPlaylist() }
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

    private func playlistLabel(_ list: PlaylistStore.Playlist?) -> some View {
        HStack {
            Text(list?.name ?? "").lineLimit(1)
            Spacer()
            Text("\(list?.items.count ?? 0)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func playlistRow(_ list: PlaylistStore.Playlist) -> some View {
        let key = "playlist:" + list.id.uuidString
        return columnRow(selected: store.activeID == list.id, target: playlistDrag.hover == key) { playlistLabel(list) }
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded { rename(list.id) }  // double-click renames
                .exclusively(before: TapGesture().onEnded { store.activeID = list.id }))
            .contextMenu {
                Button(tr("이름 바꾸기…", "Rename…")) { rename(list.id) }
                Menu(tr("분류", "Category")) {
                    ForEach(store.languages, id: \.self) { name in
                        Button(name) { store.setLanguage(list.id, to: name) }
                    }
                }
                Button(tr("삭제…", "Delete…")) { confirmDelete(list.id) }
                Divider()
                Button(tr("새 재생 목록…", "New Playlist…")) { newPlaylist() }
            }
            .modifier(ColumnDragSource(state: playlistDrag, ghost: ghost, key: key, space: "playlists", kind: .playlist(list.id)) {
                AnyView(columnRow(selected: false) { playlistLabel(list) })
            })
    }

    /// Playlists: dragged ones are reordered (within the category); items dropped on one move (or, from All Items,
    /// are copied) into it.
    private var playlistDrop: ColumnDrop {
        ColumnDrop(
            state: playlistDrag, ghost: ghost, space: "playlists",
            reorders: { if case .playlist = $0 { true } else { false } },
            keys: { shownPlaylists.map { "playlist:" + $0.id.uuidString } },
            apply: { keys in
                store.setPlaylistOrder(in: language, keys.compactMap { UUID(uuidString: String($0.dropFirst("playlist:".count))) })
            },
            accepts: { $0 == .entries },
            hovered: { _ in },
            dropped: { key in
                guard let id = UUID(uuidString: String(key.dropFirst("playlist:".count))) else { return false }
                return dropEntries([Drag.entries(Drag.current)], into: id)
            })
    }

    // MARK: Dragging items to a playlist, playlists to a category

    /// The dragged entry, or the whole selection when it is part of it.
    fileprivate func dragged(_ id: UUID) -> Set<UUID> {
        selection.contains(id) ? selection : [id]
    }

    private func dropEntries(_ payloads: [String], into playlist: UUID) -> Bool {
        let ids = Set(payloads.flatMap(Drag.entryIDs))
        guard !ids.isEmpty else { return false }
        // From "All Items": copies (an item stays wherever else it is).
        let fromAll = index.entries(.all).filter { ids.contains($0.id) }
        if !fromAll.isEmpty { store.append(fromAll, to: playlist) }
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
            HStack {
                Picker(tr("보기", "View"), selection: $viewMode) {
                    ForEach(ViewMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
                .help(tr("목록 · 자세히 · 썸네일", "List · Details · Thumbnails"))
                Spacer()
                TextField(tr("검색", "Search"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
            }

            // The items take the keyboard (as the list did): a click on them focuses them, so ⌘V, Delete, ↑↓ and
            // Return reach them.
            items
            .focusable()
            .focusEffectDisabled()
            .focused($itemsFocused)
            .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                keyPressed(press.key) ? .handled : .ignored
            }
            .onDeleteCommand { remove(selection) }
            .onPasteCommand(of: [.plainText, .url]) { _ in pasteLinks() }  // ⌘V
            .overlay {
                if showsAll {
                    if entries.isEmpty {
                        Text(tr("항목이 없습니다.", "No items.")).font(.callout).foregroundStyle(.secondary)
                    }
                } else if !showsActive {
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
                    .help(tr("선택한 항목을 재생 목록에서 제거", "Remove the selected items from the playlist"))
                Spacer()
                Button { model.openPlaylistNeighbour(offset: -1) } label: { Image(systemName: "backward.end.fill") }
                    .help(tr("이전 항목 (⌘[)", "Previous item (⌘[)"))
                Button { model.openPlaylistNeighbour(offset: 1) } label: { Image(systemName: "forward.end.fill") }
                    .help(tr("다음 항목 (⌘])", "Next item (⌘])"))
            }
        }
        .padding(12)
    }

    fileprivate var entries: [PlaylistStore.Entry] {
        let all = showsAll ? index.entries(allFilter) : showsActive ? store.active.items : []
        let words = search.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return all }
        return all.filter { entry in
            words.allSatisfy { entry.title.localizedCaseInsensitiveContains($0) || entry.source.localizedCaseInsensitiveContains($0) }
        }
    }

    /// The items in the chosen view mode.
    @ViewBuilder
    private var items: some View {
        switch viewMode {
        case .list, .details:
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    // The details header is pinned in the scroll view, so it is as wide as the rows (a scroll
                    // bar that stays, with a mouse, narrows both).
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(entries) { entry in
                                itemRow(entry)
                            }
                        } header: {
                            if viewMode == .details {
                                detailsHeader.background(.bar)
                            }
                        }
                    }
                    .coordinateSpace(.named(Self.itemSpace))
                    .onDrop(of: [.plainText, .utf8PlainText, .text], delegate: ItemReorder(view: self, grid: false))
                    .padding(.vertical, 4)
                }
                .contentShape(Rectangle())
                .onTapGesture { selection = []; itemsFocused = true }  // a click on the empty space clears the selection
                .contextMenu { entryMenu(selection) }
            }
            .task(id: showsAll ? allFilter.rawValue : nil) {
                if showsAll { await index.fetchMissingTitles(entries) }  // YouTube titles found on disk only
            }
        case .thumbnails:
            thumbnailGrid
        }
    }

    private func itemRow(_ entry: PlaylistStore.Entry) -> some View {
        itemRowContent(entry).modifier(ItemInteractions(view: self, entry: entry))
    }

    fileprivate func itemRowContent(_ entry: PlaylistStore.Entry) -> some View {
        Group {
            if viewMode == .details { detailsRow(entry) } else { row(entry) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selection.contains(entry.id) ? Color.accentColor.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .padding(.horizontal, 8)
    }

    /// ↑↓ move the selection, Return opens the item.
    private func keyPressed(_ key: KeyEquivalent) -> Bool {
        if key == .return {
            if open(selection), !docked { dismissWindow(id: Self.windowID) }
            return true
        }
        let list = entries
        guard !list.isEmpty else { return false }
        let current = list.lastIndex { selection.contains($0.id) }
        let next = key == .upArrow ? max((current ?? list.count) - 1, 0) : min((current ?? -1) + 1, list.count - 1)
        selection = [list[next].id]
        selectionAnchor = list[next].id
        return true
    }

    /// A click on an item: alone, ⌘ adds or takes it away, ⇧ takes the run from the last one clicked.
    fileprivate func click(_ entry: PlaylistStore.Entry) {
        itemsFocused = true
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
            selectionAnchor = entry.id
        } else if flags.contains(.shift), let anchor = selectionAnchor,
                  let a = entries.firstIndex(where: { $0.id == anchor }), let b = entries.firstIndex(where: { $0.id == entry.id }) {
            selection = Set(entries[min(a, b)...max(a, b)].map(\.id))
        } else {
            selection = [entry.id]
            selectionAnchor = entry.id
        }
    }

    fileprivate func doubleClick(_ entry: PlaylistStore.Entry) {
        selection = [entry.id]
        if open([entry.id]), !docked { dismissWindow(id: Self.windowID) }
    }

    /// The items' context menu (all view modes).
    @ViewBuilder
    fileprivate func entryMenu(_ ids: Set<UUID>) -> some View {
        if showsAll { allEntryMenu(ids) } else { listEntryMenu(ids) }
    }

    /// In "All Items": open, put in a playlist, see which playlists hold it, hide one that is in none.
    @ViewBuilder
    private func allEntryMenu(_ ids: Set<UUID>) -> some View {
        let chosen = entries.filter { ids.contains($0.id) }
        Button(tr("열기", "Open")) { open(ids) }.disabled(ids.count != 1)
        externalOpen(chosen)
        Menu(tr("재생 목록에 추가", "Add to Playlist")) {
            ForEach(store.languages, id: \.self) { category in
                Menu(category) {
                    ForEach(store.playlists(in: category)) { list in
                        Button(list.name) {
                            if store.append(chosen, to: list.id) == 0 { NSSound.beep() }
                        }
                    }
                }
            }
        }
        .disabled(chosen.isEmpty)
        if chosen.count == 1, let entry = chosen.first {
            let lists = index.playlists(containing: entry.source)
            Menu(tr("포함된 재생 목록", "In Playlists")) {
                ForEach(lists) { list in
                    Button("\(list.language ?? "") › \(list.name)") {
                        language = list.language ?? store.languages[0]
                        store.activeID = list.id
                        if let e = list.items.first(where: { $0.source == entry.source }) { selection = [e.id] }
                    }
                }
            }
            .disabled(lists.isEmpty)
        }
        Divider()
        Button(tr("삭제…", "Delete…")) { confirmDeleteItems(ids) }.disabled(chosen.isEmpty)
        Button(tr("모든 항목에서 숨기기", "Hide from All Items")) {
            index.hide(chosen.filter { index.playlists(containing: $0.source).isEmpty }.map(\.source))
            selection = []
        }
        .disabled(!chosen.contains { index.playlists(containing: $0.source).isEmpty })
    }

    /// "Open in YouTube / Podcasts" for one online item.
    @ViewBuilder
    private func externalOpen(_ chosen: [PlaylistStore.Entry]) -> some View {
        if chosen.count == 1, let source = MediaSource(string: chosen[0].source),
           let url = source.externalURL, let title = source.externalTitle {
            Button(title) { NSWorkspace.shared.open(url) }
        }
    }

    @ViewBuilder
    private func listEntryMenu(_ ids: Set<UUID>) -> some View {
        // In the iPhone's order: open in YouTube / Podcasts, study status, then archive, remove, delete.
        Button(tr("열기", "Open")) { open(ids) }.disabled(ids.count != 1)
        externalOpen(entries.filter { ids.contains($0.id) })
        Divider()
        // Study status: a check on the one all the chosen items have.
        let chosen = entries.filter { ids.contains($0.id) }
        ForEach(PlaylistStore.StudyStatus.allCases) { status in
            Button {
                store.setStatus(ids, to: status)
            } label: {
                if !chosen.isEmpty, chosen.allSatisfy({ $0.studyStatus == status }) {
                    Label(status.title, systemImage: "checkmark")
                } else {
                    Text(status.title)
                }
            }
            .disabled(ids.isEmpty)
        }
        Divider()
        if store.active.language != PlaylistStore.archiveCategory {
            Button(tr("Archive로 옮기기", "Move to Archive")) {
                store.moveToArchive(ids)
                selection = []
            }
            .disabled(ids.isEmpty)
            .help(tr("Archive 분류에서 원래 분류 이름의 재생 목록으로 옮깁니다(없으면 만듭니다)",
                     "Moves to the playlist named after its category in the Archive category (made if missing)"))
        }
        Button(tr("재생 목록에서 제거", "Remove from Playlist")) { remove(ids) }.disabled(ids.isEmpty)
        Button(tr("삭제…", "Delete…")) { confirmDeleteItems(ids) }.disabled(ids.isEmpty)
        Divider()
        Button(tr("링크 추가…", "Add Link…")) { askForLinks() }.disabled(!showsActive)
    }

    // MARK: Details

    /// Default widths of the details columns.
    fileprivate enum Column {
        static let title: CGFloat = 140   // at least
        static let source: CGFloat = 70
        static let time: CGFloat = 104
        static let sentence: CGFloat = 72
        static let percent: CGFloat = 40
        static let progress: CGFloat = 70
        static let status: CGFloat = 80
    }

    private var detailsHeader: some View {
        HStack(spacing: 0) {
            Text(tr("제목", "Title")).frame(minWidth: Column.title, maxWidth: .infinity, alignment: .leading)
            resizeHandle($sourceWidth)
            Text(tr("출처", "Source")).frame(width: widths.source, alignment: .leading)
            resizeHandle($timeWidth)
            Text(tr("재생 / 길이", "Time / Length")).frame(width: widths.time, alignment: .trailing)
            resizeHandle($sentenceWidth)
            Text(tr("문장", "Sentence")).frame(width: widths.sentence, alignment: .trailing)
            resizeHandle($percentWidth)
            Text("%").frame(width: widths.percent, alignment: .trailing)
            resizeHandle($progressWidth)
            Text(tr("진행", "Progress")).frame(width: widths.progress, alignment: .leading)
            resizeHandle($statusWidth)
            Text(tr("상태", "Status")).frame(width: widths.status, alignment: .leading)
        }
        .lineLimit(1)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)  // the list rows' inset
        .padding(.vertical, 4)
    }

    /// The line between two columns: drag it to change the width of the column on its left.
    private func columnDivider(_ width: Binding<Double>, range: ClosedRange<Double>) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.15))
            .frame(width: 1)
            .padding(.horizontal, 0.5)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = columnResizeStart ?? width.wrappedValue
                                columnResizeStart = start
                                width.wrappedValue = min(max(start + value.translation.width, range.lowerBound), range.upperBound).rounded()
                            }
                            .onEnded { _ in columnResizeStart = nil }
                    )
            }
    }

    /// The gap before a column in the header: drag it left to widen that column, right to narrow it.
    private func resizeHandle(_ width: Binding<Double>) -> some View {
        Divider()
            .frame(width: DetailWidths.gap, height: 14)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = resizeStart ?? width.wrappedValue
                        resizeStart = start
                        width.wrappedValue = min(max(start - value.translation.width, 36), 320).rounded()
                    }
                    .onEnded { _ in resizeStart = nil }
            )
    }

    private func detailsRow(_ entry: PlaylistStore.Entry) -> some View {
        DetailsRow(entry: entry, model: model, playback: model.playback, widths: widths)
    }

    // MARK: Thumbnails

    private var thumbnailGrid: some View {
        ScrollView(.vertical) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 168, maximum: 220), spacing: 12)], spacing: 14) {
                ForEach(entries) { entry in
                    thumbnailCell(entry)
                }
            }
            .coordinateSpace(.named(Self.itemSpace))
            .onDrop(of: [.plainText, .utf8PlainText, .text], delegate: ItemReorder(view: self, grid: true))
            .padding(8)
        }
        .contentShape(Rectangle())
        .onTapGesture { selection = []; itemsFocused = true }  // a click on the empty space clears the selection
        .contextMenu { entryMenu(selection) }  // on the empty space: the selected items, Add Link…
    }

    private func thumbnailCell(_ entry: PlaylistStore.Entry) -> some View {
        thumbnailContent(entry).help(entry.title).modifier(ItemInteractions(view: self, entry: entry))
    }

    fileprivate func thumbnailContent(_ entry: PlaylistStore.Entry) -> some View {
        let source = entry.mediaSource
        let current = source != nil && source == model.source
        let selected = selection.contains(entry.id)
        return VStack(alignment: .leading, spacing: 5) {
            EntryThumbnail(source: source)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topTrailing) {
                    Image(systemName: entry.studyStatus.systemImage)
                        .foregroundStyle(entry.studyStatus.color)
                        .padding(4)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(5)
                }
                .overlay(alignment: .bottomLeading) {
                    if current {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4))
                            .padding(5)
                    }
                }
            Text(entry.title)
                .font(.caption.weight(current ? .semibold : .regular))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .opacity(source?.isMissing == true ? 0.4 : 1)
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
        guard ids.count == 1, let entry = entries.first(where: { ids.contains($0.id) }) else { return false }
        model.openPlaylistEntry(entry)  // a missing file is reported instead, and the window stays
        return entry.mediaSource?.isMissing == false
    }

    /// Delete…: asks once, then the items and every file kept for them go (`MediaIndex.delete`).
    private func confirmDeleteItems(_ ids: Set<UUID>) {
        let chosen = entries.filter { ids.contains($0.id) }
        let sources = chosen.compactMap(\.mediaSource)
        guard !sources.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = chosen.count == 1
            ? tr("'\(chosen[0].title)'을(를) 삭제할까요?", "Delete '\(chosen[0].title)'?")
            : tr("항목 \(chosen.count)개를 삭제할까요?", "Delete \(chosen.count) items?")
        alert.informativeText = MediaIndex.deletionNote(sources)
        alert.addButton(withTitle: tr("삭제", "Delete"))
        alert.addButton(withTitle: tr("취소", "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let failed = index.delete(sources)
        selection = []
        if failed.isEmpty {
            model.infoMessage = tr("\(sources.count)개 항목을 삭제했습니다(휴지통에서 되살릴 수 있습니다).",
                                   "Deleted \(sources.count) items (they can be restored from the Trash).")
        } else {
            model.errorMessage = tr("일부 파일을 지우지 못했습니다:\n", "Some files could not be deleted:\n") + failed.joined(separator: "\n")
        }
    }

    private func remove(_ ids: Set<UUID>) {
        guard !showsAll else { NSSound.beep(); return }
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
        let board = NSPasteboard.general
        var urls = (board.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        let text = ([board.string(forType: .string) ?? ""] + urls.map(\.absoluteString)).joined(separator: "\n")
        // A YouTube playlist link becomes a playlist of its own in this category (the active list's in All Items).
        if importPlaylists(in: text) { return }
        guard showsActive else { NSSound.beep(); return }  // an empty category: no list to paste into
        urls += Self.links(in: board.string(forType: .string) ?? "")
        if !add(urls) {
            NSSound.beep()  // nothing usable, or all already listed
        }
    }

    /// YouTube playlist links in some text: each becomes a playlist named after it in the shown category (only new
    /// videos are added to a list of that name). Returns false when there are none.
    private func importPlaylists(in text: String) -> Bool {
        var seen = Set<String>()
        let links = text.split(whereSeparator: { $0.isNewline || $0 == " " }).map(String.init)
            .filter { MediaSource.youtubePlaylistID(in: $0).map { seen.insert($0).inserted } ?? false }
        guard !links.isEmpty else { return false }
        let category = language.isEmpty || showsAll ? (store.active.language ?? store.languages[0]) : language
        model.infoMessage = tr("YouTube 재생 목록을 읽는 중…", "Reading the YouTube playlist…")
        for link in links {
            Task {
                do {
                    if let done = try await PlaylistImport.add(link, category: category) {
                        model.infoMessage = done.message
                        store.activeID = done.playlist  // show it
                    } else {
                        model.infoMessage = nil
                    }
                } catch {
                    model.errorMessage = tr("재생 목록을 추가하지 못했습니다: \(error.localizedDescription)",
                                            "Couldn't add the playlist: \(error.localizedDescription)")
                }
            }
        }
        return true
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
            keepsCategory = id == store.activeID  // the last list of the category: the category stays on show, empty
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
        Button(PlaylistDock.shared.isDocked && PlaylistDock.shared.shown ? tr("재생 목록 감추기", "Hide Playlist")
                                                                          : tr("재생 목록 보기", "Show Playlist")) {
            PlaylistDock.shared.show(openWindow)
        }
        .keyboardShortcut("l")
        Menu(tr("재생 목록 위치", "Playlist Position")) {
            ForEach(PlaylistDock.Edge.allCases) { edge in
                Toggle(edge.title, isOn: Binding(get: { PlaylistDock.shared.edge == edge },
                                                 set: { _ in PlaylistDock.shared.move(to: edge, openWindow) }))
            }
        }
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

/// A drag in the left or middle column: rows' frames, the reorder under way, the dragged row drawn under the
/// pointer (`ColumnGhostView` only reads where), and the row an item or playlist would be dropped on.
@Observable final class ColumnDrag {
    /// The dragged row is hidden in the column (its ghost stands for it).
    var reordering = false
    var hover: String?
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored var startFrames: [String: CGRect]?
    @ObservationIgnored var startOrder: [String]?
    @ObservationIgnored var heard = Date.distantPast
    @ObservationIgnored var key: String?
}

/// A row that can be dragged (an empty system picture: the column draws it), whose frame the column keeps.
private struct ColumnDragSource: ViewModifier {
    let state: ColumnDrag
    let ghost: WindowGhost
    let key: String
    let space: String
    let kind: Drag.Kind
    let picture: () -> AnyView

    func body(content: Content) -> some View {
        content
            .onDrag {
                Drag.begin(kind)
                state.key = key
                state.startFrames = nil
                state.startOrder = nil
                ghost.begin(picture(), key: key)
                let payload: String = switch kind {
                case .playlist(let id): Drag.playlist(id)
                case .category(let name): "cutrepeater-category:" + name
                default: ""
                }
                return NSItemProvider(object: payload as NSString)
            } preview: {
                Color.clear.frame(width: 1, height: 1)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { state.frames[key] = $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(WindowGhost.space)) } action: { ghost.frames[key] = $0 }
            .opacity(state.reordering && state.key == key ? 0 : 1)
    }
}

/// The drop target of the left or middle column. Rows of its own kind are reordered as on the phone: the list
/// takes the new order while the pointer moves (the others make room), counting the others above the pointer
/// where they stood when the drag began. Other things (`accepts`) are dropped on the row under the pointer.
private struct ColumnDrop: DropDelegate {
    let state: ColumnDrag
    let ghost: WindowGhost
    let space: String
    let reorders: (Drag.Kind) -> Bool
    let keys: () -> [String]
    let apply: ([String]) -> Void
    let accepts: (Drag.Kind) -> Bool
    let hovered: (String?) -> Void
    let dropped: (String) -> Bool

    private var reordering: Bool { reorders(Drag.kind) && state.key.map { keys().contains($0) } == true }

    func validateDrop(info: DropInfo) -> Bool { reordering || accepts(Drag.kind) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let p = info.location
        state.heard = Date()
        if reordering, let key = state.key {
            if state.startFrames == nil {
                state.startFrames = state.frames
                state.startOrder = keys()
                state.reordering = true
            }
            let frames = state.startFrames ?? [:]
            let others = (state.startOrder ?? []).filter { $0 != key }
            let index = others.filter { frames[$0].map { $0.midY < p.y } ?? false }.count
            var order = others
            order.insert(key, at: min(index, order.count))
            if order != keys() { withAnimation(.snappy(duration: 0.22)) { apply(order) } }
            return DropProposal(operation: .move)
        }
        guard accepts(Drag.kind) else { return DropProposal(operation: .forbidden) }
        let row = keys().first { state.frames[$0]?.contains(p) == true }
        if state.hover != row {
            state.hover = row
            hovered(row)
        }
        return DropProposal(operation: row == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        if state.hover != nil {
            state.hover = nil
            hovered(nil)
        }
        let state = state
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard Date().timeIntervalSince(state.heard) > 0.24 else { return }
            state.reordering = false
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        if reordering, let key = state.key {
            // The ghost moves into the row's new place, then the row itself shows there.
            let state = state
            ghost.land(key) { state.reordering = false }
            return true
        }
        let row = state.hover
        state.hover = nil
        hovered(nil)
        guard let row else { return false }
        return dropped(row)
    }
}

/// What is being dragged in the playlist window, drawn over the whole window under the pointer: an item, a
/// thumbnail, a playlist or a category. The system's drag picture is empty, so a drop in its own list shows only
/// this moving into its new place (`land`); elsewhere (on a playlist, a category, or nowhere) it fades.
/// The pointer is read from `NSEvent.mouseLocation` (drop targets only hear of it over themselves).
/// Only `WindowGhostView` reads where it is, so the window is not redrawn as it moves.
@MainActor @Observable final class WindowGhost {
    static let space = "playlistWindow"
    var picture: AnyView?
    var origin: CGPoint = .zero
    var size: CGSize = .zero
    var opacity = 1.0
    /// Rows', items' and thumbnails' frames in `space`, by key ("item:<ID>", "playlist:<ID>", "category:<name>").
    @ObservationIgnored var frames: [String: CGRect] = [:]
    /// The window's content (this view) in the window, SwiftUI's `.global`.
    @ObservationIgnored var rootGlobal: CGRect = .zero
    @ObservationIgnored private var grab: CGSize = .zero
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var landing = false
    @ObservationIgnored private weak var window: NSWindow?

    func begin(_ picture: AnyView, key: String) {
        guard let frame = frames[key] else { return }
        stop()
        window = NSApp.keyWindow
        landing = false
        self.picture = picture
        size = frame.size
        opacity = 1
        let p = pointer() ?? CGPoint(x: frame.midX, y: frame.midY)
        grab = CGSize(width: p.x - frame.minX, height: p.y - frame.minY)
        origin = frame.origin
        Drag.log.notice("ghost: \(key) frame \(frame.minX), \(frame.minY) \(frame.width)x\(frame.height), pointer \(p.x), \(p.y)")
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        RunLoop.main.add(timer, forMode: .common)  // the drag runs the event-tracking mode
        self.timer = timer
    }

    /// The pointer in `space`.
    private func pointer() -> CGPoint? {
        guard let window, let view = window.contentView else { return nil }
        let v = view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let y = view.isFlipped ? v.y : view.bounds.height - v.y
        return CGPoint(x: v.x - rootGlobal.minX, y: y - rootGlobal.minY)
    }

    private func follow() {
        if NSEvent.pressedMouseButtons & 1 == 0 {
            // Let go: a drop in its own list lands it (`land`, heard just after); anything else, it fades.
            stop()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                if !self.landing { self.fade() }
            }
            return
        }
        if let p = pointer() { origin = CGPoint(x: p.x - grab.width, y: p.y - grab.height) }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Dropped in its own list: moves into the place of `key`, then `done` shows the row itself there.
    func land(_ key: String, done: @escaping () -> Void) {
        landing = true
        stop()
        guard picture != nil, let target = frames[key] else {
            picture = nil
            done()
            return
        }
        withAnimation(.spring(duration: 0.28, bounce: 0.12)) {
            origin = target.origin
        } completion: {
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
                done()
                self.picture = nil
            }
        }
    }

    private func fade() {
        guard picture != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { opacity = 0 } completion: { self.picture = nil }
    }
}

private struct WindowGhostView: View {
    let ghost: WindowGhost

    var body: some View {
        if let picture = ghost.picture {
            picture
                .frame(width: ghost.size.width, height: ghost.size.height)
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .opacity(ghost.opacity)
                .offset(x: ghost.origin.x, y: ghost.origin.y)
                .allowsHitTesting(false)
        }
    }
}

/// Item frames, updated without redrawing the window.
final class FrameBox {
    var frames: [UUID: CGRect] = [:]
}

/// Clicks, double-clicks, the context menu, and dragging (to a playlist, or to a new place) of an item, in every view mode.
private struct ItemInteractions: ViewModifier {
    let view: PlaylistView
    let entry: PlaylistStore.Entry

    private var picture: AnyView {
        view.viewMode == .thumbnails
            ? AnyView(view.thumbnailContent(entry).background(.background, in: RoundedRectangle(cornerRadius: 8)))
            : AnyView(view.itemRowContent(entry).background(.background, in: RoundedRectangle(cornerRadius: 5)))
    }

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .contextMenu { view.entryMenu(view.dragged(entry.id)) }
            .gesture(TapGesture(count: 2).onEnded { view.doubleClick(entry) }
                .exclusively(before: TapGesture().onEnded { view.click(entry) }))
            .onDrag {
                let ids = view.dragged(entry.id)
                Drag.begin(ids, primary: entry.id)
                view.ghost.begin(picture, key: "item:" + entry.id.uuidString)
                return NSItemProvider(object: Drag.entries(ids) as NSString)
            } preview: {
                // Nothing: the window draws the dragged one (`WindowGhost`), and a drop then shows only it moving into
                // place, not the system's picture as well.
                Color.clear.frame(width: 1, height: 1)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PlaylistView.itemSpace)) } action: { frame in
                view.itemFrames.frames[entry.id] = frame
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(WindowGhost.space)) } action: { frame in
                view.ghost.frames["item:" + entry.id.uuidString] = frame
            }
            // The one under the pointer is the ghost; others dragged with it are dimmed.
            .opacity(view.reordering && Drag.current.contains(entry.id) ? (entry.id == Drag.primary ? 0 : 0.35) : 1)
    }
}

/// Reorders the playlist shown (not All Items, not while searching) as on the phone: while the pointer moves, the
/// list itself takes the new order, so the others make room; a drop leaves it there. The place is the number of
/// the others before the pointer where they stood when the drag began (in a grid: rows above it, and those to its
/// left in its row) — counting where they are now would swing back and forth as they move.
private struct ItemReorder: DropDelegate {
    let view: PlaylistView
    let grid: Bool

    private var canReorder: Bool {
        !view.showsAll && view.showsActive && view.search.isEmpty && !Drag.current.isEmpty
            && view.store.active.items.contains { Drag.current.contains($0.id) }
    }

    func validateDrop(info: DropInfo) -> Bool { canReorder }

    func dropEntered(info: DropInfo) {
        Drag.log.notice("reorder: entered, can \(canReorder), dragging \(Drag.current.count)")
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard canReorder else { return DropProposal(operation: .forbidden) }
        Drag.heard = Date()
        if Drag.frames == nil {
            Drag.frames = view.itemFrames.frames
            Drag.order = view.store.active.items.map(\.id)
            view.reordering = true
        }
        let frames = Drag.frames ?? [:]
        let p = info.location
        let others = (Drag.order ?? []).filter { !Drag.current.contains($0) }
        let index = others.filter { id in
            guard let f = frames[id] else { return false }
            return grid ? f.maxY < p.y || (f.minY <= p.y && p.y <= f.maxY && f.midX < p.x) : f.midY < p.y
        }.count
        let moving = (Drag.order ?? []).filter { Drag.current.contains($0) }
        var order = others
        order.insert(contentsOf: moving, at: min(index, order.count))
        if order != view.store.active.items.map(\.id) {
            Drag.log.notice("reorder: to \(index) at \(p.x), \(p.y)")
            withAnimation(.snappy(duration: 0.22)) { view.store.setActiveOrder(order) }
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        // A moment outside (as the items move) does not end it.
        let reordering = view.$reordering
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard Date().timeIntervalSince(Drag.heard) > 0.24 else { return }
            reordering.wrappedValue = false
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        Drag.log.notice("reorder: dropped")
        // The ghost under the pointer moves into the dragged item's new place, then the item itself shows there.
        let reordering = view.$reordering
        if let id = Drag.primary {
            view.ghost.land("item:" + id.uuidString) { reordering.wrappedValue = false }
        } else {
            reordering.wrappedValue = false
        }
        Drag.end()
        return true  // the list already has its new order
    }
}

/// Drag payloads inside the playlist window, as text: "cutrepeater-entries:<id>,<id>" /
/// "cutrepeater-playlist:<id>". Anything else (text dropped from outside) is ignored.
private enum Drag {
    /// The entries being dragged now (a drop target must know them while hovering).
    @MainActor static var current = Set<UUID>()
    /// When a drop target last heard of the drag.
    @MainActor static var heard = Date.distantPast
    /// The items' frames and order when the reorder began.
    @MainActor static var frames: [UUID: CGRect]?
    @MainActor static var order: [UUID]?
    /// The item the drag began on (its picture is the one the pointer carries), and where the pointer holds it.
    @MainActor static var primary: UUID?
    @MainActor static var grab: CGSize?
    static let log = Logger(subsystem: "local.cutrepeater", category: "playlist")

    enum Kind: Equatable { case none, entries, playlist(UUID), category(String) }
    /// What is being dragged now.
    @MainActor static var kind = Kind.none

    @MainActor static func begin(_ kind: Kind) {
        self.kind = kind
        current = []
        primary = nil
        grab = nil
        frames = nil
        order = nil
    }

    @MainActor static func begin(_ ids: Set<UUID>, primary: UUID? = nil) {
        kind = .entries
        current = ids
        self.primary = primary
        grab = nil
        frames = nil
        order = nil
        log.notice("reorder: drag began with \(ids.count)")
    }

    @MainActor static func end() {
        frames = nil
        order = nil
    }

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

extension MediaSource {
    /// Where it comes from, for the playlist's details.
    var kindTitle: String {
        switch self {
        case .youtube: "YouTube"
        case .podcast: tr("팟캐스트", "Podcast")
        case .file(let url): MediaService.videoExtensions.contains(url.pathExtension.lowercased()) ? tr("영상 파일", "Video file") : tr("음성 파일", "Audio file")
        }
    }
}

/// A playlist item's picture: the YouTube thumbnail, a frame of a video file, or its kind's symbol.
private struct EntryThumbnail: View {
    let source: MediaSource?
    @ViewState private var frame: NSImage?

    /// Video-file frames already made, by path.
    @MainActor private static var frames: [String: NSImage] = [:]

    var body: some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.08))
            if let id = source?.youtubeID, let url = URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    symbol
                }
            } else if let frame {
                Image(nsImage: frame).resizable().scaledToFill()
            } else {
                symbol
            }
        }
        .task(id: source?.persistString) { await loadFrame() }
    }

    private var symbol: some View {
        Image(systemName: source?.systemImage ?? "questionmark")
            .font(.system(size: 28))
            .foregroundStyle(.secondary)
    }

    private func loadFrame() async {
        guard case .file(let url) = source, !source!.isMissing,
              MediaService.videoExtensions.contains(url.pathExtension.lowercased()) else { return }
        if let cached = Self.frames[url.path] { frame = cached; return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 440, height: 248)
        let duration = (try? await generator.asset.load(.duration).seconds) ?? 0
        let at = CMTime(seconds: duration > 0 ? duration * 0.1 : 1, preferredTimescale: 600)
        guard let (cg, _) = try? await generator.image(at: at) else { return }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        Self.frames[url.path] = image
        frame = image
    }
}

/// A row of the playlist's details. Its own view, so that only the open item's row follows the
/// playing position; the others read their saved position once.
private struct DetailsRow: View {
    let entry: PlaylistStore.Entry
    let model: ProjectModel
    let playback: PlaybackController
    let widths: DetailWidths
    @ViewState private var savedPosition: Double?
    @ViewState private var savedSentence: (number: Int, count: Int)?

    private typealias Column = PlaylistView.Column

    var body: some View {
        let source = entry.mediaSource
        let current = source != nil && source == model.source
        let missing = source?.isMissing == true
        let length = current ? model.duration : (entry.duration ?? 0)
        let position = current ? playback.currentTime : savedPosition
        let progress: Double? = length > 0 ? position.map { min(max($0 / length, 0), 1) } : nil
        // The open item: where it plays now (once its waveform, and so its sentences, are made).
        let sentence = !current ? savedSentence
            : model.envelope == nil ? nil : (number: playback.currentSegment + 1, count: model.sentenceCount)
        HStack(spacing: DetailWidths.gap) {
            HStack(spacing: 6) {
                Image(systemName: current ? "speaker.wave.2.fill" : (source?.systemImage ?? "questionmark"))
                    .foregroundStyle(current ? Color.accentColor : .secondary)
                    .frame(width: 16)
                Text(missing ? tr("\(entry.title) (없음)", "\(entry.title) (missing)") : entry.title)
                    .fontWeight(current ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(minWidth: Column.title, maxWidth: .infinity, alignment: .leading)
            Text(source?.kindTitle ?? "—").lineLimit(1).frame(width: widths.source, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(length > 0 ? "\(position.map(Self.format) ?? "—") / \(Self.format(length))" : "—")
                .monospacedDigit().lineLimit(1)
                .frame(width: widths.time, alignment: .trailing)
                .foregroundStyle(.secondary)
            Text(sentence.map { "\($0.number) / \($0.count)" } ?? "—")
                .monospacedDigit().lineLimit(1)
                .frame(width: widths.sentence, alignment: .trailing)
                .foregroundStyle(.secondary)
            Text(progress.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
                .monospacedDigit().lineLimit(1)
                .frame(width: widths.percent, alignment: .trailing)
                .foregroundStyle(.secondary)
            ProgressView(value: progress ?? 0).controlSize(.mini)
                .opacity(progress == nil ? 0.4 : 1)
                .frame(width: widths.progress, alignment: .leading)
            Label(entry.studyStatus.title, systemImage: entry.studyStatus.systemImage)
                .font(.caption).lineLimit(1)
                .foregroundStyle(entry.studyStatus.color)
                .frame(width: widths.status, alignment: .leading)
        }
        .opacity(missing ? 0.4 : 1)
        .help(entry.source)
        // The saved position (the sidecar's), read again when the open item changes, since
        // leaving an item saves where it was.
        .task(id: "\(entry.source)|\(model.source?.persistString ?? "")") {
            let sidecar = source.flatMap { SidecarStore.load(for: $0) }
            savedPosition = sidecar?.position ?? (entry.duration != nil ? 0 : nil)
            savedSentence = sidecar?.savedSentence
        }
    }

    static func format(_ t: Double) -> String {
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The details columns' widths (the title takes what is left).
struct DetailWidths: Equatable {
    var source: Double
    var time: Double
    var sentence: Double
    var percent: Double
    var progress: Double
    var status: Double
    /// Between columns: the header's resize handles.
    static let gap: CGFloat = 8
    /// The right column's narrowest width: every column, the gaps and the insets.
    var minWidth: CGFloat {
        PlaylistView.Column.title + source + time + sentence + percent + progress + status + 6 * Self.gap + 2 * 18 + 24
    }
}

/// In its own window: the glass background and the window settings; docked, the panel's own background.
private struct PlaylistWindowChrome: ViewModifier {
    let docked: Bool

    func body(content: Content) -> some View {
        if docked {
            content.scrollContentBackground(.hidden)
        } else {
            content
                .glassWindowBackground()
                .background(PlaylistWindowSetup())
        }
    }
}

/// The playlist window's own settings, applied once it is on screen:
/// - in front of the main window (floating) while the app is active, an ordinary window
///   otherwise, so other apps' windows can cover it and it stays where it is;
/// - its frame saved and restored (`NSWindow Frame PlaylistWindow`). (The columns' widths are
///   PlaylistView's, UserDefaults `playlistCategoryWidth` / `playlistListWidth`.)
private struct PlaylistWindowSetup: NSViewRepresentable {
    func makeNSView(context: Context) -> SetupView { SetupView() }
    func updateNSView(_ view: SetupView, context: Context) {}

    final class SetupView: NSView {
        private var observers: [NSObjectProtocol] = []
        private let dragWatch = DockDragWatch()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            // Docked (e.g. the window restored at launch): the playlist is in the main window instead.
            if PlaylistDock.shared.isDocked {
                DispatchQueue.main.async { [weak window] in window?.close() }
                return
            }
            PlaylistDock.floatingWindow = window
            window.level = NSApp.isActive ? .floating : .normal
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { window?.level = .floating }
            })
            observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { window?.level = .normal }
            })
            // Dragged by its title bar: dock it when let go at an edge of the main window.
            observers.append(center.addObserver(forName: NSWindow.willMoveNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    if let window, NSEvent.pressedMouseButtons & 1 != 0 { self?.dragWatch.start(window) }
                }
            })
            window.setFrameAutosaveName("PlaylistWindow")
            // SwiftUI sizes the window after it appears: put the saved frame back once it has.
            // Undocked by dragging the panel's header away: the title bar goes under the pointer.
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                window.setFrameUsingName("PlaylistWindow")
                if let point = PlaylistDock.shared.floatAt {
                    PlaylistDock.shared.floatAt = nil
                    window.setFrameTopLeftPoint(NSPoint(x: point.x - window.frame.width / 2, y: point.y + 14))
                }
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
