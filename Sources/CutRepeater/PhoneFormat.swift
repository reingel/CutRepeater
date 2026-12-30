import CryptoKit
import Foundation

/// What the Mac (`PhoneSync`) writes to the iCloud Drive folder and the iPhone app reads and writes back.
/// `Items/<key>/item.json`, `sidecar.json`, `words.json`, `envelope.bin`, `media.<ext>`; `playlists.json`.
enum PhoneFormat {
    static func key(for source: MediaSource) -> String {
        switch source {
        case .youtube(let id): return "yt-\(id)"
        case .podcast(_, let episode): return "pod-\(episode)"
        case .file(let url):
            let hash = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
            return "file-\(hash)"
        }
    }

    struct Item: Codable {
        var version = 1
        /// `MediaSource.persistString`: the YouTube or Apple Podcasts link, or the Mac path of a file.
        var source: String
        var title: String
        /// Seconds (0 when unknown).
        var duration: Double
        /// Subtitle language ("en", "ja"…), if known.
        var language: String?
        /// Joins the words of a sentence: "" for languages written without spaces.
        var separator: String
        /// "youtube:en", "auto:ja", "whisper:small", "srt".
        var subtitleSource: String?
        /// The copied media in this folder (`media.mp3`…); nil for YouTube, which the phone streams.
        var media: String?
        var hasVideo: Bool
        var exported: Date
    }

    /// `TimedWord` as JSON.
    struct Word: Codable {
        var text: String
        var start: Double
        var end: Double
        var endsLine: Bool?

        init(_ word: TimedWord) {
            (text, start, end) = (word.text, word.start, word.end)
            endsLine = word.endsLine ? true : nil
        }

        var timedWord: TimedWord { TimedWord(start: start, end: end, text: text, endsLine: endsLine ?? false) }
    }

    struct Library: Codable {
        var version = 1
        var exported: Date
        /// Set by the phone when it changes a status; newer than `exported` means there is something to take.
        var modified: Date?
        var languages: [String]
        var playlists: [PlaylistStore.Playlist]
        /// `persistString` → item folder name, for every exported item.
        var items: [String: String]
        /// Items the phone added to or removed from a playlist since the Mac last wrote the file; the Mac applies
        /// them (`PlaylistStore.applyPhoneChanges`) and writes the file again without them.
        var changes: [ListChange]?
        /// YouTube playlist links pasted on the phone: the Mac expands them (`yt-dlp --flat-playlist`) into a playlist
        /// of that name in `category` and writes the file again without them once done.
        var requests: [PlaylistRequest]?
        /// Categories and playlists made, renamed or deleted on the phone, in order; applied before `changes`
        /// (`PlaylistStore.applyPhoneEdits`).
        var edits: [ListEdit]?
        /// Written by the Mac: the IDs of the phone's edits and changes it has applied (recent ones). Until its edit
        /// is here, the phone keeps it and writes it in again if the Mac wrote the file without it (the Mac read an
        /// older copy before iCloud brought the phone's).
        var applied: [String]?
    }

    /// A category (level 1) or playlist (level 2) edit made on the phone. A new playlist carries the ID the phone
    /// gave it, so items added to it (`changes`) find it on the Mac.
    struct ListEdit: Codable, Equatable {
        enum Kind: String, Codable {
            case newCategory, renameCategory, deleteCategory, newPlaylist, renamePlaylist, deletePlaylist
            /// New order (`order`): of the categories; of a category's playlists (`category`, playlist IDs); of a
            /// playlist's items (`playlist`, the items' sources).
            case orderCategories, orderPlaylists, orderItems
        }
        /// Applied once: a sequence replayed (an older copy of the file written again) would undo later edits.
        var id = UUID()
        var kind: Kind
        /// The category (to make, rename or delete; the new playlist's category).
        var category: String?
        /// The playlist (new, rename, delete).
        var playlist: UUID?
        /// The new name: of the category (rename) or the playlist (new, rename).
        var name: String?
        /// The new order (`orderCategories`, `orderPlaylists`, `orderItems`).
        var order: [String]?
    }

    struct PlaylistRequest: Codable, Equatable {
        var url: String
        var category: String
        var requested: Date
        /// Set by the phone: the Mac confirms it in `applied`.
        var id: UUID? = UUID()
    }

    /// What the phone changed and the Mac has not confirmed yet (`Library.applied`), in `phone.json`. Only the phone
    /// writes it, and only the Mac writes `playlists.json`: when both wrote `playlists.json`, iCloud kept one of two
    /// copies written at about the same time and the other side's changes were lost or stuck.
    struct Outbox: Codable {
        var version = 1
        var modified: Date
        var edits: [ListEdit]
        var changes: [ListChange]
        var statuses: [StatusSet]
        var requests: [PlaylistRequest]
    }

    /// A study status set on the phone.
    struct StatusSet: Codable, Equatable {
        var id = UUID()
        var entry: UUID
        var status: PlaylistStore.StudyStatus?
    }

    /// An item the phone prepared itself (its folder written), shown as sent until the Mac lists it in `items`.
    struct Prepared: Codable, Equatable {
        var key: String
        var title: String
        var duration: Double
    }

    struct ListChange: Codable, Equatable {
        /// `delete`: the item and all its files go (on the Mac too), from every playlist.
        enum Kind: String, Codable { case add, remove, delete }
        /// Set by the phone for `delete`, which the Mac carries out once (files are not deleted twice when an
        /// older copy of the file is written again after the item was added anew).
        var id: UUID? = UUID()
        var kind: Kind
        var playlist: UUID
        var entry: PlaylistStore.Entry
    }

    static let itemsFolder = "Items"
    static let libraryFile = "playlists.json"
    static let outboxFile = "phone.json"
}

extension PhoneFormat {
    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

/// What the Mac and the phone compare when both may have changed an item: the sentence structure
/// (boundaries, marks, split settings) and the place (position, mode), each taken whole from one side.
/// `subtitleSource` belongs to the Mac (the phone never changes it), so it is not compared: a Mac save that only
/// rewrites it is no change to sync.
extension Sidecar {
    struct Structure: Codable, Equatable {
        var cuts: [Double]
        var params: SplitParams
        var edited: Bool
        var skipped: [Bool]
        var bookmarked: [Bool]
    }

    struct Place: Codable, Equatable {
        var position: Double
        var repeatMode: Bool
    }

    var structure: Structure {
        let n = cuts.count + 1
        func flags(_ a: [Bool]?) -> [Bool] { a?.count == n ? a! : Array(repeating: false, count: n) }
        // Rounded to 0.1 ms: a value written and read back as JSON is the same boundary.
        return Structure(cuts: cuts.map { ($0 * 10_000).rounded() / 10_000 }, params: params, edited: edited,
                         skipped: flags(skipped), bookmarked: flags(bookmarked))
    }

    var place: Place { Place(position: ((position ?? 0) * 10).rounded() / 10, repeatMode: repeatMode) }

    func sameContent(_ other: Sidecar) -> Bool { structure == other.structure && place == other.place }

    mutating func takeStructure(from other: Sidecar) {
        cuts = other.cuts
        params = other.params
        edited = other.edited
        skipped = other.skipped
        bookmarked = other.bookmarked
    }

    mutating func takePlace(from other: Sidecar) {
        position = other.position
        repeatMode = other.repeatMode
    }

    /// Three-way merge against the version both sides had at the last sync (`base`): a part changed on one side
    /// only is taken from that side; changed on both (or no base), the more recently saved side wins.
    static func merge(base: Sidecar?, local: Sidecar, localDate: Date, other: Sidecar, otherDate: Date)
        -> (merged: Sidecar, tookStructure: Bool, tookPlace: Bool) {
        func takeOther<T: Equatable>(_ part: (Sidecar) -> T) -> Bool {
            let l = part(local), o = part(other)
            guard l != o else { return false }
            guard let base else { return otherDate > localDate.addingTimeInterval(1) }
            let b = part(base)
            if l == b { return true }
            if o == b { return false }
            return otherDate > localDate
        }
        var merged = local
        let structure = takeOther(\.structure)
        let place = takeOther(\.place)
        if structure { merged.takeStructure(from: other) }
        if place { merged.takePlace(from: other) }
        return (merged, structure, place)
    }
}
