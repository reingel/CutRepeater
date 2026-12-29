import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// One download of a podcast episode that is also played while it comes in. Podcast hosts put other ads in for
/// every request, so the player must hear the very bytes that are kept (the waveform and the boundaries are made
/// from them): the player reads them through a resource loader (`asset`) from the file being written, and waits
/// where they have not arrived yet. No second request is ever made.
final class ProgressiveDownload: NSObject, @unchecked Sendable {
    let url: URL
    private let ext: String
    /// Everything runs on this queue: the session's callbacks, the resource loader's and the state.
    private let queue = DispatchQueue(label: "ProgressiveDownload")
    private var session: URLSession?
    private let file: URL
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var received: Int64 = 0
    private var expected: Int64 = -1
    private var finished = false
    private var failure: Error?
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var responseWaiters: [CheckedContinuation<Bool, Error>] = []
    private var fileWaiters: [CheckedContinuation<URL, Error>] = []
    private var responded = false
    private var lastReport = -1.0
    /// 0...1 as it downloads (on the download's queue).
    var onProgress: ((Double) -> Void)?

    /// For the player: a made-up scheme, so AVFoundation asks the resource loader instead of the network.
    private(set) lazy var asset: AVURLAsset = {
        let asset = AVURLAsset(url: URL(string: "cutrepeater-episode://episode/\(file.deletingPathExtension().lastPathComponent).\(ext)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }()

    init(url: URL, ext: String, name: String) {
        self.url = url
        self.ext = ext
        file = FileManager.default.temporaryDirectory.appendingPathComponent("episode-\(name).\(ext)")
    }

    func start() {
        queue.async { [self] in
            FileManager.default.createFile(atPath: file.path, contents: nil)
            writer = try? FileHandle(forWritingTo: file)
            reader = try? FileHandle(forReadingFrom: file)
            let operations = OperationQueue()
            operations.underlyingQueue = queue
            operations.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: operations)
            self.session = session
            session.dataTask(with: url).resume()
        }
    }

    func cancel() {
        queue.async { [self] in
            session?.invalidateAndCancel()
            finish(CancellationError())
        }
    }

    /// Once the server has answered: true when it gave the length, so the file can be played as it comes.
    func waitForResponse() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let failure { continuation.resume(throwing: failure) }
                else if responded { continuation.resume(returning: expected > 0) }
                else { responseWaiters.append(continuation) }
            }
        }
    }

    /// The whole episode, once downloaded (a temporary file).
    func waitForFile() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let failure { continuation.resume(throwing: failure) }
                else if finished { continuation.resume(returning: file) }
                else { fileWaiters.append(continuation) }
            }
        }
    }

    // MARK: State (on the queue)

    private func answered(_ response: URLResponse) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(PhonePreparer.Failure.message(tr("에피소드를 내려받지 못했습니다 (HTTP \(http.statusCode)).",
                                                    "Couldn't download the episode (HTTP \(http.statusCode)).")))
            return
        }
        expected = response.expectedContentLength
        responded = true
        responseWaiters.forEach { $0.resume(returning: expected > 0) }
        responseWaiters = []
    }

    private func finish(_ error: Error?) {
        guard !finished, failure == nil else { return }
        try? writer?.close()
        writer = nil
        if let error {
            failure = error
            responseWaiters.forEach { $0.resume(throwing: error) }
            fileWaiters.forEach { $0.resume(throwing: error) }
            pending.forEach { $0.finishLoading(with: error) }
            pending = []
        } else {
            finished = true
            if expected <= 0 { expected = received }
            responseWaiters.forEach { $0.resume(returning: true) }
            fileWaiters.forEach { $0.resume(returning: file) }
            serve()
        }
        responseWaiters = []
        fileWaiters = []
    }

    /// Answers what the player asked for, as far as the bytes have come.
    private func serve() {
        pending.removeAll { request in
            if request.isCancelled { return true }
            if let info = request.contentInformationRequest {
                guard expected > 0 else { return false }
                info.contentType = (UTType(filenameExtension: ext) ?? .audio).identifier
                info.contentLength = expected
                info.isByteRangeAccessSupported = true
            }
            guard let data = request.dataRequest else {
                request.finishLoading()
                return true
            }
            let end = data.requestsAllDataToEndOfResource ? expected : data.requestedOffset + Int64(data.requestedLength)
            while data.currentOffset < min(end, received) {
                let offset = data.currentOffset
                let length = Int(min(min(end, received) - offset, 1 << 20))
                guard let reader else { break }
                do {
                    try reader.seek(toOffset: UInt64(offset))
                    guard let chunk = try reader.read(upToCount: length), !chunk.isEmpty else { break }
                    data.respond(with: chunk)
                } catch {
                    break
                }
            }
            if end > 0, data.currentOffset >= end {
                request.finishLoading()
                return true
            }
            return false
        }
    }
}

extension ProgressiveDownload: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        answered(response)
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let writer else { return }
        do { try writer.write(contentsOf: data) } catch { finish(error); return }
        received += Int64(data.count)
        if expected > 0 {
            let p = Double(received) / Double(expected)
            if p - lastReport >= 0.02 { lastReport = p; onProgress?(p) }
        }
        serve()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error)
        session.finishTasksAndInvalidate()
    }
}

extension ProgressiveDownload: AVAssetResourceLoaderDelegate {
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let failure {
            loadingRequest.finishLoading(with: failure)
            return true
        }
        pending.append(loadingRequest)
        serve()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
    }
}
