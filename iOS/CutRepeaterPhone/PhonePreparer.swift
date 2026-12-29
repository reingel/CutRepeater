import AVFoundation
import Foundation
import Observation
import YouTubeKit

/// Prepares an item on the phone, without the Mac: what `PhoneSync.push` writes from the Mac's data, made here.
/// - YouTube: the captions (YouTube's iOS-app player API lists the tracks; chosen as the Mac does: manual subtitles
///   in the spoken language, else the automatic ones), the waveform from the audio-only stream (downloaded to a
///   temporary file, then dropped), sentences and boundaries with the Mac's own code (`SentenceSegmenter`,
///   `SentenceSplitter`).
/// - Apple Podcasts: the episode from the iTunes Lookup API, downloaded once into the item folder as `media.<ext>`
///   (the Mac then takes this copy as its own, so the boundaries fit the same audio), split on pauses only. The
///   download is played while it comes in (`ProgressiveDownload`): one request, so the player hears the same ads.
/// Items without usable subtitles are split on pauses; Whisper runs on the Mac.
///
/// Each step is reported as it is done (`Update`), so the player can start at once and take the subtitles, then the
/// waveform and boundaries, as they come (`PhonePlayer.apply`).
@Observable
@MainActor
final class PhonePreparer {
    static let shared = PhonePreparer()

    /// What each item being prepared is doing, by `persistString`.
    private(set) var stage: [String: String] = [:]

    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { m } else { nil } }
    }

    enum Update: @unchecked Sendable {
        /// Subtitle words, and boundaries between their sentences (not snapped to pauses yet).
        case captions(words: [TimedWord], language: String?, separator: String, cuts: [Double], title: String)
        /// A podcast being downloaded, playable already.
        case stream(ProgressiveDownload, duration: Double, title: String)
        /// The waveform and the final boundaries.
        case final(envelope: Envelope, cuts: [Double], duration: Double)
        /// Written to the item folder: from here on the item is an ordinary one.
        case done(dir: URL, item: PhoneFormat.Item, sidecar: Sidecar)
        case failed(String)
    }

    /// Updates so far by source, for a listener that comes later (the item opened while it was being prepared).
    @ObservationIgnored private var updates: [String: [Update]] = [:]
    @ObservationIgnored private var listeners: [String: (Update) -> Void] = [:]

    /// The player follows an item's preparation: what happened so far, then each update as it comes.
    func attach(_ source: String, _ listener: @escaping (Update) -> Void) {
        listeners[source] = listener
        updates[source]?.forEach(listener)
    }

    func detach(_ source: String) { listeners[source] = nil }

    func isPreparing(_ source: String) -> Bool { stage[source] != nil }

    private func emit(_ source: String, _ update: Update) {
        updates[source, default: []].append(update)
        listeners[source]?(update)
    }

    /// Prepares the entry unless it is under way already; `then` runs once it is ready.
    func prepare(_ entry: PlaylistStore.Entry, then: (() -> Void)? = nil) {
        guard stage[entry.source] == nil, let source = entry.mediaSource,
              let folder = LibraryStore.shared.folder else { return }
        guard source.isOnline else {
            LibraryStore.shared.errorMessage = tr("파일은 맥에서 보내야 합니다. 맥에서 한 번 열면 다음 동기화 때 옵니다.",
                                                  "Files come from the Mac: open it once there and it is sent with the next sync.")
            return
        }
        let key = entry.source
        stage[key] = tr("준비 중", "Preparing")
        updates[key] = []
        let report: @Sendable (String) -> Void = { text in
            Task { @MainActor in if PhonePreparer.shared.stage[key] != nil { PhonePreparer.shared.stage[key] = text } }
        }
        let emit: @Sendable (Update) async -> Void = { update in
            await MainActor.run { PhonePreparer.shared.emit(key, update) }
        }
        Task {
            do {
                let done = try await Task.detached(priority: .userInitiated) {
                    try await Self.prepare(source, title: entry.title, folder: folder, report: report, emit: emit)
                }.value
                stage[key] = nil
                LibraryStore.shared.markPrepared(source, key: PhoneFormat.key(for: source), title: done.title, duration: done.duration)
                self.emit(key, .done(dir: done.dir, item: done.item, sidecar: done.sidecar))
                updates[key] = nil
                if done.weak {
                    LibraryStore.shared.errorMessage = tr("자동 자막에 문장 부호가 거의 없어 문장이 길 수 있습니다. 맥에서 Whisper로 받아쓰면 더 잘 나뉩니다.",
                                                          "The automatic captions have hardly any punctuation, so sentences may run long. Whisper on the Mac splits better.")
                } else if done.untranscribed {
                    LibraryStore.shared.errorMessage = tr("자막이 없어 쉼으로만 문장을 나눴습니다. 자막은 맥에서 Whisper로 받아쓰면 생깁니다.",
                                                          "No subtitles: split on pauses only. Transcribe it with Whisper on the Mac for subtitles.")
                }
                then?()
            } catch {
                stage[key] = nil
                let message = tr("준비하지 못했습니다: ", "Couldn't prepare it: ") + error.localizedDescription
                self.emit(key, .failed(message))
                updates[key] = nil
                LibraryStore.shared.errorMessage = message
            }
        }
    }

    struct Done: Sendable {
        var title: String
        var duration: Double
        var untranscribed: Bool
        /// Automatic captions with hardly any sentence punctuation.
        var weak: Bool
        var dir: URL
        var item: PhoneFormat.Item
        var sidecar: Sidecar
    }

    // MARK: Work (off the main actor)

    private nonisolated static func prepare(_ source: MediaSource, title: String, folder: URL,
                                            report: @escaping @Sendable (String) -> Void,
                                            emit: @escaping @Sendable (Update) async -> Void) async throws -> Done {
        let dir = folder.appendingPathComponent(PhoneFormat.itemsFolder).appendingPathComponent(PhoneFormat.key(for: source), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var title = title
        var words: [TimedWord] = []
        var language: String?
        var tag: String?
        var weak = false
        let envelope: Envelope
        var media: String?
        let params = SplitParams()

        switch source {
        case .youtube(let id):
            report(tr("자막 받는 중", "Getting subtitles"))
            if let player = try? await YouTubeCaptions.player(id) {
                if let t = player.title, !t.isEmpty, LibraryStore.isPlaceholder(title, for: source) { title = t }
                if let choice = YouTubeCaptions.choose(player.tracks) {
                    language = choice.language
                    if let data = try? await YouTubeCaptions.json3(choice.track) {
                        let parsed = SentenceSegmenter.parseJSON3(data)
                        if !parsed.isEmpty {
                            words = parsed.sorted { $0.start < $1.start }
                            tag = (choice.isAuto ? "auto:" : "youtube:") + choice.language
                            // Kept as the Mac keeps them, with a word that Whisper on the Mac does better.
                            weak = choice.isAuto && SentenceSegmenter.needsWhisper(parsed)
                        }
                    }
                }
            }
            if !words.isEmpty {
                // Sentences to study by at once: their boundaries halfway through the gaps between them.
                let cues = SentenceSegmenter.sentences(words, params: params, language: language)
                var cuts: [Double] = []
                for (a, b) in zip(cues, cues.dropFirst()) {
                    let t = (a.end + b.start) / 2
                    if t - (cuts.last ?? 0) >= 0.2 { cuts.append(t) }
                }
                await emit(.captions(words: words, language: language,
                               separator: SentenceSegmenter.joinsWithoutSpaces(language) ? "" : " ", cuts: cuts, title: title))
            }
            report(tr("소리 받는 중", "Getting the audio"))
            let audio = try await youtubeAudio(id, report: report)
            defer { try? FileManager.default.removeItem(at: audio) }
            report(tr("파형 분석 중", "Analyzing the waveform"))
            envelope = try await analyse(audio)

        case .podcast(let show, let episode):
            report(tr("에피소드 찾는 중", "Finding the episode"))
            let name: String
            let target: URL
            if let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.first(where: { $0.hasPrefix("media.") }) {
                name = existing  // downloaded before (an earlier try stopped after it)
                target = dir.appendingPathComponent(name)
            } else {
                let info = try await podcastEpisode(show: show, episode: episode)
                if LibraryStore.isPlaceholder(title, for: source) { title = info.title }
                let ext = ["mp3", "m4a", "aac", "mp4", "wav"].contains(info.url.pathExtension.lowercased()) ? info.url.pathExtension.lowercased() : "mp3"
                name = "media.\(ext)"
                target = dir.appendingPathComponent(name)
                report(tr("에피소드 내려받는 중", "Downloading the episode"))
                let download = ProgressiveDownload(url: info.url, ext: ext, name: episode)
                download.onProgress = { report(tr("에피소드 내려받는 중 \(Int($0 * 100))%", "Downloading the episode \(Int($0 * 100))%")) }
                download.start()
                // Played while it downloads, when the server gives its length (needed to play a partial file).
                if try await download.waitForResponse() { await emit(.stream(download, duration: info.duration, title: title)) }
                let file = try await download.waitForFile()
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.copyItem(at: file, to: target)
            }
            media = name
            report(tr("파형 분석 중", "Analyzing the waveform"))
            envelope = try await analyse(target)

        case .file:
            throw Failure.message(tr("파일은 맥에서 보내야 합니다.", "Files come from the Mac."))
        }

        report(tr("문장 나누는 중", "Splitting into sentences"))
        let duration = Double(envelope.count) * Envelope.hop
        var cuts = SentenceSplitter.split(envelope, params: params, duration: duration)
        if !words.isEmpty {
            let cues = SentenceSegmenter.sentences(words, params: params, language: language)
            if params.useSubtitles, !cues.isEmpty {
                cuts = SentenceSplitter.addSubtitleBoundaries(cuts, subtitles: Subtitles(cues: cues), env: envelope,
                                                              params: params, duration: duration)
            }
        }
        await emit(.final(envelope: envelope, cuts: cuts, duration: duration))
        let flags = Array(repeating: false, count: cuts.count + 1)
        let sidecar = Sidecar(cuts: cuts, params: params, repeatMode: false, edited: false, position: nil,
                              skipped: flags, bookmarked: flags, subtitleSource: tag)
        let separator = SentenceSegmenter.joinsWithoutSpaces(language) ? "" : " "
        let item = PhoneFormat.Item(source: source.persistString, title: title, duration: duration, language: language,
                                    separator: separator, subtitleSource: tag, media: media,
                                    hasVideo: source.youtubeID != nil, exported: Date())

        let pretty = JSONEncoder()
        pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
        pretty.dateEncodingStrategy = .iso8601
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        try sorted.encode(words.map(PhoneFormat.Word.init))
            .write(to: dir.appendingPathComponent("words.json"), options: .atomic)
        try EnvelopeCache.encode(envelope).write(to: dir.appendingPathComponent("envelope.bin"), options: .atomic)
        try pretty.encode(sidecar).write(to: dir.appendingPathComponent("sidecar.json"), options: .atomic)
        // Last: item.json marks the folder as complete (`PhoneSync.isExported` on the Mac).
        try pretty.encode(item).write(to: dir.appendingPathComponent("item.json"), options: .atomic)
        return Done(title: title, duration: duration, untranscribed: words.isEmpty, weak: weak, dir: dir, item: item, sidecar: sidecar)
    }

    /// The smallest audio-only stream, downloaded in 4 MB ranges (googlevideo sends open-ended requests at about
    /// playback speed) to a temporary file.
    private nonisolated static func youtubeAudio(_ id: String, report: @escaping @Sendable (String) -> Void) async throws -> URL {
        let streams = try await YouTube(videoID: id).streams
        let audio = streams.filterAudioOnly().filter { $0.isNativelyPlayable && $0.fileExtension == .m4a }.lowestAudioBitrateStream()
            ?? streams.filterAudioOnly().filter(\.isNativelyPlayable).lowestAudioBitrateStream()
        guard let audio else { throw YouTubeResolver.Failure.noStream }
        try? await audio.waitUntilAvailable()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("prepare-\(id).m4a")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let chunk = 4 << 20
        var offset = 0
        var total: Int?
        while total.map({ offset < $0 }) ?? true {
            try Task.checkCancellation()
            var request = URLRequest(url: audio.url)
            request.setValue("bytes=\(offset)-\(offset + chunk - 1)", forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode) else {
                throw Failure.message(tr("YouTube 소리를 받지 못했습니다.", "Couldn't get the YouTube audio."))
            }
            try handle.write(contentsOf: data)
            offset += data.count
            if http.statusCode == 200 { break }  // the whole file at once
            if let range = http.value(forHTTPHeaderField: "Content-Range"), let slash = range.lastIndex(of: "/") {
                total = Int(range[range.index(after: slash)...])
            }
            if data.isEmpty { break }
            if let total { report(tr("소리 받는 중 \(min(100, offset * 100 / max(total, 1)))%", "Getting the audio \(min(100, offset * 100 / max(total, 1)))%")) }
        }
        return file
    }

    /// The Mac's analysis (`MediaService.audioEnvelope`): 8 kHz mono, RMS level (dB) and peak per 10 ms hop.
    /// The samples themselves are left out, as in the envelopes the Mac sends.
    private nonisolated static func analyse(_ url: URL) async throws -> Envelope {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure.message(tr("오디오가 없습니다.", "No audio."))
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Envelope.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? Failure.message(tr("오디오를 읽지 못했습니다.", "Couldn't read the audio."))
        }
        var db: [Float] = [], peaks: [Float] = []
        var sumSq: Float = 0, peak: Float = 0, n = 0
        var buffer = [Float]()
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let bytes = CMBlockBufferGetDataLength(block)
            buffer.removeAll(keepingCapacity: true)
            buffer.append(contentsOf: repeatElement(0, count: bytes / 4))
            buffer.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
            }
            for v in buffer {
                sumSq += v * v
                peak = max(peak, abs(v))
                n += 1
                if n == Envelope.hopSamples {
                    db.append(10 * log10(sumSq / Float(n) + 1e-12)); peaks.append(peak)
                    sumSq = 0; peak = 0; n = 0
                }
            }
        }
        if reader.status == .failed { throw reader.error ?? Failure.message(tr("오디오를 읽지 못했습니다.", "Couldn't read the audio.")) }
        if n > 0 { db.append(10 * log10(sumSq / Float(n) + 1e-12)); peaks.append(peak) }
        guard !db.isEmpty else { throw Failure.message(tr("오디오가 비어 있습니다.", "The audio is empty.")) }
        return Envelope(db: db, peak: peaks, samples: [])
    }

    /// An episode's audio link and title from the iTunes Lookup API (the show's latest 200 episodes).
    private nonisolated static func podcastEpisode(show: String, episode: String) async throws -> (url: URL, title: String, duration: Double) {
        var parts = URLComponents(string: "https://itunes.apple.com/lookup")!
        parts.queryItems = [.init(name: "id", value: show), .init(name: "entity", value: "podcastEpisode"), .init(name: "limit", value: "200")]
        let (data, _) = try await URLSession.shared.data(from: parts.url!)
        let results = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["results"] as? [[String: Any]] ?? []
        guard let r = results.first(where: { ($0["trackId"] as? NSNumber)?.stringValue == episode }),
              let url = (r["episodeUrl"] as? String).flatMap(URL.init(string:)) else {
            throw Failure.message(tr("에피소드를 찾지 못했습니다(최근 200개에 없음). 맥에서 열어 주세요.",
                                     "Couldn't find the episode (not among the latest 200). Open it on the Mac."))
        }
        return (url, r["trackName"] as? String ?? episode, ((r["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000)
    }
}

/// YouTube's caption tracks, asked of its player API as the YouTube iOS app does (the web page's caption links
/// need a token the phone cannot make). Only the video ID is sent.
enum YouTubeCaptions {
    struct Track: Sendable {
        var baseURL: String
        var languageCode: String
        var isAuto: Bool
    }

    struct Choice: Sendable {
        var track: Track
        var isAuto: Bool
        var language: String
    }

    static let clientVersion = "20.10.4"

    static func player(_ id: String) async throws -> (tracks: [Track], title: String?) {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("com.google.ios.youtube/\(clientVersion) (iPhone16,2; U; CPU iOS 18_3 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = ["videoId": id,
                                   "context": ["client": ["clientName": "IOS", "clientVersion": clientVersion, "hl": "en"]]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let renderer = (json["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any]
        let tracks = (renderer?["captionTracks"] as? [[String: Any]] ?? []).compactMap { t -> Track? in
            guard let url = t["baseUrl"] as? String, let code = t["languageCode"] as? String else { return nil }
            return Track(baseURL: url, languageCode: code, isAuto: t["kind"] as? String == "asr")
        }
        let title = (json["videoDetails"] as? [String: Any])?["title"] as? String
        return (tracks, title)
    }

    /// As `YouTubeService.chooseCaptions` on the Mac: manual subtitles in the spoken language (the language of the
    /// automatic track), else the automatic ones; without an automatic track, the first manual one.
    static func choose(_ tracks: [Track]) -> Choice? {
        let auto = tracks.filter(\.isAuto), manual = tracks.filter { !$0.isAuto }
        if let spoken = auto.first {
            let base = SentenceSegmenter.baseLanguage(spoken.languageCode)
            if let m = manual.first(where: { $0.languageCode == spoken.languageCode })
                ?? manual.first(where: { SentenceSegmenter.baseLanguage($0.languageCode) == base }) {
                return Choice(track: m, isAuto: false, language: base)
            }
            return Choice(track: spoken, isAuto: true, language: base)
        }
        return manual.first.map { Choice(track: $0, isAuto: false, language: SentenceSegmenter.baseLanguage($0.languageCode)) }
    }

    static func json3(_ track: Track) async throws -> Data {
        guard let url = URL(string: track.baseURL + "&fmt=json3") else { throw URLError(.badURL) }
        let (data, _) = try await URLSession.shared.data(from: url)
        return data
    }
}
