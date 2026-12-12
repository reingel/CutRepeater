import Foundation
import Observation

/// Recently opened files, YouTube videos and podcast episodes (newest first), kept in UserDefaults `recentMedia`.
@Observable
@MainActor
final class RecentStore {
    struct Item: Codable, Hashable, Identifiable {
        var source: String
        var title: String
        var openedAt: Date

        var id: String { source }
        var mediaSource: MediaSource? { MediaSource(string: source) }
        var isYouTube: Bool { mediaSource?.youtubeID != nil }
        /// Menu / list icon: file, YouTube video or podcast episode.
        var systemImage: String {
            switch mediaSource {
            case .youtube?: "play.rectangle"
            case .podcast?: "mic"
            default: "doc"
            }
        }
    }

    static let shared = RecentStore()
    static let key = "recentMedia"
    static let limit = 15

    private(set) var items: [Item] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([Item].self, from: data) {
            items = list
        }
    }

    /// Puts `source` at the top (moving it if it is already listed).
    func add(_ source: MediaSource, title: String) {
        let key = source.persistString
        items.removeAll { $0.source == key }
        items.insert(Item(source: key, title: title, openedAt: Date()), at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }

    func remove(_ source: MediaSource) {
        items.removeAll { $0.source == source.persistString }
        save()
    }

    func clear() {
        items = []
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
