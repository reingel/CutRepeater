import Foundation

/// Headless check of the analysis pipeline: `CutRepeater --selftest <media file | YouTube URL | Apple Podcasts episode link>`.
/// Probes the media, measures the audio and prints the sentence boundaries found.
/// For YouTube it also prints where the subtitles came from and the first sentences;
/// `--whisper` transcribes with faster-whisper (waiting for it) instead of using YouTube's captions;
/// a podcast is split by pauses only unless `--whisper` is given.
/// `--cache-check` compares the fresh analysis with the app's cached one (`EnvelopeCache`).
enum SelfTest {
    static var input: MediaSource? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 1 else { return nil }
        let arg = args[i + 1]
        if let source = MediaSource(string: arg) { return source }
        return .file(URL(fileURLWithPath: arg))  // a relative path
    }

    static func run(input: MediaSource) async -> Int32 {
        do {
            let start = Date()
            var params = SplitParams()
            // Optional: --params <offset dB>,<min silence>,<min sentence>,<max sentence>; --no-srt
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--params"), args.count > i + 1 {
                let v = args[i + 1].split(separator: ",").compactMap { Double($0) }
                if v.count == 4 {
                    params = SplitParams(thresholdOffset: v[0], minSilence: v[1], minSentence: v[2], maxSentence: v[3])
                }
            }
            if args.contains("--no-srt") { params.useSubtitles = false }

            let info: MediaInfo, env: Envelope
            var subtitles: Subtitles?
            switch input {
            case .file(let url):
                info = try await MediaService.probe(url)
                print("info:", info)
                env = try await MediaService.audioEnvelope(url, duration: info.duration) { _ in }
                subtitles = Subtitles.load(for: url)
            case .youtube(let id):
                let video = try await YouTubeService.resolve(id)
                info = video.info
                print("youtube:", video.title, "|", String(format: "%.1fs", video.duration),
                      "| language", video.language ?? "?")
                print("streams: hls \(video.hlsURL != nil), video \(video.videoURL != nil), audio \(video.audioURL != nil), muxed \(video.muxedURL != nil)",
                      "| storyboard", video.storyboard.map { "\($0.width)x\($0.height) \($0.fragments.count) sprites" } ?? "none")
                subtitles = try await youtubeSubtitles(video, params: params)
                guard let audio = video.analysisAudioURL else { throw YouTubeError.unavailable("no audio stream") }
                env = try await MediaService.audioEnvelope(input: audio.absoluteString, headers: video.headers,
                                                           duration: video.duration) { _ in }
            case .podcast(let show, let episode):
                let local = try await PodcastService.prepare(showID: show, episodeID: episode) { phase, p in
                    if let p, Int(p * 100) % 25 == 0 { print("  \(phase) \(Int(p * 100))%"); fflush(stdout) }
                }
                info = try await MediaService.probe(local.audioURL)
                print("podcast:", local.show, "|", local.title, "|", String(format: "%.1fs", info.duration),
                      "|", local.audioURL.lastPathComponent)
                if args.contains("--whisper") {
                    let (words, tag) = try await whisperWords(dir: MediaSource.podcastDir(episode), audio: local.audioURL,
                                                              headers: [:], duration: info.duration, language: nil)
                    subtitles = printSentences(words, tag: tag, params: params, language: nil)
                }
                env = try await MediaService.audioEnvelope(local.audioURL, duration: info.duration) { _ in }
            }
            print(String(format: "envelope: %d hops in %.2fs", env.count, Date().timeIntervalSince(start)))
            if args.contains("--cache-check") { cacheCheck(env, input: input, params: params, duration: info.duration) }
            print(String(format: "noise floor %.1f dB, threshold %.1f dB",
                         SentenceSplitter.noiseFloor(env), SentenceSplitter.threshold(env, params)))
            var cuts = SentenceSplitter.split(env, params: params, duration: info.duration)
            if params.useSubtitles, let subtitles {
                let before = cuts.count
                cuts = SentenceSplitter.addSubtitleBoundaries(cuts, subtitles: subtitles, env: env,
                                                              params: params, duration: info.duration)
                print("subtitles: \(subtitles.cues.count) cues, boundaries \(before) → \(cuts.count)")
            }
            let bounds = [0.0] + cuts + [info.duration]
            let lengths = zip(bounds, bounds.dropFirst()).map { $1 - $0 }.sorted()
            print("sentences:", lengths.count,
                  String(format: "length min %.2f / median %.2f / max %.2f",
                         lengths.first ?? 0, lengths[lengths.count / 2], lengths.last ?? 0))
            print("cuts:", cuts.map { String(format: "%.2f", $0) }.joined(separator: " "))
            return 0
        } catch {
            print("error:", error.localizedDescription)
            return 1
        }
    }

    /// The decoded analysis must survive the cache unchanged: a round trip through the file format,
    /// and the app's cached file for this media if there is one.
    private static func cacheCheck(_ env: Envelope, input: MediaSource, params: SplitParams, duration: Double) {
        func same(_ a: Envelope, _ b: Envelope) -> Bool {
            a.db == b.db && a.peak == b.peak && a.samples == b.samples
                && SentenceSplitter.split(a, params: params, duration: duration)
                    == SentenceSplitter.split(b, params: params, duration: duration)
        }
        let roundTrip = EnvelopeCache.decode(EnvelopeCache.encode(env))
        print("cache round trip:", roundTrip.map { same(env, $0) ? "identical" : "DIFFERENT" } ?? "DECODE FAILED")
        let t = Date()
        if let cached = EnvelopeCache.load(for: input) {
            print(String(format: "cache file: %@ (loaded in %.3fs)", same(env, cached) ? "identical" : "DIFFERENT",
                         Date().timeIntervalSince(t)))
        } else {
            print("cache file: none")
        }
    }

    private static func youtubeSubtitles(_ video: YouTubeVideo, params: SplitParams) async throws -> Subtitles? {
        let choice = YouTubeService.chooseCaptions(video)
        let language = choice?.language ?? video.language.map(YouTubeService.baseLanguage)
        var words: [TimedWord] = []
        var tag = "none"
        if CommandLine.arguments.contains("--whisper") {
            guard let audio = video.analysisAudioURL else { return nil }
            (words, tag) = try await whisperWords(dir: MediaSource.youtubeDir(video.id), audio: audio,
                                                  headers: video.headers, duration: video.duration, language: language)
        } else if let choice {
            words = SentenceSegmenter.parseJSON3(try await YouTubeService.captionData(video, choice))
            tag = choice.sourceTag
        }
        return printSentences(words, tag: tag, params: params, language: language)
    }

    /// An earlier Whisper transcript in `dir`, or a new one (waiting for it).
    private static func whisperWords(dir: URL, audio: URL, headers: [String: String], duration: Double,
                                     language: String?) async throws -> ([TimedWord], String) {
        if let cached = WhisperService.cached(dir) { return (cached, WhisperService.sourceTag + " (cached)") }
        let t0 = Date()
        let words = try await WhisperService.transcribe(
            dir: dir, audioURL: audio, headers: headers, duration: duration, language: language
        ) { phase, p in
            if let p, Int(p * 100) % 10 == 0 { print("  \(phase) \(Int(p * 100))%"); fflush(stdout) }
        }
        return (words, WhisperService.sourceTag + String(format: " (%.0fs)", Date().timeIntervalSince(t0)))
    }

    private static func printSentences(_ words: [TimedWord], tag: String, params: SplitParams,
                                       language: String?) -> Subtitles? {
        print("captions: \(tag), \(words.count) words, needsWhisper \(SentenceSegmenter.needsWhisper(words))")
        let cues = SentenceSegmenter.sentences(words, params: params, language: language)
        for cue in cues.prefix(12) {
            print(String(format: "  [%6.2f–%6.2f] %@", cue.start, cue.end, cue.text))
        }
        if cues.count > 12 { print("  … \(cues.count) sentences") }
        return cues.isEmpty ? nil : Subtitles(cues: cues)
    }
}
