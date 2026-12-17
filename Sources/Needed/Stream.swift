import Foundation
import Network

/// WS /v1/stream: incoming events, reconnecting with backoff.
@MainActor
final class Stream {
    /// A signal arrived; the server's event id, for the log.
    var onSignal: (String) -> Void = { _ in }
    /// Take signals to anyone too; set before `start` or followed by `restart`.
    var anyone = true
    /// This computer's device: the socket is then the device's, and the
    /// device's own settings decide what it takes (`anyone` is not sent).
    var device: String?
    /// The server turned `?device=` down (400): removed from another app.
    var onDeviceGone: () -> Void = {}
    var onAuthLost: () -> Void = {}
    /// The address book may have changed: on every (re)connect, since events
    /// could be missed while offline, and on a "sync" hint from the server.
    var onSync: () -> Void = {}
    /// `limits`: seconds until the next signal to anyone, and when the socket
    /// that says so was opened (`AnyoneWait.now`).
    var onLimits: (Int, TimeInterval) -> Void = { _, _ in }
    /// True once the server said "ready" on the current socket, false when it is gone.
    var onOnline: (Bool) -> Void = { _ in }

    private let auth: Auth
    private var task: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    /// Pings sent on the current socket and the last one answered.
    private var pingsSent = 0
    private var pongsSeen = 0
    private let path = NWPathMonitor()
    /// The interface in use ("en0", nil when offline), once known.
    private var network: String?
    private var networkKnown = false
    /// Bumped on every (re)connect; callbacks of an older socket are ignored.
    private var generation = 0
    private var backoff: Double = 1
    private var running = false
    /// The server turned the last handshake down: the cached token is stale.
    private var refreshToken = false
    private var online = false {
        didSet { if online != oldValue { onOnline(online) } }
    }
    /// When the current socket was opened, for how long it lived.
    private var connectedAt: Date?
    /// The same for `onLimits`.
    private var openedAt: TimeInterval = 0

    init(auth: Auth) {
        self.auth = auth
        path.pathUpdateHandler = { [weak self] p in
            let now = p.status == .satisfied ? p.availableInterfaces.first?.name ?? "?" : nil
            Task { @MainActor in self?.networkChanged(to: now) }
        }
        path.start(queue: .main)
    }

    func start() {
        guard !running else { return }
        Log.info("stream", "start")
        running = true
        backoff = 1
        connect()
    }

    func stop() {
        if running { Log.info("stream", "stop") }
        running = false
        teardown()
    }

    /// After sleep or a network change the old socket is likely dead.
    func restart() {
        guard running else { return }
        Log.info("stream", "restart")
        teardown()
        backoff = 1
        connect()
    }

    private func teardown() {
        generation += 1
        online = false
        pingTimer?.invalidate()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func connect() {
        generation += 1
        let gen = generation
        Task { @MainActor in
            let token: String
            do {
                token = try await auth.token(forceRefresh: refreshToken)
                refreshToken = false
            } catch let error as AuthError where error.endsSession {
                Log.error("stream", "no token: \(Log.describe(error)); the session is over")
                onAuthLost()
                return
            } catch {
                Log.error("stream", "no token: \(Log.describe(error))")
                scheduleReconnect(gen)
                return
            }
            guard running, gen == generation else { return }
            var url = URLComponents(url: Config.apiBase.appendingPathComponent("v1/stream"), resolvingAgainstBaseURL: false)!
            url.scheme = "wss"
            if let device {
                url.queryItems = [URLQueryItem(name: "device", value: device)]
            } else if !anyone {
                url.queryItems = [URLQueryItem(name: "anyone", value: "false")]
            }
            var req = URLRequest(url: url.url!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(Config.client, forHTTPHeaderField: "X-Client")
            let socket = URLSession.shared.webSocketTask(with: req)
            Log.info("stream", "connecting" + (device.map { " as device \($0)" } ?? (anyone ? "" : ", anyone=false")))
            connectedAt = Date()
            openedAt = AnyoneWait.now()
            task = socket
            socket.resume()
            receive(socket, gen)
            pingsSent = 0
            pongsSeen = 0
            pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.ping(socket, gen) }
            }
        }
    }

    /// A socket can die without an error (Wi-Fi gone, a router dropped it):
    /// TCP would notice only minutes later, so no pong in 10 s means reconnect.
    private func ping(_ socket: URLSessionWebSocketTask, _ gen: Int) {
        guard gen == generation else { return }
        pingsSent += 1
        let n = pingsSent
        socket.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                if let error {
                    Log.error("stream", "ping failed: \(Log.describe(error))")
                    self.scheduleReconnect(gen)
                } else {
                    self.pongsSeen = max(self.pongsSeen, n)
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, gen == self.generation, self.pongsSeen < n else { return }
            Log.error("stream", "no pong in 10 s: the socket is dead")
            self.scheduleReconnect(gen)
        }
    }

    /// Back online or on another network: the old socket is likely dead.
    private func networkChanged(to now: String?) {
        let changed = networkKnown && now != network
        if !networkKnown || changed { Log.info("network", now.map { "on \($0)" } ?? "offline") }
        network = now
        networkKnown = true
        if changed, now != nil {
            restart()
        }
    }

    private func receive(_ socket: URLSessionWebSocketTask, _ gen: Int) {
        socket.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure(let error):
                    let code = (socket.response as? HTTPURLResponse)?.statusCode
                    let lived = self.connectedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
                    Log.error("stream", "disconnected after \(lived) s: \(Log.describe(error))"
                        + (code.map { ", handshake HTTP \($0)" } ?? "")
                        + (socket.closeCode != .invalid ? ", close code \(socket.closeCode.rawValue)" : ""))
                    if code == 401 {
                        self.refreshToken = true
                    }
                    if code == 400, self.device != nil {
                        Log.info("stream", "the server turned down device \(self.device ?? "-"): removed from another app")
                        self.device = nil
                        self.onDeviceGone()
                    }
                    self.scheduleReconnect(gen)
                case .success(let message):
                    if case .string(let text) = message {
                        self.handle(text)
                    }
                    self.receive(socket, gen)
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let msg = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            Log.error("stream", "a message that isn't JSON (\(text.utf8.count) bytes)")
            return
        }
        switch msg["type"] as? String {
        case "ready":
            Log.info("stream", "ready")
            backoff = 1
            online = true
            onSync()
        case "sync":
            Log.info("stream", "sync hint")
            onSync()
        case "limits":
            guard let seconds = AnyoneWait.seconds(in: text) else {
                Log.info("stream", "limits without a time this version can read")
                return
            }
            Log.info("stream", "limits: the next signal to anyone in \(seconds) s")
            onLimits(seconds, openedAt)
        case "event":
            // Unknown types and versions are ignored, so old apps survive new events.
            guard let event = msg["event"] as? [String: Any],
                  event["type"] as? String == "signal",
                  event["v"] as? Int == 1 else {
                let event = msg["event"] as? [String: Any]
                Log.info("stream", "ignored event \(event?["type"] as? String ?? "?") v\(event?["v"] as? Int ?? 0)")
                return
            }
            onSignal((event["id"] as? String) ?? (event["id"] as? NSNumber)?.stringValue ?? "-")
        default:
            Log.info("stream", "ignored message \(msg["type"] as? String ?? "?")")
        }
    }

    private func scheduleReconnect(_ gen: Int) {
        guard running, gen == generation else { return }
        teardown()
        let next = generation
        let delay = backoff
        backoff = min(backoff * 2, 60)
        Log.info("stream", "reconnecting in \(Int(delay)) s")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.running, self.generation == next else { return }
            self.connect()
        }
    }
}
