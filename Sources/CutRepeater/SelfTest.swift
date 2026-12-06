import Foundation

/// Headless check of the analysis pipeline: `CutRepeater --selftest <media>`.
/// Probes the file, measures the audio and prints the sentence boundaries found.
enum SelfTest {
    static var input: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 1 else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    static func run(input: URL) async -> Int32 {
        do {
            let start = Date()
            let info = try await MediaService.probe(input)
            print("info:", info)
            let env = try await MediaService.audioEnvelope(input, duration: info.duration) { _ in }
            print(String(format: "envelope: %d hops in %.2fs", env.count, Date().timeIntervalSince(start)))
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
            print(String(format: "noise floor %.1f dB, threshold %.1f dB",
                         SentenceSplitter.noiseFloor(env), SentenceSplitter.threshold(env, params)))
            var cuts = SentenceSplitter.split(env, params: params, duration: info.duration)
            if params.useSubtitles, let subtitles = Subtitles.load(for: input) {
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
}
