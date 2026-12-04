import Foundation
import Network
import LLMClient

/// MCP over streamable HTTP on 127.0.0.1 for the CLI processes. Each session has its own route,
/// `POST /mcp/<key>`, guarded by `Authorization: Bearer <secret>`. Thread-safe.
final class MCPServer: @unchecked Sendable {
    static let shared = MCPServer()

    private struct Route {
        var secret: String
        var tools: [ToolSpec]
        var handler: @Sendable (MCPCall) async -> MCPResult
    }

    /// Guards `routes`, `listener`, `boundPort`.
    private let lock = NSLock()
    /// Serialises start/stop.
    private let lifecycle = NSLock()
    private let queue = DispatchQueue(label: "aistudio.mcp-server")
    private var routes: [String: Route] = [:]
    private var listener: NWListener?
    private var boundPort: UInt16?
    /// Only touched on `queue`.
    private var connections: [ObjectIdentifier: Connection] = [:]

    init() {}

    var port: UInt16? { lock.withLock { boundPort } }

    // MARK: Lifecycle

    struct StartError: Error, CustomStringConvertible {
        var description: String
    }

    func start() throws -> UInt16 {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        if let p = port { return p }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)

        final class Outcome: @unchecked Sendable {
            let sem = DispatchSemaphore(value: 0)
            var error: Error?
            var signalled = false
        }
        let outcome = Outcome()
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                if !outcome.signalled { outcome.signalled = true; outcome.sem.signal() }
            case .failed(let e):
                if !outcome.signalled { outcome.error = e; outcome.signalled = true; outcome.sem.signal() }
                self?.listenerDied(listener)
            case .cancelled:
                if !outcome.signalled {
                    outcome.error = StartError(description: "listener cancelled")
                    outcome.signalled = true
                    outcome.sem.signal()
                }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        listener.start(queue: queue)

        if outcome.sem.wait(timeout: .now() + 5) == .timedOut {
            listener.cancel()
            throw StartError(description: "MCP server did not become ready within 5 s")
        }
        if let e = outcome.error {
            listener.cancel()
            throw e
        }
        guard let p = listener.port?.rawValue else {
            listener.cancel()
            throw StartError(description: "MCP server has no port")
        }
        lock.withLock {
            self.listener = listener
            self.boundPort = p
        }
        return p
    }

    private func listenerDied(_ l: NWListener?) {
        lock.withLock {
            if let l, l === listener { listener = nil; boundPort = nil }
        }
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let l: NWListener? = lock.withLock {
            let l = listener
            listener = nil
            boundPort = nil
            routes.removeAll()
            return l
        }
        l?.cancel()
        queue.async {
            let all = Array(self.connections.values)
            self.connections.removeAll()
            all.forEach { $0.shutdown() }
        }
    }

    // MARK: Routes

    func register(key: String, secret: String, tools: [ToolSpec],
                  handler: @escaping @Sendable (MCPCall) async -> MCPResult) {
        lock.withLock { routes[key] = Route(secret: secret, tools: tools, handler: handler) }
    }

    func update(key: String, tools: [ToolSpec]) {
        lock.withLock { routes[key]?.tools = tools }
    }

    func unregister(key: String) {
        lock.withLock { _ = routes.removeValue(forKey: key) }
    }

    private func route(_ key: String) -> Route? { lock.withLock { routes[key] } }

    // MARK: Connections

    private func accept(_ nw: NWConnection) {
        let c = Connection(nw, server: self)
        connections[ObjectIdentifier(c)] = c
        c.start()
    }

    fileprivate func connectionClosed(_ c: Connection) {
        connections.removeValue(forKey: ObjectIdentifier(c))
    }

    // MARK: HTTP

    fileprivate struct Request {
        var method: String
        var path: String
        var headers: [String: String]   // lower-cased names
        var body: Data
    }

    fileprivate struct Response {
        var status: Int
        var body: Data = Data()
    }

    /// Answers one request; `done` is called once, possibly much later (a `tools/call`).
    fileprivate func handle(_ req: Request, done: @escaping @Sendable (Response) -> Void) {
        let path = req.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? req.path
        let prefix = "/mcp/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return done(Response(status: 404)) }
        let key = String(path.dropFirst(prefix.count))
        guard let route = route(key) else { return done(Response(status: 404)) }

        let auth = req.headers["authorization"] ?? ""
        guard auth == "Bearer \(route.secret)" else { return done(Response(status: 401)) }

        guard req.method == "POST" else { return done(Response(status: 405)) }

        guard let any = try? JSONSerialization.jsonObject(with: req.body, options: [.fragmentsAllowed]) else {
            return done(Response(status: 400))
        }
        guard let msg = any as? [String: Any] else { return done(Response(status: 400)) }   // batches: 400
        guard let rawID = msg["id"], !(rawID is NSNull) else { return done(Response(status: 202)) }
        let id = Self.jsonValue(rawID)
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]

        func reply(_ result: JSONValue) {
            done(Self.ok(["jsonrpc": .string("2.0"), "id": id, "result": result]))
        }

        switch method {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? "2025-06-18"
            reply(.object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object(["name": .string("aistudio"), "version": .string("1")]),
            ]))
        case "tools/list":
            let tools: [JSONValue] = route.tools.map { spec in
                var schema = spec.parameters
                if case .object = schema {} else {
                    schema = .object(["type": .string("object"), "properties": .object([:])])
                }
                return .object([
                    "name": .string(spec.name),
                    "description": .string(spec.description),
                    "inputSchema": schema,
                ])
            }
            reply(.object(["tools": .array(tools)]))
        case "ping":
            reply(.object([:]))
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args: JSONValue
            if let a = params["arguments"], !(a is NSNull) { args = Self.jsonValue(a) } else { args = .object([:]) }
            let call = MCPCall(name: name, arguments: args, argumentsJSON: Self.compactJSON(args))
            let handler = route.handler
            Task {
                let r = await handler(call)
                var content: [JSONValue] = [.object(["type": .string("text"), "text": .string(r.text)])]
                for img in r.images {
                    content.append(.object([
                        "type": .string("image"),
                        "data": .string(img.base64),
                        "mimeType": .string(img.mimeType),
                    ]))
                }
                reply(.object(["content": .array(content), "isError": .bool(r.isError)]))
            }
        default:
            done(Self.ok([
                "jsonrpc": .string("2.0"), "id": id,
                "error": .object(["code": .number(-32601), "message": .string("Method not found")]),
            ]))
        }
    }

    private static func ok(_ object: [String: JSONValue]) -> Response {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        let data = (try? enc.encode(JSONValue.object(object))) ?? Data("{}".utf8)
        return Response(status: 200, body: data)
    }

    static func compactJSON(_ v: JSONValue) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let d = try? enc.encode(v) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func jsonValue(_ v: Any) -> JSONValue {
        if v is NSNull { return .null }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        }
        if let s = v as? String { return .string(s) }
        if let a = v as? [Any] { return .array(a.map(jsonValue)) }
        if let d = v as? [String: Any] { return .object(d.mapValues(jsonValue)) }
        return .null
    }

    fileprivate static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        default: "Error"
        }
    }

    // MARK: One connection

    /// Parses requests off a keep-alive connection and answers them one after another. Every method runs on the
    /// server queue (Network callbacks and the hops back from handler tasks).
    fileprivate final class Connection: @unchecked Sendable {
        private let nw: NWConnection
        private unowned let server: MCPServer
        private var buffer = Data()
        private var busy = false
        private var closed = false
        private static let maxBody = 256 * 1024 * 1024

        init(_ nw: NWConnection, server: MCPServer) {
            self.nw = nw
            self.server = server
        }

        func start() {
            nw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.close()
                default: break
                }
            }
            nw.start(queue: server.queue)
            receive()
        }

        func shutdown() {
            closed = true
            nw.cancel()
        }

        private func close() {
            guard !closed else { return }
            closed = true
            nw.cancel()
            server.connectionClosed(self)
        }

        private func receive() {
            nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.processBuffer()
                }
                if error != nil || isComplete {
                    self.close()
                } else if !self.closed {
                    self.receive()
                }
            }
        }

        private func processBuffer() {
            guard !busy, !closed else { return }
            guard let req = takeRequest() else { return }
            busy = true
            server.handle(req) { [weak self] resp in
                guard let self else { return }
                self.server.queue.async { self.send(resp) }
            }
        }

        private func send(_ resp: Response) {
            guard !closed else { return }   // peer went away: drop it
            var head = "HTTP/1.1 \(resp.status) \(MCPServer.reason(resp.status))\r\n"
            if resp.status == 200 { head += "Content-Type: application/json\r\n" }
            head += "Content-Length: \(resp.body.count)\r\nConnection: keep-alive\r\n\r\n"
            var out = Data(head.utf8)
            out.append(resp.body)
            nw.send(content: out, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil { self.close(); return }
                self.busy = false
                self.processBuffer()
            })
        }

        /// Removes and returns the first complete request in the buffer, if there is one.
        private func takeRequest() -> Request? {
            let sep = Data("\r\n\r\n".utf8)
            guard let r = buffer.range(of: sep) else { return nil }
            let headData = buffer[buffer.startIndex..<r.lowerBound]
            let head = String(decoding: headData, as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
            guard requestLine.count >= 2 else { close(); return nil }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
            let length = Int(headers["content-length"] ?? "0") ?? 0
            guard length >= 0, length <= Self.maxBody else { close(); return nil }
            let bodyStart = r.upperBound
            guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return nil }
            let bodyEnd = buffer.index(bodyStart, offsetBy: length)
            let body = Data(buffer[bodyStart..<bodyEnd])
            buffer = Data(buffer[bodyEnd...])
            return Request(method: String(requestLine[0]).uppercased(), path: String(requestLine[1]),
                           headers: headers, body: body)
        }
    }
}
