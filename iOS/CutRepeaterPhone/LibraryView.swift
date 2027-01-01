import SwiftUI
import UniformTypeIdentifiers

/// The library on one screen: category chips, the category's playlists as cards, the chosen playlist's items
/// (thumbnail, length, progress, study status; long press to change it), and the playing item as a pill.
struct LibraryView: View {
    @Bindable private var store = LibraryStore.shared
    @State private var picking = false
    @State private var playing = false
    @AppStorage("libraryCategory") private var category = ""
    @AppStorage("libraryPlaylist") private var playlistID = ""
    /// Category and playlist edits (long press menus), as in the Mac's playlist window.
    @State private var naming: Naming?
    @State private var nameText = ""
    @State private var deleting: Deleting?
    @State private var emptyMenu = false
    @State private var deletingItem: (entry: PlaylistStore.Entry, playlist: UUID)?
    /// A chip, card or row being dragged to a new place: shown there while it is dragged (the others make room).
    @MainActor private static var reorderTested = false
    @State private var reorder: Reorder?
    /// The playlist card an item is held over (dropping moves it there).
    @State private var dropTarget: String?
    /// The category chip an item is held over (its playlists come up).
    @State private var chipTarget: String?
    /// Where the chips, cards and rows are, each in its row or list (for the place under the finger).
    @State private var frames: [String: CGRect] = [:]

    enum Naming {
        case newCategory, renameCategory(String), newPlaylist(category: String), renamePlaylist(UUID)
        var title: String {
            switch self {
            case .newCategory: tr("새 분류", "New Category")
            case .renameCategory: tr("분류 이름 바꾸기", "Rename Category")
            case .newPlaylist: tr("새 재생 목록", "New Playlist")
            case .renamePlaylist: tr("재생 목록 이름 바꾸기", "Rename Playlist")
            }
        }
    }

    enum Deleting {
        case category(String), playlist(UUID)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.ground.ignoresSafeArea()
            if store.folder == nil {
                empty(tr("폴더를 고르세요", "Choose the Folder"),
                      tr("iCloud Drive의 CutRepeater 폴더를 고르세요. 맥의 파일 메뉴 → 아이폰 앱과 동기화가 만든 폴더입니다.",
                         "Choose the CutRepeater folder in iCloud Drive, made by File ▸ Sync with iPhone App on the Mac."),
                      button: true)
            } else if let error = store.errorMessage, store.library == nil {
                empty(tr("목록이 없습니다", "No Playlists"), error, button: false)
            } else {
                content
            }
            VStack(spacing: 8) {
                backgroundWork
                MiniPlayer { playing = true }
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        }
        .overlay(alignment: .top) {
            if store.library != nil, let error = store.errorMessage {
                Toast(text: error).padding(.top, 8).padding(.horizontal, 16)
                    .onTapGesture { store.errorMessage = nil }
                    .task(id: error) {
                        try? await Task.sleep(for: .seconds(4))
                        if store.errorMessage == error { store.errorMessage = nil }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: store.errorMessage)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { store.choose(url) }
        }
        // A clear presentation: pulled down, the player shows the library behind it.
        .fullScreenCover(isPresented: $playing) { PlayerScreen().presentationBackground(.clear) }
        .alert(naming?.title ?? "", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField(tr("이름", "Name"), text: $nameText)
            Button(tr("취소", "Cancel"), role: .cancel) { naming = nil }
            Button(tr("확인", "OK")) { commitName() }
        }
        .alert(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button(tr("취소", "Cancel"), role: .cancel) { deleting = nil }
            Button(tr("삭제", "Delete"), role: .destructive) { commitDelete() }
        } message: {
            Text(deleteMessage)
        }
        .alert(tr("'\(deletingItem?.entry.title ?? "")'을(를) 삭제할까요?", "Delete '\(deletingItem?.entry.title ?? "")'?"),
               isPresented: Binding(get: { deletingItem != nil }, set: { if !$0 { deletingItem = nil } })) {
            Button(tr("취소", "Cancel"), role: .cancel) { deletingItem = nil }
            Button(tr("삭제", "Delete"), role: .destructive) {
                if let item = deletingItem { store.deleteItem(item.entry, in: item.playlist) }
                deletingItem = nil
            }
        } message: {
            Text(tr("모든 재생 목록에서 제거하고 이 항목의 파일(구분선·북마크·자막·파형, 팟캐스트 오디오)을 아이폰과 맥에서 모두 지웁니다. 맥의 파일은 휴지통으로 갑니다.",
                    "It leaves every playlist, and its files (boundaries, bookmarks, subtitles, waveform, podcast audio) are deleted on the iPhone and the Mac. Files on the Mac go to the Trash."))
        }
        .confirmationDialog(tr("분류", "Category"), isPresented: $emptyMenu) {
            Button(tr("새 분류", "New Category")) { ask(.newCategory) }
        }
        .task(id: store.library?.exported) { openForTest() }
    }

    /// Items being prepared in the background (subtitles, waveform, sentences): the first with its step, and how
    /// many more.
    @ViewBuilder private var backgroundWork: some View {
        let work = PhonePreparer.shared.stage.sorted { $0.key < $1.key }
        if let (source, step) = work.first {
            let title = store.library?.playlists.lazy.flatMap(\.items).first { $0.source == source }?.title ?? source
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini).tint(Theme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.weight(.medium)).lineLimit(1)
                    Text(step + "…" + (work.count > 1 ? tr(" · 외 \(work.count - 1)개", " · \(work.count - 1) more") : ""))
                        .font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .glassPanel(cornerRadius: 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var content: some View {
        GeometryReader { geo in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                chips.padding(.top, 22)
                playlistCards.padding(.top, 18)
                if let list = currentPlaylist {
                    HStack(alignment: .center) {
                        Text(list.name).font(.system(size: 20, weight: .bold))
                        Spacer()
                        Text(tr("길게 눌러 메뉴", "Long press: menu")).font(.footnote).foregroundStyle(Theme.muted)
                        // A copied YouTube or Apple Podcasts link (PasteButton: no paste permission prompt). As text
                        // or as a URL: the Podcasts app's Copy Link puts only a URL on the pasteboard.
                        PasteButton(supportedContentTypes: [.url, .plainText, .text]) { providers in
                            Task { @MainActor in
                                var links: [String] = []
                                for provider in providers { links += await Self.links(in: provider) }
                                await store.addLinks(links, to: list.id)
                            }
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonBorderShape(.capsule)
                        .tint(Theme.accent)
                        .controlSize(.small)
                    }
                    .padding(.top, 26)
                    items(list).padding(.top, 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 110)
            .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .topLeading)
            // Empty space (not a chip, card or row): long press for a new category.
            .background(Color.clear.contentShape(Rectangle()).onLongPressGesture { emptyMenu = true })
        }
        .refreshable { store.reload() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("CutRepeater").font(.system(size: 30, weight: .bold)).kerning(-0.5)
                Spacer()
                IconButton(systemImage: "folder", label: tr("동기화 폴더", "Sync folder"), size: 44, bordered: true) { picking = true }
            }
            if let exported = store.library?.exported {
                Text(tr("맥과 동기화 · ", "Synced with Mac · ") + exported.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote.monospacedDigit()).foregroundStyle(Theme.muted)
            }
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(placed(store.categories, kind: "cat", id: { $0 }), id: \.self) { name in
                    Chip(title: name, selected: name == currentCategory, targeted: chipTarget == name,
                         count: store.playlists(in: name).count) {
                        category = name
                        playlistID = store.playlists(in: name).first?.id.uuidString ?? ""
                    }
                    .reorderItem(kind: "cat", id: name, dragging: reorder, frames: $frames)
                    .contextMenu {
                        Button { ask(.newPlaylist(category: name)) } label: {
                            Label(tr("새 재생 목록", "New Playlist"), systemImage: "plus")
                        }
                        Button { ask(.renameCategory(name), text: name) } label: {
                            Label(tr("이름 바꾸기", "Rename"), systemImage: "pencil")
                        }
                        Button(role: .destructive) { deleting = .category(name) } label: {
                            Label(tr("삭제", "Delete"), systemImage: "trash")
                        }
                    }
                }
            }
            .reorderDrop(kind: "cat", axis: .horizontal, order: store.categories, frames: frames, reorder: $reorder,
                         into: $chipTarget, springItem: { name in
                             // An item held over a category a moment: its playlists come up, to drop it on one.
                             Task {
                                 try? await Task.sleep(for: .milliseconds(350))
                                 guard chipTarget == name, name != currentCategory else { return }
                                 withAnimation(.snappy(duration: 0.22)) {
                                     category = name
                                     playlistID = store.playlists(in: name).first?.id.uuidString ?? ""
                                 }
                             }
                         }) {
                store.moveCategory($0, to: $1)
            }
        }
    }

    private var playlistCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(placed(store.playlists(in: currentCategory), kind: "pl", id: { $0.id.uuidString })) { list in
                    let selected = list.id == currentPlaylist?.id
                    Button { playlistID = list.id.uuidString } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(list.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                            Text(summary(list)).font(.footnote).foregroundStyle(Theme.muted)
                        }
                        .frame(minWidth: 130, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 12).fill(Theme.selected)
                                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent.opacity(0.45)))
                            }
                        }
                        .overlay {
                            // An item held over it: let go to move it into this playlist.
                            if dropTarget == list.id.uuidString {
                                RoundedRectangle(cornerRadius: 12).fill(Theme.accent.opacity(0.18))
                                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: 2))
                            }
                        }
                        .glassPanel(cornerRadius: 12)
                    }
                    .buttonStyle(.plain)
                    .reorderItem(kind: "pl", id: list.id.uuidString, dragging: reorder, frames: $frames)
                    .contextMenu {
                        Button { ask(.renamePlaylist(list.id), text: list.name) } label: {
                            Label(tr("이름 바꾸기", "Rename"), systemImage: "pencil")
                        }
                        Button(role: .destructive) { deleting = .playlist(list.id) } label: {
                            Label(tr("삭제", "Delete"), systemImage: "trash")
                        }
                    }
                }
            }
            .reorderDrop(kind: "pl", axis: .horizontal, order: store.playlists(in: currentCategory).map(\.id.uuidString),
                         frames: frames, reorder: $reorder, into: $dropTarget, takeItem: { entry, target in
                             if let entry = UUID(uuidString: entry), let target = UUID(uuidString: target) {
                                 withAnimation(.snappy(duration: 0.25)) { store.moveEntry(entry, to: target) }
                             }
                         }) { id, index in
                if let id = UUID(uuidString: id) { store.movePlaylist(id, to: index) }
            }
        }
    }

    private func items(_ list: PlaylistStore.Playlist) -> some View {
        let shown = placed(list.items, kind: "item", id: { $0.id.uuidString })
        return VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, entry in
                let sent = store.itemDir(entry) != nil
                Button {
                    // A tap plays at once; an item not prepared yet is prepared meanwhile (`PhonePlayer.openDraft`).
                    guard sent || entry.mediaSource?.isOnline == true else {
                        store.errorMessage = tr("파일은 맥에서 보내야 합니다. 맥에서 한 번 열면 다음 동기화 때 옵니다.",
                                                "Files come from the Mac: open it once there and it is sent with the next sync.")
                        return
                    }
                    PhonePlayer.shared.open(entry, in: list.id, play: true)
                    playing = true
                } label: {
                    EntryRow(entry: entry, sent: sent, study: store.study(entry),
                             preparing: PhonePreparer.shared.stage[entry.source])
                }
                .buttonStyle(.plain)
                .reorderItem(kind: "item", id: entry.id.uuidString, dragging: reorder, frames: $frames)
                .contextMenu {
                    if let source = MediaSource(string: entry.source), let url = source.externalURL,
                       let title = source.externalTitle {
                        Button { UIApplication.shared.open(url) } label: {
                            Label(title, systemImage: source.isPodcast ? "antenna.radiowaves.left.and.right" : "play.rectangle")
                        }
                        Divider()
                    }
                    ForEach(PlaylistStore.StudyStatus.allCases) { status in
                        Button { store.setStatus(entry.id, to: status) } label: {
                            Label(status.title, systemImage: entry.studyStatus == status ? "checkmark" : status.systemImage)
                        }
                    }
                    Divider()
                    if list.language != PlaylistStore.archiveCategory {
                        Button { withAnimation(.snappy) { store.moveToArchive(entry.id) } } label: {
                            Label(tr("Archive로 옮기기", "Move to Archive"), systemImage: "archivebox")
                        }
                    }
                    Button { store.remove(entry.id, from: list.id) } label: {
                        Label(tr("재생 목록에서 제거", "Remove from Playlist"), systemImage: "minus.circle")
                    }
                    Button(role: .destructive) { deletingItem = (entry, list.id) } label: {
                        Label(tr("삭제", "Delete"), systemImage: "trash")
                    }
                }
                if i < shown.count - 1 { Divider().overlay(Color.white.opacity(0.08)) }
            }
        }
        .reorderDrop(kind: "item", axis: .vertical, order: list.items.map(\.id.uuidString), frames: frames, reorder: $reorder) { id, index in
            if let id = UUID(uuidString: id) { store.moveItem(id, to: index, in: list.id) }
        }
        .glassPanel()
    }

    /// `items` as shown: the one being dragged already in the place it would go.
    private func placed<T>(_ items: [T], kind: String, id: (T) -> String) -> [T] {
        guard let reorder, reorder.kind == kind, let from = items.firstIndex(where: { id($0) == reorder.id }) else { return items }
        var items = items
        let item = items.remove(at: from)
        items.insert(item, at: min(reorder.index, items.count))
        return items
    }

    /// The links a pasted item holds: a URL, or the words of a text.
    private static func links(in provider: NSItemProvider) async -> [String] {
        if provider.canLoadObject(ofClass: URL.self),
           let url = await withCheckedContinuation({ c in _ = provider.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) } }) {
            return [url.absoluteString]
        }
        if provider.canLoadObject(ofClass: String.self),
           let text = await withCheckedContinuation({ c in _ = provider.loadObject(ofClass: String.self) { text, _ in c.resume(returning: text) } }) {
            return text.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        return []
    }

    // MARK: Category and playlist edits

    private func ask(_ what: Naming, text: String = "") {
        nameText = text
        naming = what
    }

    private func commitName() {
        guard let what = naming else { return }
        naming = nil
        switch what {
        case .newCategory:
            if store.newCategory(nameText) {
                category = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
                playlistID = ""
            }
        case .renameCategory(let old):
            store.renameCategory(old, to: nameText)
            if category == old { category = nameText.trimmingCharacters(in: .whitespacesAndNewlines) }
        case .newPlaylist(let cat):
            if let id = store.newPlaylist(nameText, in: cat) {
                category = cat
                playlistID = id.uuidString
            }
        case .renamePlaylist(let id):
            store.renamePlaylist(id, to: nameText)
        }
    }

    private var deleteTitle: String {
        switch deleting {
        case .category(let name): tr("'\(name)' 분류를 지울까요?", "Delete the category '\(name)'?")
        case .playlist(let id): tr("'\(store.playlist(id)?.name ?? "")'을(를) 지울까요?", "Delete '\(store.playlist(id)?.name ?? "")'?")
        case nil: ""
        }
    }

    private var deleteMessage: String {
        switch deleting {
        case .category(let name):
            tr("안의 재생 목록 \(store.playlists(in: name).count)개도 함께 지웁니다(맥에서도). 학습 기록은 남습니다.",
               "Its \(store.playlists(in: name).count) playlists go too (on the Mac as well). Study data stays.")
        case .playlist: tr("목록만 지우며(맥에서도) 학습 기록은 남습니다.", "Only the list goes (on the Mac as well); study data stays.")
        case nil: ""
        }
    }

    private func commitDelete() {
        guard let what = deleting else { return }
        deleting = nil
        switch what {
        case .category(let name): store.deleteCategory(name)
        case .playlist(let id): store.deletePlaylist(id)
        }
    }

    private func summary(_ list: PlaylistStore.Playlist) -> String {
        let done = list.items.filter { $0.studyStatus == .done }.count
        return done > 0 ? tr("\(list.items.count)개 · \(done)개 완료", "\(list.items.count) · \(done) done")
                        : tr("\(list.items.count)개", "\(list.items.count)")
    }

    private var currentCategory: String {
        store.categories.contains(category) ? category : store.categories.first ?? ""
    }

    private var currentPlaylist: PlaylistStore.Playlist? {
        let lists = store.playlists(in: currentCategory)
        return lists.first { $0.id.uuidString == playlistID } ?? lists.first
    }

    private func empty(_ title: String, _ text: String, button: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: button ? "folder" : "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(Theme.accent)
            Text(title).font(.title3.weight(.semibold))
            Text(text).font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            if button {
                Button(tr("폴더 고르기", "Choose Folder")) { picking = true }
                    .font(.headline).foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 22).frame(height: 44)
                    .background(Capsule().fill(Theme.accent))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// `-openEntry <playlist>,<item>` (launch argument, for the simulator): opens that item in the player.
    private func openForTest() {
        // Screen test: -testAddLink <link> adds it to the first playlist as a paste would (writes playlists.json).
        if let link = UserDefaults.standard.string(forKey: "testAddLink"), let list = store.library?.playlists.first {
            UserDefaults.standard.removeObject(forKey: "testAddLink")
            Task { print("added", await store.addLinks([link], to: list.id)) }
        }
        // -testListEdits YES makes, renames and deletes a category and playlists (writes playlists.json).
        if UserDefaults.standard.bool(forKey: "testListEdits"), store.library != nil {
            UserDefaults.standard.removeObject(forKey: "testListEdits")
            store.newCategory("Temp")
            if let a = store.newPlaylist("A", in: "Temp"), let b = store.newPlaylist("B", in: "Temp") {
                store.renamePlaylist(a, to: "A2")
                store.deletePlaylist(b)
            }
            store.renameCategory("Temp", to: "Temp2")
            store.newCategory("Gone")
            store.deleteCategory("Gone")
            print("categories", store.categories, "Temp2 lists", store.playlists(in: "Temp2").map(\.name),
                  "edits", store.library?.edits?.map(\.kind.rawValue) ?? [])
        }
        // -testReorder YES moves the first playlist's last item to the top and the last category first (writes playlists.json).
        if UserDefaults.standard.bool(forKey: "testReorder"), !Self.reorderTested, let list = store.library?.playlists.first, list.items.count > 1 {
            Self.reorderTested = true  // once: a launch argument stays in UserDefaults
            store.moveItem(list.items.last!.id, to: 0, in: list.id)
            let cats = store.categories
            if cats.count > 1 { store.moveCategory(cats.last!, to: 0) }
            print("reordered items", store.playlist(list.id)?.items.map { $0.title.prefix(20) } ?? [], "categories", store.categories,
                  "edits", store.library?.edits?.map(\.kind.rawValue) ?? [])
        }
        // -testPrepare YES prepares every item of the first playlist not sent yet (writes the item folders).
        if UserDefaults.standard.bool(forKey: "testPrepare"), let list = store.library?.playlists.first {
            UserDefaults.standard.removeObject(forKey: "testPrepare")
            for entry in list.items where store.itemDir(entry) == nil {
                let start = Date()
                PhonePreparer.shared.prepare(entry) {
                    print("prepared", entry.source, String(format: "%.1fs", Date().timeIntervalSince(start)))
                }
            }
        }
        guard let arg = UserDefaults.standard.string(forKey: "openEntry"), let library = store.library else { return }
        let n = arg.split(separator: ",").compactMap { Int($0) }
        guard n.count == 2, library.playlists.indices.contains(n[0]),
              library.playlists[n[0]].items.indices.contains(n[1]) else { return }
        let list = library.playlists[n[0]]
        let player = PhonePlayer.shared
        player.open(list.items[n[1]], in: list.id, play: UserDefaults.standard.bool(forKey: "autoplay"))
        playing = true
        // Screen tests: -selectCut <n> selects a boundary once loaded; -testCutEdit YES adds one 1 s after the
        // playhead, nudges it and deletes the next one (a test folder only: it writes the sidecar).
        let select = UserDefaults.standard.object(forKey: "selectCut") != nil ? UserDefaults.standard.integer(forKey: "selectCut") : nil
        let edit = UserDefaults.standard.bool(forKey: "testCutEdit")
        guard select != nil || edit else { return }
        Task {
            try? await Task.sleep(for: .seconds(1))
            while player.loading != nil { try? await Task.sleep(for: .milliseconds(100)) }
            if edit {
                let before = player.cuts.count
                player.addCut(at: player.playback.currentTime + 1)
                player.nudgeCut(steps: 5)
                if let i = player.selectedCut, i + 1 < player.cuts.count { player.removeCut(i + 1) }
                print("cut edit: \(before) → \(player.cuts.count) cuts")
            }
            if let select, player.cuts.indices.contains(select) {
                player.playback.pause()
                player.selectedCut = select
                player.playback.seek(to: player.cuts[select])
            }
        }
    }
}

struct EntryRow: View {
    let entry: PlaylistStore.Entry
    let sent: Bool
    let study: LibraryStore.Study
    var preparing: String?
    private var progress: Double? { study.progress }

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(entry: entry).frame(width: 88, height: 50).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.system(size: 15, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                Text(meta).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule().fill(Theme.accent).frame(width: geo.size.width * (progress ?? 0))
                    }
                }
                .frame(height: 3)
            }
            Circle().fill(statusColor).frame(width: 10, height: 10)
                .accessibilityLabel(entry.studyStatus.title)
        }
        .padding(12)
        .contentShape(Rectangle())
        .opacity(sent || preparing != nil || entry.mediaSource?.isOnline == true ? 1 : 0.5)
    }

    private var meta: String {
        var parts = [kind]
        if let preparing { parts.append(preparing + "…") }
        else if !sent, entry.mediaSource?.isOnline != true { parts.append(tr("맥에서 보내야 함", "Send from the Mac")) }
        else {
            // Source · time / length · sentence / sentences · progress
            if let d = entry.duration { parts.append("\(study.position.map(Self.time) ?? "—") / \(Self.time(d))") }
            if let s = study.sentence { parts.append("\(s.number) / \(s.count)") }
            if let p = study.progress { parts.append("\(Int((p * 100).rounded()))%") }
        }
        return parts.joined(separator: " · ")
    }

    private var statusColor: Color {
        switch entry.studyStatus {
        case .notStarted: .white.opacity(0.35)
        case .studying: Theme.warn
        case .done: Theme.bookmark
        }
    }

    private var kind: String {
        switch entry.mediaSource {
        case .youtube: "YouTube"
        case .podcast: tr("팟캐스트", "Podcast")
        case .file(let url): url.pathExtension.uppercased()
        case nil: ""
        }
    }

    static func time(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// YouTube's own thumbnail; for other items a tinted tile with a few waveform bars.
struct Thumbnail: View {
    let entry: PlaylistStore.Entry

    var body: some View {
        if let id = entry.mediaSource?.youtubeID, let url = URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                tile(Color(red: 0.23, green: 0.18, blue: 0.36))
            }
        } else {
            tile(entry.mediaSource?.isPodcast == true ? Color(red: 0.13, green: 0.27, blue: 0.36) : Color(red: 0.18, green: 0.29, blue: 0.23))
        }
    }

    private func tile(_ color: Color) -> some View {
        ZStack {
            color
            HStack(spacing: 3) {
                ForEach([12.0, 24, 16, 28, 10], id: \.self) { h in
                    Capsule().fill(.white.opacity(0.75)).frame(width: 3, height: h)
                }
            }
        }
    }
}

/// The playing item above the library, as a glass pill; tap it to show the player.
struct MiniPlayer: View {
    private var player: PhonePlayer { .shared }
    let show: () -> Void

    var body: some View {
        if let item = player.item {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(tr("문장 \(player.currentSegment + 1) / \(player.cuts.count + 1) · ", "Sentence \(player.currentSegment + 1) of \(player.cuts.count + 1) · ")
                         + (player.repeatMode ? tr("반복", "Repeat") : tr("연속", "Continuous")))
                        .font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                PlayButton(playing: player.playback.isPlaying, size: 48) { player.togglePlay() }
            }
            .padding(.leading, 20).padding(.trailing, 8)
            .frame(height: 64)
            .liquidGlass(cornerRadius: 32)
            .contentShape(Rectangle())
            .onTapGesture(perform: show)
        }
    }
}

/// A chip, card or row (`kind`: `cat`, `pl`, `item`) dragged to `index` among the others of its kind.
struct Reorder: Equatable {
    var kind: String
    var id: String
    var index: Int
}

/// What is being dragged now, as `kind:id` (set when a drag begins: the drop target must know it while hovering).
@MainActor private var reorderDragging: String?
/// When the drop target last heard of the drag: a moment's exit (as the layout changes) does not undo the place.
@MainActor private var reorderHeard = Date.distantPast

extension View {
    /// Pressed and dragged (a press without moving still opens the menu). Reports where it is in its row or list,
    /// and is dimmed while it stands in the place it is being dragged to.
    func reorderItem(kind: String, id: String, dragging: Reorder?, frames: Binding<[String: CGRect]>) -> some View {
        self
            // Not while one of its kind is dragged: the place is worked out from where they stood when the drag
            // began (the others moving aside would move the place again, back and forth).
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(kind)) } action: { frame in
                if dragging?.kind != kind { frames.wrappedValue[kind + ":" + id] = frame }
            }
            .opacity(dragging?.kind == kind && dragging?.id == id ? 0.35 : 1)
            .onDrag {
                reorderDragging = kind + ":" + id
                return NSItemProvider(object: (kind + ":" + id) as NSString)
            }
    }

    /// The whole row or list takes the drop (gaps and ends too): the others move aside as the finger goes, so the place
    /// is seen beside the finger, not under it. `move` gets the dragged one's ID and its new index.
    /// `takeItem`: playlist cards also take an item dragged from the list below (the card under the finger is
    /// `into`), which moves it into that playlist.
    func reorderDrop(kind: String, axis: Axis, order: [String], frames: [String: CGRect], reorder: Binding<Reorder?>,
                     into: Binding<String?> = .constant(nil), takeItem: ((String, String) -> Void)? = nil,
                     springItem: ((String) -> Void)? = nil,
                     move: @escaping (String, Int) -> Void) -> some View {
        self
            .coordinateSpace(.named(kind))
            .onDrop(of: [.plainText, .utf8PlainText, .text],
                    delegate: ReorderDrop(kind: kind, axis: axis, order: order, frames: frames, reorder: reorder,
                                          into: into, takeItem: takeItem, springItem: springItem, move: move))
    }
}

private struct ReorderDrop: DropDelegate {
    let kind: String
    let axis: Axis
    let order: [String]
    let frames: [String: CGRect]
    @Binding var reorder: Reorder?
    @Binding var into: String?
    let takeItem: ((String, String) -> Void)?
    /// Category chips: an item held over one (its ID given) brings up its playlists.
    let springItem: ((String) -> Void)?
    let move: (String, Int) -> Void

    /// An item from the list below, held over these playlist cards.
    @MainActor private var item: String? {
        guard takeItem != nil || springItem != nil, let d = reorderDragging, d.hasPrefix("item:") else { return nil }
        return String(d.dropFirst("item:".count))
    }

    /// The card under the finger.
    @MainActor private func card(_ info: DropInfo) -> String? {
        order.first { frames[kind + ":" + $0]?.contains(info.location) == true }
    }

    @MainActor private var dragged: String? {
        guard let d = reorderDragging, d.hasPrefix(kind + ":") else { return nil }
        let id = String(d.dropFirst(kind.count + 1))
        return order.contains(id) ? id : nil
    }

    /// How many of the others lie before the finger (their middles, as they stand now).
    @MainActor private func index(_ info: DropInfo, _ dragged: String) -> Int {
        let at = axis == .horizontal ? info.location.x : info.location.y
        return order.filter { $0 != dragged }.filter { id in
            guard let f = frames[kind + ":" + id] else { return false }
            return (axis == .horizontal ? f.midX : f.midY) < at
        }.count
    }

    @MainActor func validateDrop(info: DropInfo) -> Bool { dragged != nil || item != nil }

    @MainActor func dropUpdated(info: DropInfo) -> DropProposal? {
        if item != nil {
            let card = card(info)
            if into != card {
                withAnimation(.snappy(duration: 0.15)) { into = card }
                if let card { springItem?(card) }
            }
            // Over a category (it only opens): no drop there, but no forbidden sign either.
            return DropProposal(operation: card == nil ? .forbidden : takeItem == nil ? .cancel : .move)
        }
        guard let dragged else {
            print("drop: \(kind) forbidden, dragging \(reorderDragging ?? "nil")")
            return DropProposal(operation: .forbidden)
        }
        reorderHeard = Date()
        let new = Reorder(kind: kind, id: dragged, index: index(info, dragged))
        if reorder != new { withAnimation(.snappy(duration: 0.22)) { reorder = new } }
        return DropProposal(operation: .move)  // a move: no green + on the dragged picture
    }

    @MainActor func dropExited(info: DropInfo) {
        if into != nil { withAnimation(.snappy(duration: 0.15)) { into = nil } }
        let reorder = $reorder, kind = kind
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard Date().timeIntervalSince(reorderHeard) > 0.19, reorder.wrappedValue?.kind == kind else { return }
            withAnimation(.snappy(duration: 0.22)) { reorder.wrappedValue = nil }
        }
    }

    @MainActor func performDrop(info: DropInfo) -> Bool {
        if let item {
            let card = card(info)
            into = nil
            reorderDragging = nil
            print("drop: item \(item) onto \(kind) \(card ?? "none")")
            guard let card, let takeItem else { return false }
            takeItem(item, card)
            return true
        }
        guard let dragged else { return false }
        let index = reorder?.index ?? self.index(info, dragged)
        reorderDragging = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true  // already shown in its place
        withTransaction(transaction) {
            move(dragged, index)
            reorder = nil
        }
        return true
    }
}
