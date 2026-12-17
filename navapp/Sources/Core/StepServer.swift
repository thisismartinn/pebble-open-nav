import CryptoKit
import Foundation
import Network

/// Tiny HTTP + RFC 6455 WebSocket server bound to loopback only (127.0.0.1), so
/// no other device can reach it. The Pebble app's watchapp JavaScript polls
/// GET /step (or upgrades to /ws) on every Tick and receives pushed updates when
/// PKJS is awake.
public final class StepServer: @unchecked Sendable {
    public static let port: UInt16 = 8765

    public enum State: Equatable, Sendable {
        case starting, running
        case failed(String)
    }

    /// Called on the server's queue whenever the listener's state changes.
    public var onStateChange: (@Sendable (State) -> Void)?
    /// Called on the server's queue for every GET /step or WS tick, with the time since
    /// the previous one (nil for the first).
    public var onPoll: (@Sendable (_ time: Date, _ gap: TimeInterval?) -> Void)?

    /// A longer gap between polls means the watchapp was closed in between, so the
    /// next poll starts a new session.
    public static let sessionGap: TimeInterval = 30

    private let queue = DispatchQueue(label: "StepServer")
    private let lock = NSLock()
    private var listener: NWListener?
    private var body = Data(#"{"active":false}"#.utf8)
    private var lastRequest: Date?
    private var maxGap: TimeInterval = 0
    private var requests = 0
    private var version: String?
    private var wsClients: [ObjectIdentifier: NWConnection] = [:]
    private var wsBuffers: [ObjectIdentifier: Data] = [:]

    public init() {}

    /// Replaces what GET /step returns and pushes immediately to connected WebSocket clients.
    public func publish(_ step: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: step) else { return }
        lock.lock()
        let changed = body != data
        body = data
        lock.unlock()
        guard changed else { return }
        queue.async {
            guard !self.wsClients.isEmpty else { return }
            let frame = Self.wsFrame(opcode: 0x1, payload: data)
            for conn in self.wsClients.values {
                conn.send(content: frame, completion: .contentProcessed { _ in })
            }
        }
    }

    /// When the watch last polled, and the longest gap between polls and their count
    /// in the current watchapp session. A growing gap with the phone locked means iOS
    /// suspended the Pebble app. `version` is the watchapp's, from its last poll (`v`);
    /// nil before v0.4, which didn't send it.
    public var pollStats: (last: Date?, maxGap: TimeInterval, count: Int, version: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (lastRequest, maxGap, requests, version)
    }

    /// Starts counting afresh, e.g. for a new trip. Keeps the last poll time, so the
    /// watch still shows as connected.
    public func resetStats() {
        lock.lock()
        maxGap = 0
        requests = 0
        lock.unlock()
    }

    /// Counts a poll and returns the time since the previous one, and the body to serve.
    func recordPoll(at now: Date, version: String? = nil) -> (gap: TimeInterval?, body: Data) {
        lock.lock()
        defer { lock.unlock() }
        let gap = lastRequest.map { now.timeIntervalSince($0) }
        if let gap, gap > Self.sessionGap {
            requests = 0
            maxGap = 0
        } else if let gap {
            maxGap = max(maxGap, gap)
        }
        lastRequest = now
        requests += 1
        self.version = version
        return (gap, body)
    }

    /// Starts listening if not already. Safe to call repeatedly, e.g. when the
    /// app returns to the foreground or a trip starts.
    public func start() {
        queue.async { self.startOnQueue() }
    }

    public func stop() {
        queue.async {
            self.closeAllWebSockets()
            self.listener?.cancel()
            self.listener = nil
        }
    }

    /// Replaces the listener with a new one. While the app is suspended (e.g. locked after
    /// a trip, with GPS off) iOS can tear down the socket without the listener reporting it,
    /// so `start()` would keep a dead listener. Call it when the app comes back.
    /// The new listener starts once the old one has let go of the port: binding it any
    /// sooner fails with "Address already in use".
    public func restart() {
        queue.async {
            self.closeAllWebSockets()
            guard let old = self.listener else { return self.startOnQueue() }
            self.listener = nil
            old.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { self?.startOnQueue() }
            }
            old.cancel()
            // In case the old listener never reports its cancellation (startOnQueue runs once).
            self.queue.asyncAfter(deadline: .now() + 1) { self.startOnQueue() }
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        onStateChange?(.starting)
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
        } catch {
            onStateChange?(.failed(error.localizedDescription))
            restartSoon()
            return
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        // iOS can tear down a listening socket (e.g. after the app was suspended);
        // restart instead of silently leaving the watch with nothing to reach.
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onStateChange?(.running)
            case .failed(let error), .waiting(let error):
                self.onStateChange?(.failed(error.localizedDescription))
                listener?.cancel()
                if self.listener === listener { self.listener = nil }
                self.restartSoon()
            case .cancelled where self.listener === listener:
                // Cancelled by the system, not by stop() or restart(), which clear it first.
                self.listener = nil
                self.restartSoon()
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func restartSoon() {
        queue.asyncAfter(deadline: .now() + 2) { self.startOnQueue() }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let lines = request.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            let path = requestLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            if path.hasPrefix("/ws"),
               headers["upgrade"]?.lowercased() == "websocket",
               let wsKey = headers["sec-websocket-key"] {
                let accept = Self.webSocketAccept(for: wsKey)
                let handshake = "HTTP/1.1 101 Switching Protocols\r\n"
                    + "Upgrade: websocket\r\n"
                    + "Connection: Upgrade\r\n"
                    + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
                let id = ObjectIdentifier(connection)
                self.wsClients[id] = connection
                self.wsBuffers[id] = Data()
                let now = Date()
                let version = URLComponents(string: path)?.queryItems?.first { $0.name == "v" }?.value
                let (gap, body) = self.recordPoll(at: now, version: version)
                self.onPoll?(now, gap)
                let welcome = Data(handshake.utf8) + Self.wsFrame(opcode: 0x1, payload: body)
                connection.send(content: welcome, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection else { return }
                    if error != nil {
                        self.closeWebSocket(id: id)
                    } else {
                        self.receiveWebSocket(connection, id: id)
                    }
                })
                return
            }

            let response: Data
            if path.hasPrefix("/step") {
                let now = Date()
                let version = URLComponents(string: path)?.queryItems?.first { $0.name == "v" }?.value
                let (gap, body) = self.recordPoll(at: now, version: version)
                self.onPoll?(now, gap)
                response = Self.http(status: "200 OK", body: body)
            } else {
                response = Self.http(status: "404 Not Found", body: Data())
            }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func receiveWebSocket(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }
            if let data, !data.isEmpty {
                var buf = self.wsBuffers[id] ?? Data()
                buf.append(data)
                if !self.processWebSocketFrames(&buf, for: connection, id: id) {
                    self.closeWebSocket(id: id)
                    return
                }
                self.wsBuffers[id] = buf
            }
            if isComplete || error != nil {
                self.closeWebSocket(id: id)
                return
            }
            self.receiveWebSocket(connection, id: id)
        }
    }

    private func processWebSocketFrames(_ buf: inout Data, for connection: NWConnection, id: ObjectIdentifier) -> Bool {
        while buf.count >= 2 {
            let b0 = buf[buf.startIndex]
            let b1 = buf[buf.startIndex + 1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var offset = 2
            if payloadLen == 126 {
                guard buf.count >= offset + 2 else { return true }
                payloadLen = (Int(buf[buf.startIndex + offset]) << 8) | Int(buf[buf.startIndex + offset + 1])
                offset += 2
            } else if payloadLen == 127 {
                guard buf.count >= offset + 8 else { return true }
                var rawLen: UInt64 = 0
                for j in 0..<8 {
                    rawLen = (rawLen << 8) | UInt64(buf[buf.startIndex + offset + j])
                }
                guard rawLen <= 65536 else { return false }
                payloadLen = Int(rawLen)
                offset += 8
            }
            let maskOffset = offset
            let maskLen = masked ? 4 : 0
            let totalLen = offset + maskLen + payloadLen
            guard buf.count >= totalLen else { return true }

            var payload = Data(buf[(buf.startIndex + offset + maskLen)..<(buf.startIndex + totalLen)])
            if masked {
                let maskBytes = [
                    buf[buf.startIndex + maskOffset],
                    buf[buf.startIndex + maskOffset + 1],
                    buf[buf.startIndex + maskOffset + 2],
                    buf[buf.startIndex + maskOffset + 3],
                ]
                for i in 0..<payload.count {
                    payload[i] ^= maskBytes[i & 3]
                }
            }
            buf = Data(buf.dropFirst(totalLen))

            switch opcode {
            case 0x8:  // close
                connection.send(content: Self.wsFrame(opcode: 0x8, payload: Data()), completion: .contentProcessed { _ in })
                return false
            case 0x9:  // ping -> pong
                connection.send(content: Self.wsFrame(opcode: 0xA, payload: payload), completion: .contentProcessed { _ in })
            case 0x1:  // text tick
                let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
                let version = obj?["v"] as? String
                let now = Date()
                let (gap, body) = recordPoll(at: now, version: version)
                onPoll?(now, gap)
                connection.send(content: Self.wsFrame(opcode: 0x1, payload: body), completion: .contentProcessed { _ in })
            default:
                break
            }
        }
        return true
    }

    private func closeWebSocket(id: ObjectIdentifier) {
        wsClients.removeValue(forKey: id)?.cancel()
        wsBuffers.removeValue(forKey: id)
    }

    private func closeAllWebSockets() {
        for conn in wsClients.values { conn.cancel() }
        wsClients.removeAll()
        wsBuffers.removeAll()
    }

    private static func webSocketAccept(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }

    private static func wsFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data()
        out.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            out.append(UInt8(len))
        } else if len <= 0xFFFF {
            out.append(126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    private static func http(status: String, body: Data) -> Data {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
