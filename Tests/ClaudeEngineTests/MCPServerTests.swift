import Foundation
import Testing
import LLMClient
@testable import ClaudeEngine

/// Runs against a real listener on 127.0.0.1 (needs local port binding).
struct MCPServerTests {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ v: T) { _value = v }
        var value: T { get { lock.withLock { _value } } set { lock.withLock { _value = newValue } } }
    }

    struct Reply {
        var status: Int
        var headers: [String: String]
        var data: Data
        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    }

    struct Fixture {
        let server = MCPServer()
        let key = "k" + UUID().uuidString
        let secret = "s" + UUID().uuidString
        let port: UInt16

        init(tools: [ToolSpec] = [], handler: @escaping @Sendable (MCPCall) async -> MCPResult = { _ in MCPResult(text: "") }) throws {
            port = try server.start()
            server.register(key: key, secret: secret, tools: tools, handler: handler)
        }

        func url(_ key: String? = nil) -> URL { URL(string: "http://127.0.0.1:\(port)/mcp/\(key ?? self.key)")! }

        func send(_ method: String = "POST", body: String? = nil, key: String? = nil, secret: String? = nil) async throws -> Reply {
            var req = URLRequest(url: url(key))
            req.httpMethod = method
            req.setValue("Bearer \(secret ?? self.secret)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(body.utf8)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as! HTTPURLResponse
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields { headers["\(k)".lowercased()] = "\(v)" }
            return Reply(status: http.statusCode, headers: headers, data: data)
        }
    }

    @Test func initializeEchoesProtocolVersion() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        #expect(r.status == 200)
        #expect(r.headers["content-type"] == "application/json")
        let json = try #require(r.json)
        #expect(json["id"] as? Int == 1)
        let result = try #require(json["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-03-26")
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "aistudio")

        let r2 = try await f.send(body: #"{"jsonrpc":"2.0","id":"abc","method":"initialize"}"#)
        #expect(r2.json?["id"] as? String == "abc")
        #expect((r2.json?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
    }

    @Test func notificationIs202() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(r.status == 202)
        #expect(r.data.isEmpty)
    }

    @Test func toolsListShowsRegisteredSpecs() async throws {
        let spec = ToolSpec(name: "make_picture", description: "Makes one",
                            parameters: .object(["type": .string("object"), "properties": .object(["p": .object(["type": .string("string")])])]))
        let bare = ToolSpec(name: "bare", description: "No schema", parameters: .null)
        let f = try Fixture(tools: [spec, bare])
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = try #require((r.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.count == 2)
        #expect(tools[0]["name"] as? String == "make_picture")
        #expect(tools[0]["description"] as? String == "Makes one")
        #expect((tools[0]["inputSchema"] as? [String: Any])?["type"] as? String == "object")
        let bareSchema = try #require(tools[1]["inputSchema"] as? [String: Any])
        #expect(bareSchema["type"] as? String == "object")
        #expect(bareSchema["properties"] is [String: Any])
    }

    @Test func toolsCallRoundTrip() async throws {
        let seen = Box<MCPCall?>(nil)
        let f = try Fixture(tools: []) { call in
            seen.value = call
            return MCPResult(text: "hello", images: [MCPImage(base64: "QUJD", mimeType: "image/png")], isError: true)
        }
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"draw","arguments":{"z":1,"a":{"url":"http://x/y","b":[true,null,"s"]}}}}"#)
        #expect(r.status == 200)
        let result = try #require(r.json?["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(content.count == 2)
        #expect(content[0]["type"] as? String == "text")
        #expect(content[0]["text"] as? String == "hello")
        #expect(content[1]["type"] as? String == "image")
        #expect(content[1]["data"] as? String == "QUJD")
        #expect(content[1]["mimeType"] as? String == "image/png")

        let call = try #require(seen.value)
        #expect(call.name == "draw")
        #expect(call.argumentsJSON == #"{"a":{"b":[true,null,"s"],"url":"http://x/y"},"z":1}"#)
        guard case .object(let o) = call.arguments else { Issue.record("arguments not an object"); return }
        #expect(o["z"] == .number(1))

        // Absent arguments become an empty object.
        _ = try await f.send(body: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"noargs"}}"#)
        #expect(seen.value?.arguments == .object([:]))
        #expect(seen.value?.argumentsJSON == "{}")
    }

    @Test func slowHandlerStillAnswers() async throws {
        let f = try Fixture { _ in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return MCPResult(text: "late")
        }
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{}}}"#)
        let content = try #require((r.json?["result"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(content[0]["text"] as? String == "late")
    }

    @Test func getIs405() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send("GET")
        #expect(r.status == 405)
        #expect(r.data.isEmpty)
        let d = try await f.send("DELETE")
        #expect(d.status == 405)
    }

    @Test func wrongSecretIs401() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, secret: "nope")
        #expect(r.status == 401)
        #expect(r.data.isEmpty)
    }

    @Test func unknownKeyIs404() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, key: "missing-" + UUID().uuidString)
        #expect(r.status == 404)
        f.server.unregister(key: f.key)
        let r2 = try await f.send(body: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(r2.status == 404)
    }

    @Test func unknownMethodAndBadJSON() async throws {
        let f = try Fixture()
        defer { f.server.stop() }
        let r = try await f.send(body: #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
        #expect(r.status == 200)
        #expect((r.json?["error"] as? [String: Any])?["code"] as? Int == -32601)
        let p = try await f.send(body: #"{"jsonrpc":"2.0","id":4,"method":"ping"}"#)
        #expect((p.json?["result"] as? [String: Any])?.isEmpty == true)
        let bad = try await f.send(body: "{not json")
        #expect(bad.status == 400)
        #expect(bad.data.isEmpty)
    }

    @Test func parallelCallsBothAnswer() async throws {
        let f = try Fixture { call in
            try? await Task.sleep(nanoseconds: 200_000_000)
            return MCPResult(text: "done " + call.name)
        }
        defer { f.server.stop() }
        @Sendable func body(_ n: String) -> String {
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(n)","arguments":{}}}"#
        }
        async let a = f.send(body: body("one"))
        async let b = f.send(body: body("two"))
        let (ra, rb) = try await (a, b)
        func text(_ r: Reply) -> String? {
            ((r.json?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
        }
        #expect(text(ra) == "done one")
        #expect(text(rb) == "done two")
    }

    @Test func updateChangesToolsList() async throws {
        let f = try Fixture(tools: [ToolSpec(name: "a", description: "A", parameters: .object([:]))])
        defer { f.server.stop() }
        func names(_ r: Reply) -> [String] {
            (((r.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        }
        let list = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        #expect(names(try await f.send(body: list)) == ["a"])
        f.server.update(key: f.key, tools: [ToolSpec(name: "b", description: "B", parameters: .object([:])),
                                            ToolSpec(name: "c", description: "C", parameters: .object([:]))])
        #expect(names(try await f.send(body: list)) == ["b", "c"])
    }
}
