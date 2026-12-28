import CryptoKit
import Foundation

/// Keeps decoded waveform analyses (`Envelope`) so opening the same media again skips ffmpeg —
/// for YouTube that is the whole audio stream download.
///
/// `~/Library/Caches/CutRepeater/Envelopes/`, one file per media: `yt-<id>.env`, `pod-<episode id>.env`, or for a local file
/// `file-<sha256(path|size|mtime)>.env` (an edited or replaced file gets a new key). The file holds
/// the arrays `Envelope.init(db:peak:samples:)` is built from, so a cached envelope is identical to
/// a fresh one. Least recently used files are dropped past `limitBytes`.
/// Bump `version` whenever the analysis (rate, hop, scaling) changes.
enum EnvelopeCache {
    static let version: UInt32 = 1
    static let limitBytes: Int64 = 1 << 30  // 1 GB, about 17 hours of audio
    private static let magic: UInt32 = 0x4352_454E  // "CREN"
    private static let headerCount = 7              // UInt32 fields

    static var isDisabled: Bool { ProcessInfo.processInfo.environment["CUTREPEATER_NO_ENVELOPE_CACHE"] == "1" }

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CutRepeater/Envelopes", isDirectory: true)
    }

    static func fileURL(for source: MediaSource) -> URL? {
        switch source {
        case .youtube(let id):
            return directory.appendingPathComponent("yt-\(id).env")
        case .podcast(_, let episode):
            return directory.appendingPathComponent("pod-\(episode).env")
        case .file(let url):
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber,
                  let date = attrs[.modificationDate] as? Date else { return nil }
            let key = "\(url.standardizedFileURL.path)|\(size.int64Value)|\(date.timeIntervalSince1970)"
            let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return directory.appendingPathComponent("file-\(hash).env")
        }
    }

    // MARK: Read

    static func load(for source: MediaSource) -> Envelope? {
        guard !isDisabled, let url = fileURL(for: source),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let env = decode(data) else { return nil }
        // The modification date doubles as "last used" for trimming.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return env
    }

    /// `samples: false` leaves out the 8 kHz samples (and the block levels built from them): enough for
    /// levels and peaks, and much quicker for a long file (the iPhone's waveform strip).
    static func decode(_ data: Data, samples withSamples: Bool = true) -> Envelope? {
        let headerBytes = headerCount * 4
        guard data.count >= headerBytes else { return nil }
        let h: [UInt32] = data.withUnsafeBytes { raw in
            (0..<headerCount).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
        guard h[0] == magic, h[1] == version, h[2] == UInt32(Envelope.sampleRate),
              h[3] == UInt32(Envelope.hopSamples) else { return nil }
        let nDb = Int(h[4]), nPeak = Int(h[5]), nSamples = Int(h[6])
        guard data.count == headerBytes + nDb * 4 + nPeak * 4 + nSamples * 2 else { return nil }
        return data.withUnsafeBytes { raw -> Envelope in
            var offset = headerBytes
            func read<T>(_ n: Int, _: T.Type) -> [T] {
                let size = MemoryLayout<T>.stride
                let out = [T](unsafeUninitializedCapacity: n) { buf, count in
                    let dst = UnsafeMutableRawBufferPointer(buf)
                    if n > 0 { dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + n * size)])) }
                    count = n
                }
                offset += n * size
                return out
            }
            let db = read(nDb, Float.self)
            let peak = read(nPeak, Float.self)
            let samples = withSamples ? read(nSamples, Int16.self) : []
            return Envelope(db: db, peak: peak, samples: samples)
        }
    }

    // MARK: Write

    static func encode(_ env: Envelope) -> Data {
        let header: [UInt32] = [magic, version, UInt32(Envelope.sampleRate), UInt32(Envelope.hopSamples),
                                UInt32(env.db.count), UInt32(env.peak.count), UInt32(env.samples.count)]
        var data = Data(capacity: header.count * 4 + env.db.count * 8 + env.samples.count * 2)
        header.withUnsafeBytes { data.append(contentsOf: $0) }
        env.db.withUnsafeBytes { data.append(contentsOf: $0) }
        env.peak.withUnsafeBytes { data.append(contentsOf: $0) }
        env.samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// Writes in the background, then trims the folder.
    static func save(_ env: Envelope, for source: MediaSource) {
        guard !isDisabled, let url = fileURL(for: source) else { return }
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try encode(env).write(to: url, options: .atomic)
                trim()
            } catch {
                // A cache that can't be written only means decoding again next time.
            }
        }
    }

    /// Drops least recently used files until the folder is under `limitBytes`.
    static func trim() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Int64, Date)? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }  // oldest first
        for (url, size, _) in entries where total > limitBytes {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    // MARK: Clear

    /// Removes every cached analysis; returns the bytes freed.
    @discardableResult
    static func clear() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bytes = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        try? FileManager.default.removeItem(at: directory)
        return bytes
    }
}
