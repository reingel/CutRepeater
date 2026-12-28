import Foundation

/// An Apple Podcasts episode. `audioURL` is the publisher's URL until `PodcastService.prepare`
/// has downloaded it, then the local copy.
struct PodcastEpisode: Sendable, Identifiable, Codable {
    var showID: String
    var episodeID: String
    var title: String
    var show: String
    var duration: Double
    var audioURL: URL
    var releaseDate: Date?

    var id: String { episodeID }
    var source: MediaSource { .podcast(showID: showID, episodeID: episodeID) }

    var info: MediaInfo {
        MediaInfo(duration: duration, hasVideo: false, fps: 0, width: 0, height: 0)
    }
}

enum PodcastError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        if case .unavailable(let message) = self { return message }
        return nil
    }
}

/// Apple Podcasts links: an episode is resolved with yt-dlp (its `apple:podcasts` extractor gives
/// the audio URL, title and length); a show's episode list comes from the iTunes Lookup API.
///
/// Episodes are downloaded once and kept in `MediaSource.podcastDir` (`audio.<ext>` and
/// `episode.json`). Podcast hosts stitch ads into the audio per request and per client (The Daily:
/// 1701 s for curl, 1822 s for ffmpeg, other lengths for AVPlayer), so streaming would give the
/// player, the waveform and Whisper different audio, and saved boundaries would drift when the ads
/// change. One local copy keeps them all in step.
enum PodcastService {
    /// The downloaded episode, if there is one: metadata with `audioURL` pointing at the local file.
    static func local(episodeID: String) -> PodcastEpisode? {
        let dir = MediaSource.podcastDir(episodeID)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("episode.json")),
              var episode = try? JSONDecoder().decode(PodcastEpisode.self, from: data),
              let name = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
                .first(where: { $0.hasPrefix("audio.") && !$0.hasSuffix(".part") }) else { return nil }
        episode.audioURL = dir.appendingPathComponent(name)
        return episode
    }

    /// The local copy of an episode: from an earlier download, or resolved and downloaded now.
    static func prepare(showID: String, episodeID: String,
                        onProgress: @escaping @Sendable (String, Double?) -> Void) async throws -> PodcastEpisode {
        if let episode = local(episodeID: episodeID) { return episode }
        // Prepared on the iPhone: the same audio its boundaries were made from.
        if PhoneSync.adoptPhoneMedia(.podcast(showID: showID, episodeID: episodeID)), let episode = local(episodeID: episodeID) {
            return episode
        }
        onProgress(tr("팟캐스트 에피소드 정보 가져오는 중", "Getting the podcast episode"), nil)
        var episode = try await resolve(showID: showID, episodeID: episodeID)
        let dir = MediaSource.podcastDir(episodeID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = ["mp3", "m4a", "aac", "mp4", "ogg", "opus", "wav"].contains(episode.audioURL.pathExtension.lowercased())
            ? episode.audioURL.pathExtension.lowercased() : "mp3"
        let target = dir.appendingPathComponent("audio.\(ext)")
        let label = tr("에피소드 내려받는 중", "Downloading the episode")
        onProgress(label, 0)
        try await Downloader.download(episode.audioURL, to: target) { onProgress(label, $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(episode).write(to: dir.appendingPathComponent("episode.json"), options: .atomic)
        episode.audioURL = target
        return episode
    }

    static func resolve(showID: String, episodeID: String) async throws -> PodcastEpisode {
        let link = MediaSource.podcast(showID: showID, episodeID: episodeID).persistString
        let result: ProcessResult
        do {
            result = try await FFmpeg.run("yt-dlp", ["-J", "--no-playlist", "--no-warnings", link])
        } catch FFmpegError.failed(_, _, let message) {
            throw PodcastError.unavailable(tr("팟캐스트 에피소드 정보를 가져오지 못했습니다.\n\(message)\n\n", "Couldn't get the podcast episode.\n\(message)\n\n")
                                           + tr("yt-dlp가 오래되었다면 터미널에서 'yt-dlp -U'(또는 'brew upgrade yt-dlp')로 업데이트하세요.", "If yt-dlp is out of date, update it in Terminal with 'yt-dlp -U' (or 'brew upgrade yt-dlp')."))
        }
        guard let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let audio = (json["url"] as? String).flatMap(URL.init(string:)) else {
            throw PodcastError.unavailable(tr("에피소드의 오디오 주소를 찾지 못했습니다.", "Couldn't find the episode's audio."))
        }
        let duration = (json["duration"] as? NSNumber)?.doubleValue ?? 0
        guard duration > 0 else { throw PodcastError.unavailable(tr("재생 길이를 알 수 없습니다.", "Unknown duration.")) }
        var date: Date?
        if let d = json["upload_date"] as? String {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd"
            f.timeZone = TimeZone(identifier: "UTC")
            date = f.date(from: d)
        }
        return PodcastEpisode(showID: showID, episodeID: episodeID,
                              title: json["title"] as? String ?? episodeID,
                              show: json["series"] as? String ?? json["uploader"] as? String ?? "",
                              duration: duration, audioURL: audio, releaseDate: date)
    }

    /// The show's name and its latest episodes (up to 200), newest first.
    static func episodes(showID: String) async throws -> (show: String, episodes: [PodcastEpisode]) {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [.init(name: "id", value: showID), .init(name: "entity", value: "podcastEpisode"),
                                 .init(name: "limit", value: "200")]
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            throw PodcastError.unavailable(tr("에피소드 목록을 읽지 못했습니다.", "Couldn't read the episode list."))
        }
        let show = results.first { $0["wrapperType"] as? String == "track" }?["collectionName"] as? String ?? ""
        let iso = ISO8601DateFormatter()
        let episodes = results.compactMap { r -> PodcastEpisode? in
            guard r["wrapperType"] as? String == "podcastEpisode",
                  let id = (r["trackId"] as? NSNumber)?.stringValue,
                  let url = (r["episodeUrl"] as? String).flatMap(URL.init(string:)) else { return nil }
            return PodcastEpisode(showID: showID, episodeID: id,
                                  title: r["trackName"] as? String ?? id,
                                  show: r["collectionName"] as? String ?? show,
                                  duration: ((r["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                                  audioURL: url,
                                  releaseDate: (r["releaseDate"] as? String).flatMap(iso.date(from:)))
        }
        guard !episodes.isEmpty else {
            throw PodcastError.unavailable(tr("이 프로그램의 에피소드를 찾지 못했습니다.", "No episodes found for this show."))
        }
        return (show, episodes.sorted { ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast) })
    }
}

/// One file download with progress, written next to `target` as `.part` and moved into place.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let target: URL
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var lastReport = -1.0

    private init(target: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.onProgress = onProgress
    }

    static func download(_ url: URL, to target: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let downloader = Downloader(target: target, onProgress: onProgress)
        let session = URLSession(configuration: .default, delegate: downloader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                downloader.continuation = cont
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        let p = Double(written) / Double(total)
        if p - lastReport >= 0.01 { lastReport = p; onProgress(p) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw PodcastError.unavailable(tr("에피소드를 내려받지 못했습니다 (HTTP \(http.statusCode)).", "Couldn't download the episode (HTTP \(http.statusCode))."))
            }
            let part = target.appendingPathExtension("part")
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: location, to: part)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: part, to: target)
            finish(nil)
        } catch {
            finish(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish((error as? URLError)?.code == .cancelled ? CancellationError() : error) }
    }

    private func finish(_ error: Error?) {
        guard let cont = continuation else { return }
        continuation = nil
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }
}
