import Foundation
import IOKit.pwr_mgt
import Network
import Observation
import SystemConfiguration

/// iPhone remote: a tiny HTTP server on the local network. Safari on the phone opens the remote page
/// (`RemotePage`), whose gestures POST `/cmd/play|prev|next|replay|subs` (Space / A / D / S / V) and whose top buttons
/// POST `/cmd/mode|bookmark` (M / B). `GET /state` keeps those buttons in step with the Mac.
/// A token in the URL keeps other devices on the network from driving the app.
@Observable @MainActor
final class RemoteServer {
    static let shared = RemoteServer()
    /// 8765, fixed so a phone's home-screen bookmark keeps working (`CUTREPEATER_REMOTE_PORT` for testing).
    static let port: UInt16 = ProcessInfo.processInfo.environment["CUTREPEATER_REMOTE_PORT"].flatMap(UInt16.init) ?? 8765

    enum Command: String { case play, prev, next, replay, mode, subs, bookmark }

    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var lastCommandAt: Date?
    var showSheet = false

    /// Starts with the app when on (UserDefaults `remoteEnabled`, or `CUTREPEATER_REMOTE=1`).
    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "remoteEnabled") }
        set {
            UserDefaults.standard.set(newValue, forKey: "remoteEnabled")
            newValue ? start() : stop()
        }
    }

    @ObservationIgnored private weak var model: ProjectModel?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "CutRepeater.remote")
    /// Held while the server runs: no App Nap and no idle system sleep, so the phone can still reach us.
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var restartTask: Task<Void, Never>?

    let token: String = {
        if let t = UserDefaults.standard.string(forKey: "remoteToken"), !t.isEmpty { return t }
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        let t = String((0..<8).map { _ in chars.randomElement()! })
        UserDefaults.standard.set(t, forKey: "remoteToken")
        return t
    }()

    func attach(_ model: ProjectModel) {
        self.model = model
        if isEnabled || ProcessInfo.processInfo.environment["CUTREPEATER_REMOTE"] == "1" { start() }
    }

    // MARK: Addresses

    /// `http://<name>.local:8765/?t=…` first (survives IP changes), then the IPv4 address.
    var urls: [String] {
        var hosts: [String] = []
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { hosts.append("\(name).local") }
        if let ip = Self.localIPv4() { hosts.append(ip) }
        return hosts.map { "http://\($0):\(Self.port)/?t=\(token)" }
    }

    private static func localIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            let flags = Int32(ifa.ifa_flags)
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  String(cString: ifa.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    // MARK: Listener

    func start() {
        guard listener == nil else { return }
        restartTask?.cancel()
        lastError = nil
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "iPhone remote is listening")
        }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerState(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            lastError = tr("리모컨 서버를 시작하지 못했습니다: \(error.localizedDescription)", "Couldn't start the remote server: \(error.localizedDescription)")
        }
    }

    func stop() {
        restartTask?.cancel()
        listener?.cancel()
        listener = nil
        isRunning = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    /// The listener can fail when the network goes away (Wi-Fi change, sleep); try again while enabled.
    private func scheduleRestart() {
        listener?.cancel()
        listener = nil
        isRunning = false
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.listener == nil else { return }
            self.start()
        }
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            isRunning = true
            lastError = nil
        case .failed(let error):
            lastError = tr("포트 \(Self.port)를 열 수 없습니다: \(error.localizedDescription) (다시 시도 중)", "Can't open port \(Self.port): \(error.localizedDescription) (retrying)")
            scheduleRestart()
        case .waiting(let error):
            lastError = tr("네트워크를 기다리는 중: \(error.localizedDescription)", "Waiting for the network: \(error.localizedDescription)")
        case .cancelled:
            isRunning = false
        default:
            break
        }
    }

    // MARK: HTTP

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
        // Safari may open a connection ahead of time and never use it; don't keep those forever.
        queue.asyncAfter(deadline: .now() + 15) { connection.cancel() }
    }

    /// Reads until the end of the request headers (the remote never sends a body), then answers.
    private nonisolated func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                let head = String(decoding: buffer, as: UTF8.self)
                Task { @MainActor in
                    guard let self else { connection.cancel(); return }
                    let response = await self.respond(to: head)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if done || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self?.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String) async -> Data {
        let requestLine = head.prefix(while: { $0 != "\r" && $0 != "\n" }).split(separator: " ")
        guard requestLine.count >= 2 else { return Self.reply(400, "text/plain", "bad request") }
        let method = String(requestLine[0])
        let target = URLComponents(string: String(requestLine[1]))
        let path = target?.path ?? "/"
        let givenToken = target?.queryItems?.first(where: { $0.name == "t" })?.value

        if method == "GET" && (path == "/" || path == "/index.html") {
            return Self.reply(200, "text/html; charset=utf-8", RemotePage.html)
        }
        if method == "GET" && path == "/state" {
            guard givenToken == token else { return Self.reply(403, "application/json", #"{"ok":false,"error":"token"}"#) }
            return Self.reply(200, "application/json", state())
        }
        guard method == "POST", path.hasPrefix("/cmd/"),
              let command = Command(rawValue: String(path.dropFirst("/cmd/".count))) else {
            return Self.reply(404, "text/plain", "not found")
        }
        guard givenToken == token else { return Self.reply(403, "application/json", #"{"ok":false,"error":"token"}"#) }
        return Self.reply(200, "application/json", await perform(command))
    }

    /// Runs a command like the keyboard does (Space / A / D) and reports where playback is.
    private func perform(_ command: Command) async -> String {
        lastCommandAt = Date()
        Self.declareUserActivity()
        guard let model, model.info != nil else { return #"{"ok":false,"error":"nomedia"}"# }
        switch command {
        case .play: model.playback.togglePlay()
        case .prev: model.goToSegment(offset: -1)
        case .next: model.goToSegment(offset: 1)
        case .replay: model.replaySegment()
        case .mode: model.repeatMode.toggle()
        case .subs: if model.subtitles != nil { model.showSubtitles.toggle() }
        case .bookmark: model.toggleBookmarkAtPlayhead()
        }
        if command == .prev || command == .next {
            try? await Task.sleep(for: .milliseconds(150))  // let the seek land so the sentence number is current
        }
        return state()
    }

    /// What the remote page shows: play state, sentence, mode, subtitles and the sentence's bookmark.
    private func state() -> String {
        guard let model, model.info != nil else { return #"{"ok":false,"error":"nomedia"}"# }
        let hasSubs = model.subtitles != nil
        return #"{"ok":true,"playing":\#(model.playback.isPlaying),"sentence":\#(model.currentSegment + 1),"#
            + #""count":\#(model.sentenceCount),"repeat":\#(model.repeatMode),"#
            + #""hasSubs":\#(hasSubs),"subs":\#(hasSubs && model.showSubtitles),"#
            + #""bookmarked":\#(model.bookmarked.indices.contains(model.currentSegment) && model.bookmarked[model.currentSegment])}"#
    }

    /// A remote gesture counts as using the Mac, like a key press: it wakes the display and resets
    /// the idle timers (the screen would otherwise dim and sleep while studying from the phone).
    private static func declareUserActivity() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("CutRepeater iPhone remote" as CFString, kIOPMUserActiveLocal, &id)
    }

    private nonisolated static func reply(_ status: Int, _ type: String, _ body: String) -> Data {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found"][status] ?? "OK"
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(bytes.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + bytes
    }
}
