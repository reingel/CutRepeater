import Foundation

enum FFmpegError: LocalizedError {
    case notFound(String)
    case failed(tool: String, status: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .notFound(let tool):
            let install = tool == "yt-dlp" ? "brew install yt-dlp" : "brew install ffmpeg"
            return tr("\(tool)를 찾을 수 없습니다. 터미널에서 '\(install)'로 설치하세요.", "\(tool) not found. Install it in Terminal with '\(install)'.")
        case .failed(let tool, let status, let message):
            return tr("\(tool) 실행 실패 (코드 \(status))\n\(message)", "\(tool) failed (code \(status))\n\(message)")
        }
    }
}

struct ProcessResult: Sendable {
    let stdout: Data
    let stderr: Data
    let status: Int32

    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Thread-safe byte accumulator used by the pipe readers.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var lineBuffer = Data()
    private let onLine: (@Sendable (String) -> Void)?
    private let onData: (@Sendable (Data) -> Void)?

    /// With `onData`, chunks are handed over and not kept (for large raw-video output).
    init(onLine: (@Sendable (String) -> Void)? = nil, onData: (@Sendable (Data) -> Void)? = nil) {
        self.onLine = onLine
        self.onData = onData
    }

    func append(_ chunk: Data) {
        if let onData {
            onData(chunk)
            return
        }
        lock.lock()
        data.append(chunk)
        var lines: [String] = []
        if onLine != nil {
            lineBuffer.append(chunk)
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: lineBuffer[lineBuffer.startIndex..<nl], as: UTF8.self))
                lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            }
        }
        lock.unlock()
        lines.forEach { onLine?($0) }
    }

    var value: Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }
}

private final class ProcessBox: @unchecked Sendable {
    let process = Process()
    func terminate() { if process.isRunning { process.terminate() } }
}

enum FFmpeg {
    /// Finder-launched apps don't inherit the shell PATH, so look in the usual Homebrew/MacPorts and
    /// Python (conda, pip --user) places first.
    static let searchDirs: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
                    "\(home)/miniconda3/bin", "\(home)/anaconda3/bin", "\(home)/miniforge3/bin",
                    "\(home)/.local/bin"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        var seen = Set<String>()
        return dirs.filter { seen.insert($0).inserted }
    }()

    /// Environment for child processes: PATH includes `searchDirs` (yt-dlp needs deno from Homebrew).
    static let childEnvironment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchDirs.joined(separator: ":")
        return env
    }()

    /// `CUTREPEATER_YTDLP` / `CUTREPEATER_FFMPEG`-style overrides: `CUTREPEATER_<NAME>` with the
    /// tool name upper-cased and '-' removed (yt-dlp → CUTREPEATER_YTDLP).
    static func locate(_ name: String) -> String? {
        let key = "CUTREPEATER_" + name.uppercased().replacingOccurrences(of: "-", with: "")
        if let override = ProcessInfo.processInfo.environment[key],
           FileManager.default.isExecutableFile(atPath: override) { return override }
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in searchDirs {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static var isAvailable: Bool { locate("ffmpeg") != nil && locate("ffprobe") != nil }

    /// Runs a tool to completion. Cancelling the calling task terminates the process.
    /// `onStdoutLine` receives stdout line by line (used for `-progress pipe:1`).
    static func run(_ tool: String, _ args: [String],
                    checkStatus: Bool = true,
                    onStdoutLine: (@Sendable (String) -> Void)? = nil,
                    onStdoutData: (@Sendable (Data) -> Void)? = nil,
                    onStderrLine: (@Sendable (String) -> Void)? = nil) async throws -> ProcessResult {
        guard let path = locate(tool) else { throw FFmpegError.notFound(tool) }
        try Task.checkCancellation()

        let box = ProcessBox()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let out = Collector(onLine: onStdoutLine, onData: onStdoutData)
        let err = Collector(onLine: onStderrLine)

        let result: ProcessResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, Error>) in
                let group = DispatchGroup()
                for (pipe, collector) in [(outPipe, out), (errPipe, err)] {
                    group.enter()
                    let handle = pipe.fileHandleForReading
                    DispatchQueue.global(qos: .userInitiated).async {
                        while true {
                            let chunk = handle.availableData
                            if chunk.isEmpty { break }
                            collector.append(chunk)
                        }
                        group.leave()
                    }
                }
                group.enter()
                process.terminationHandler = { _ in group.leave() }
                do {
                    try process.run()
                } catch {
                    // Close our write ends so the readers see EOF.
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    cont.resume(throwing: error)
                    return
                }
                group.notify(queue: .global()) {
                    cont.resume(returning: ProcessResult(stdout: out.value, stderr: err.value,
                                                         status: process.terminationStatus))
                }
            }
        } onCancel: {
            box.terminate()
        }

        try Task.checkCancellation()
        if checkStatus && result.status != 0 {
            let tail = result.stderrText.split(separator: "\n").suffix(6).joined(separator: "\n")
            throw FFmpegError.failed(tool: tool, status: result.status, message: tail)
        }
        return result
    }

    /// Runs ffmpeg with `-progress pipe:1` and reports output time (seconds) as it advances.
    static func runWithProgress(_ args: [String],
                                onTime: @escaping @Sendable (Double) -> Void) async throws -> ProcessResult {
        let full = ["-hide_banner", "-nostats", "-progress", "pipe:1"] + args
        return try await run("ffmpeg", full, onStdoutLine: { line in
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst("out_time_us=".count)) {
                onTime(max(0, us / 1_000_000))
            }
        })
    }
}
