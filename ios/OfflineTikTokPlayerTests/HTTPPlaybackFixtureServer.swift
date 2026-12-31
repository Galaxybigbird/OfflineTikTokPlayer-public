import Foundation
import Network

/// Test-only, loopback-bound HTTP server. All state belongs to its serial queue;
/// the only readable resources are the supplied, small synthetic fixture files.
final class HTTPPlaybackFixtureServer: @unchecked Sendable {
    enum RangeFault: Sendable {
        case unanswered
        case disconnect(after: Int)
        case unavailable
    }
    struct Counts {
        var requests = 0, ranges = 0, bytes = 0, stalled = 0
        var rangesByPath: [String: Int] = [:]
        var failedRanges = 0
        var starts: [Int] = []
        var cutOffset: Int?
        var retryDelay: TimeInterval?
    }
    private let queue = DispatchQueue(label: "HTTPPlaybackFixtureServer")
    private let listener: NWListener
    private let files: [String: Data]
    private let stalledPaths: Set<String>
    private var rangeFaults: [RangeFault]
    private let holdCutIn: Range<Int>?
    private var cutReleased = false
    private var lastPrefixAt: TimeInterval?
    private var heldCut: (NWConnection, String, String, Data)?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var ready: CheckedContinuation<URL, Error>?
    private var counts = Counts()

    init(files: [String: Data], stalledPaths: Set<String> = [], rangeFaults: [RangeFault] = [],
         holdCutIn: Range<Int>? = nil) throws {
        self.files = files
        self.stalledPaths = stalledPaths
        self.rangeFaults = rangeFaults
        self.holdCutIn = holdCutIn
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { reply in
            queue.async {
                self.ready = reply
                self.listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener.port,
                              let url = URL(string: "http://localhost:\(port.rawValue)/") else { return }
                        self.finishStart(.success(url))
                    case .failed(let error): self.finishStart(.failure(error))
                    case .cancelled: self.finishStart(.failure(URLError(.cancelled)))
                    default: break
                    }
                }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 2) {
                    if self.ready != nil {
                        self.finishStart(.failure(URLError(.timedOut)))
                        self.listener.cancel()
                    }
                }
            }
        }
    }

    private func finishStart(_ result: Result<URL, Error>) {
        let reply = ready; ready = nil; reply?.resume(with: result)
    }

    func snapshot() -> Counts { queue.sync { counts } }

    func releaseCut(leaveSocketOpen: Bool = false, pacePrefix: Bool = false) {
        queue.sync {
            cutReleased = true
            if let (connection, status, fields, bytes) = heldCut {
                heldCut = nil
                send(connection, status: status, fields: fields, body: bytes,
                     leaveSocketOpen: leaveSocketOpen, pacePrefix: pacePrefix)
            }
        }
    }

    func stop() {
        queue.sync {
            heldCut = nil
            listener.cancel()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            finishStart(.failure(URLError(.cancelled)))
        }
    }

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .failed = state, let connection { self?.close(connection) }
        }
        connection.start(queue: queue)
        receive(connection, header: Data())
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = header
            if let data { accumulated.append(data) }
            guard accumulated.count <= 16_384 else { self.close(connection); return }
            if accumulated.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(connection, header: accumulated)
            } else if error != nil || complete { self.close(connection) }
            else { self.receive(connection, header: accumulated) }
        }
    }

    private func respond(_ connection: NWConnection, header: Data) {
        guard let text = String(data: header, encoding: .utf8) else { close(connection); return }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, first[0] == "GET" || first[0] == "HEAD" else {
            send(connection, status: "404 Not Found", fields: "Content-Length: 0\r\n", body: Data()); return
        }
        let path = String(first[1])
        if stalledPaths.contains(path) {
            counts.stalled += 1
            return // stop() releases the unanswered request with the rest of the fixture.
        }
        guard let file = files[path] else {
            send(connection, status: "404 Not Found", fields: "Content-Length: 0\r\n", body: Data()); return
        }
        counts.requests += 1
        let rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
        var lower = 0, upper = file.count, status = "200 OK", fields = ""
        if let rangeHeader {
            let value = rangeHeader.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("bytes="), !value.contains(",") else {
                send(connection, status: "416 Range Not Satisfiable", fields: "Content-Range: bytes */\(file.count)\r\nContent-Length: 0\r\n", body: Data()); return
            }
            let bounds = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2 else { close(connection); return }
            if bounds[0].isEmpty, let suffix = Int(bounds[1]), suffix > 0 {
                lower = max(0, file.count - suffix)
            } else if let start = Int(bounds[0]), start >= 0, start < file.count {
                lower = start
                if !bounds[1].isEmpty {
                    guard let end = Int(bounds[1]), end >= start else { close(connection); return }
                    upper = min(end, file.count - 1) + 1
                }
            } else {
                send(connection, status: "416 Range Not Satisfiable", fields: "Content-Range: bytes */\(file.count)\r\nContent-Length: 0\r\n", body: Data()); return
            }
            counts.ranges += 1; status = "206 Partial Content"
            counts.rangesByPath[path, default: 0] += 1
            fields += "Content-Range: bytes \(lower)-\(upper - 1)/\(file.count)\r\n"
        }
        var body = first[0] == "HEAD" ? Data() : file.subdata(in: lower..<upper)
        if first[0] == "GET", rangeHeader != nil {
            if counts.starts.count < 64 { counts.starts.append(lower) }
            if lower == counts.cutOffset, let lastPrefixAt, counts.retryDelay == nil {
                counts.retryDelay = ProcessInfo.processInfo.systemUptime - lastPrefixAt
            }
            if !rangeFaults.isEmpty, holdCutIn?.contains(lower) != false {
                counts.failedRanges += 1
                switch rangeFaults.removeFirst() {
                case .unanswered:
                    counts.stalled += 1
                    return
                case .disconnect(let count):
                    // Advertise the whole range, then drop the connection mid-body.
                    body = Data(body.prefix(count))
                    counts.cutOffset = lower + body.count
                case .unavailable:
                    send(connection, status: "503 Service Unavailable", fields: "Content-Length: 0\r\n", body: Data())
                    return
                }
            }
        }
        counts.bytes += body.count
        fields += "Accept-Ranges: bytes\r\nContent-Type: video/mp4\r\nContent-Length: \(upper - lower)\r\n"
        if holdCutIn != nil, !cutReleased, first[0] == "GET", body.count < upper - lower {
            heldCut = (connection, status, fields, body)
            return
        }
        send(connection, status: status, fields: fields, body: body,
             dropAfterPrefix: first[0] == "GET" && body.count < upper - lower)
    }

    private func send(_ connection: NWConnection, status: String, fields: String, body: Data,
                      leaveSocketOpen: Bool = false, pacePrefix: Bool = false, dropAfterPrefix: Bool = false) {
        var payload = Data("HTTP/1.1 \(status)\r\n\(fields)Connection: close\r\n\r\n".utf8)
        if leaveSocketOpen {
            // Send a valid prefix and then go silent, without a TCP close.
            counts.stalled += 1
            let part = pacePrefix ? body.count / 4 : 0
            payload.append(body.prefix(body.count - 2 * part))
            if part == 0 { lastPrefixAt = ProcessInfo.processInfo.systemUptime }
            connection.send(content: payload, completion: .contentProcessed { _ in })
            // A healthy range can take longer than the idle threshold in total.
            // Each burst must extend the deadline before silence begins.
            if part > 0 {
                for index in 1...2 {
                    let end = body.count - (2 - index) * part
                    queue.asyncAfter(deadline: .now() + 0.5 * Double(index)) { [weak self] in
                        guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
                        if index == 2 { self.lastPrefixAt = ProcessInfo.processInfo.systemUptime }
                        connection.send(content: body.subdata(in: (end - part)..<end),
                                        completion: .contentProcessed { _ in })
                    }
                }
            }
            return
        }
        payload.append(body)
        if dropAfterPrefix {
            // Let URLSession receive the one-byte probe before the disconnect.
            // With an immediate FIN it can legitimately receive zero bytes.
            connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
                self?.queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                    self?.close(connection)
                }
            })
            return
        }
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [weak self] _ in self?.close(connection) })
    }
}

actor HTTPPlaybackCacheGate {
    private var released = false
    private var cancelled = false
    func release() { released = true }
    func cancel() { cancelled = true; released = true }
    func wait() async throws {
        while !released { try await Task.sleep(for: .milliseconds(10)) }
        if cancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
}
