import Foundation

enum WhisperError: LocalizedError {
    case pythonNotFound

    var errorDescription: String? {
        switch self {
        case .pythonNotFound:
            tr("faster-whisper가 설치된 python3를 찾지 못했습니다. 'pip install faster-whisper'로 설치하거나 ", "No python3 with faster-whisper found. Install it with 'pip install faster-whisper' or ")
                + tr("CUTREPEATER_PYTHON 환경변수로 python 경로를 지정하세요.", "set the python path in the CUTREPEATER_PYTHON environment variable.")
        }
    }
}

/// Transcribes a streamed source's audio with faster-whisper (Python), for word timings with
/// punctuation: YouTube videos without captions (or with only unpunctuated automatic ones), and
/// podcasts. The audio is decoded to a temporary WAV in the source's folder (`MediaSource.dataDir`)
/// and deleted afterwards; the words are kept there as `whisper.<model>.json`.
enum WhisperService {
    static let model = "small"

    /// "whisper:small", stored in the sidecar.
    static var sourceTag: String { "whisper:" + model }

    static func outputURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("whisper.\(model).json")
    }

    /// Whisper copies the style of the text before it. Japanese and Chinese otherwise come out with
    /// few sentence marks (。？！), which leaves nothing to split sentences at; a short punctuated
    /// prompt in the language makes it write them.
    static let punctuationPrompts: [String: String] = [
        "ja": "こんにちは。今日はいい天気ですね。そうですか？はい、そうです！",
        "zh": "你好。今天天气很好。是吗？是的，没错！",
    ]

    private static func json(_ dir: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: outputURL(dir)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Words from an earlier transcription in `dir`, if there is one. A Japanese or Chinese one made
    /// before the punctuation prompt counts as none, so it is transcribed again.
    static func cached(_ dir: URL) -> [TimedWord]? {
        guard let data = try? Data(contentsOf: outputURL(dir)) else { return nil }
        if let json = json(dir), let language = json["language"] as? String,
           punctuationPrompts[language] != nil, json["prompted"] as? Bool != true { return nil }
        let words = SentenceSegmenter.parseWhisper(data)
        return words.isEmpty ? nil : words
    }

    /// The language Whisper detected (or was given) for the transcription in `dir`.
    static func language(_ dir: URL) -> String? {
        json(dir)?["language"] as? String
    }

    private static let script = #"""
import json, os, sys
from faster_whisper import WhisperModel

wav, out, model, lang, prompts = sys.argv[1:6]
prompts = json.loads(prompts)
m = WhisperModel(model, device="auto", compute_type="int8")
opts = dict(word_timestamps=True, vad_filter=True)
segments, info = m.transcribe(wav, language=lang or None, initial_prompt=prompts.get(lang), **opts)
if not lang and info.language in prompts:
    # Detected now (segments are lazy, so nothing was transcribed yet): start again with its prompt.
    segments, info = m.transcribe(wav, language=info.language, initial_prompt=prompts[info.language], **opts)
print("L %s %.2f" % (info.language, info.duration), flush=True)
words = []
for s in segments:
    for w in s.words or []:
        words.append({"s": round(w.start, 3), "e": round(w.end, 3), "w": w.word})
    print("P %.2f" % s.end, flush=True)
tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump({"language": info.language, "model": model, "prompted": info.language in prompts,
               "words": words}, f, ensure_ascii=False)
os.replace(tmp, out)
"""#

    /// The first python3 that can import faster_whisper: `CUTREPEATER_PYTHON`, conda, Homebrew, PATH.
    static func findPython() async -> String? {
        var candidates: [String] = []
        if let p = ProcessInfo.processInfo.environment["CUTREPEATER_PYTHON"] { candidates.append(p) }
        candidates += FFmpeg.searchDirs.map { ($0 as NSString).appendingPathComponent("python3") }
        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted && FileManager.default.isExecutableFile(atPath: path) {
            if let r = try? await FFmpeg.run(path, ["-c", "import faster_whisper"], checkStatus: false),
               r.status == 0 { return path }
        }
        return nil
    }

    /// Transcribes `audioURL` into `dir`, reporting progress (0...1) and the phase ("decoding" /
    /// "transcribing"). A nil `language` lets Whisper detect it.
    static func transcribe(dir: URL, audioURL: URL, headers: [String: String], duration: Double,
                           language: String?,
                           onProgress: @escaping @Sendable (String, Double?) -> Void) async throws -> [TimedWord] {
        guard let python = await findPython() else { throw WhisperError.pythonNotFound }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wav = dir.appendingPathComponent("whisper-audio.tmp.wav")
        let scriptURL = dir.appendingPathComponent("whisper-run.tmp.py")
        defer {
            try? FileManager.default.removeItem(at: wav)
            try? FileManager.default.removeItem(at: scriptURL)
        }

        onProgress(tr("오디오 준비", "Preparing audio"), nil)
        _ = try await FFmpeg.runWithProgress(
            MediaService.httpInputArgs(headers) +
            ["-v", "error", "-y", "-i", audioURL.isFileURL ? audioURL.path : audioURL.absoluteString, "-vn", "-ac", "1", "-ar", "16000", wav.path]
        ) { t in
            if duration > 0 { onProgress(tr("오디오 준비", "Preparing audio"), min(1, t / duration)) }
        }

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let prompts = String(decoding: try JSONSerialization.data(withJSONObject: punctuationPrompts), as: UTF8.self)
        onProgress(tr("받아쓰기", "Transcribing"), 0)
        // nice: transcription runs in the background while the user keeps studying.
        _ = try await FFmpeg.run("/usr/bin/nice", ["-n", "10", python, scriptURL.path, wav.path,
                                                   outputURL(dir).path, model, language ?? "", prompts],
                                 onStdoutLine: { line in
                                     if line.hasPrefix("P "), let t = Double(line.dropFirst(2)), duration > 0 {
                                         onProgress(tr("받아쓰기", "Transcribing"), min(1, t / duration))
                                     }
                                 })
        guard let words = cached(dir) else {
            throw FFmpegError.failed(tool: "faster-whisper", status: 0, message: tr("받아쓴 단어가 없습니다.", "The transcript has no words."))
        }
        return words
    }
}
