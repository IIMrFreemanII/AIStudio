import Foundation
import Testing
@testable import Agent
@testable import LLMClient

private let stdioServer = #"""
import sys, json, time
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
roots = None
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def tool(n, d="d"):
    return {"name": n, "description": d, "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}
def text(i, t, err=False):
    send({"jsonrpc": "2.0", "id": i, "result": {"content": [{"type": "text", "text": t}], "isError": err}})
for line in sys.stdin:
    msg = json.loads(line)
    m = msg.get("method")
    if m == "initialize":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
              "serverInfo": {"name": "fx", "version": "1"}, "instructions": "Fixture server.\nSecond line."}})
    elif m == "notifications/initialized":
        send({"jsonrpc": "2.0", "id": "r1", "method": "roots/list"})
    elif m == "tools/list":
        cur = (msg.get("params") or {}).get("cursor")
        if cur is None:
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"tools": [tool("echo"), tool("image")], "nextCursor": "p2"}})
        else:
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"tools": [tool("fail"), tool("slow"), tool("roots"), tool("die")]}})
    elif m == "tools/call":
        p = msg["params"]; n = p["name"]; a = p.get("arguments") or {}
        if n == "echo": text(msg["id"], a.get("text", ""))
        elif n == "image":
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"content": [{"type": "image", "data": PNG, "mimeType": "image/png"}]}})
        elif n == "fail": text(msg["id"], "it broke", True)
        elif n == "slow": time.sleep(5); text(msg["id"], "late")
        elif n == "roots": text(msg["id"], json.dumps(roots))
        elif n == "die":
            sys.stderr.write("fixture exploded\n"); sys.stderr.flush(); sys.exit(3)
    elif msg.get("id") == "r1":
        roots = msg.get("result")
"""#

private let httpServer = #"""
import sys, json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
def tool(n):
    return {"name": n, "description": "d", "inputSchema": {"type": "object", "properties": {}}}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        m = body.get("method")
        if m == "initialize":
            out = json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "h", "version": "1"}}}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Mcp-Session-Id", "sess-123"); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
        elif m == "tools/list":
            out = json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": {"tools": [tool("who")]}}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
        elif m == "tools/call":
            info = "session=%s version=%s x=%s" % (self.headers.get("Mcp-Session-Id"), self.headers.get("MCP-Protocol-Version"), self.headers.get("X-Test"))
            ev1 = {"jsonrpc": "2.0", "method": "notifications/message", "params": {}}
            ev2 = {"jsonrpc": "2.0", "id": body["id"], "result": {"content": [{"type": "text", "text": info}]}}
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            self.wfile.write(("event: message\ndata: " + json.dumps(ev1) + "\n\n").encode())
            self.wfile.write(("event: message\n" + "".join("data: " + l + "\n" for l in json.dumps(ev2, indent=1).split("\n")) + "\n").encode())
            self.wfile.flush()
        else:
            self.send_response(202); self.send_header("Content-Length", "0"); self.end_headers()
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
sys.stdout.write(str(srv.server_address[1]) + "\n"); sys.stdout.flush()
srv.serve_forever()
"""#

/// A temp folder holding fixture scripts.
private struct Fixture {
    let dir: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func script(_ name: String, _ source: String) throws -> String {
        let url = dir.appendingPathComponent("mcp-fixture-\(name).py")
        try source.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }
    func cleanup() { try? FileManager.default.removeItem(at: dir) }

    func stdioConfig(name: String = "fx") throws -> MCPServerConfig {
        MCPServerConfig(name: name, scope: .app, transport: .stdio(command: "/usr/bin/python3", args: ["-u", try script("stdio", stdioServer)], env: [:], cwd: nil))
    }
}

/// The HTTP fixture running; its port.
private final class HTTPFixture {
    let process = Process()
    let port: Int
    init(_ path: String) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        var data = Data()
        while !data.contains(0x0A) {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            data.append(d)
        }
        port = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
    func stop() { process.terminate() }
}

struct MCPClientTests {
    @Test func stdioConnectListAndCall() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let client = MCPClient(config: try fx.stdioConfig(), root: fx.dir)
        try await client.start()
        defer { Task { await client.stop() } }
        #expect(await client.instructions == "Fixture server.\nSecond line.")
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["echo", "image", "fail", "slow", "roots", "die"])
        let echo = try await client.call("echo", arguments: .object(["text": .string("hi there")]), timeout: 10)
        #expect(echo.text == "hi there" && !echo.isError && echo.images.isEmpty)
        let image = try await client.call("image", arguments: .object([:]), timeout: 10)
        #expect(image.images.count == 1 && image.images[0].hasPrefix("data:image/png;base64,iVBOR"))
        let fail = try await client.call("fail", arguments: .object([:]), timeout: 10)
        #expect(fail.isError && fail.text == "it broke")
    }

    @Test func stopEndsTheServersChildren() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        // Like npx: a launcher whose child keeps running (here a `sleep` the server process inherits as its child).
        let marker = "301.\(Int.random(in: 100...999))"
        let server = try fx.script("stdio", stdioServer)
        let config = MCPServerConfig(name: "fx", scope: .app,
                                     transport: .stdio(command: "/bin/sh", args: ["-c", "sleep \(marker) & exec /usr/bin/python3 -u \(server)"],
                                                       env: [:], cwd: nil))
        let client = MCPClient(config: config, root: fx.dir)
        try await client.start()
        func sleeping() -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-f", "sleep \(marker)"]
            p.standardOutput = Pipe()
            try? p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        #expect(sleeping())
        await client.stop()
        var gone = false
        for _ in 0..<30 where !gone {
            try await Task.sleep(for: .milliseconds(100))
            gone = !sleeping()
        }
        #expect(gone)
    }

    @Test func stdioTimeout() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let client = MCPClient(config: try fx.stdioConfig(), root: fx.dir)
        try await client.start()
        defer { Task { await client.stop() } }
        await #expect(throws: MCPError.timeout("tools/call")) {
            _ = try await client.call("slow", arguments: .object([:]), timeout: 1)
        }
    }

    @Test func stdioRoots() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let client = MCPClient(config: try fx.stdioConfig(), root: fx.dir)
        try await client.start()
        defer { Task { await client.stop() } }
        var text = "null"
        for _ in 0..<20 {  // the server asks after `initialized`; its answer may need a moment
            text = try await client.call("roots", arguments: .object([:]), timeout: 10).text
            if text != "null" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let roots = try #require(obj["roots"] as? [[String: Any]])
        #expect(roots.count == 1)
        #expect(roots[0]["uri"] as? String == "file://" + fx.dir.path)
        #expect(roots[0]["name"] as? String == fx.dir.lastPathComponent)
    }

    @Test func processExitFailsPendingCalls() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let client = MCPClient(config: try fx.stdioConfig(), root: fx.dir)
        try await client.start()
        do {
            _ = try await client.call("die", arguments: .object([:]), timeout: 10)
            Issue.record("the call should fail")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("the MCP server fx exited (status 3)"))
            #expect(message.contains("fixture exploded"))
        }
        #expect(await !client.isAlive)
        await client.stop()
    }

    @Test func httpConnectListAndCallOverSSE() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let server = try HTTPFixture(try fx.script("http", httpServer))
        defer { server.stop() }
        #expect(server.port > 0)
        let config = MCPServerConfig(name: "web", scope: .app,
                                     transport: .http(url: "http://127.0.0.1:\(server.port)/mcp", headers: ["X-Test": "${MCPTEST_UNSET_VAR:-fallback}"]))
        let client = MCPClient(config: config, root: nil)
        try await client.start()
        defer { Task { await client.stop() } }
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["who"])
        let r = try await client.call("who", arguments: .object([:]), timeout: 10)
        #expect(r.text == "session=sess-123 version=2025-06-18 x=fallback")
    }

    @Test func parseConfig() throws {
        let json = #"""
        {"mcpServers": {
          "a": {"command": "npx", "args": ["-y", "pkg"], "env": {"K": "v"}, "cwd": "sub", "timeout": 30},
          "b": {"url": "https://x.test/mcp", "headers": {"Authorization": "Bearer ${TOKEN}"}},
          "c": {"type": "sse", "url": "https://x.test/sse"},
          "d": {"command": "off", "disabled": true},
          "e": {"type": "http", "url": "https://y.test"},
          "f": {}
        }}
        """#
        let r = MCPConfig.parse(Data(json.utf8), scope: .project)
        #expect(r.servers.map(\.name) == ["a", "b", "e"])
        #expect(r.servers[0].transport == .stdio(command: "npx", args: ["-y", "pkg"], env: ["K": "v"], cwd: "sub"))
        #expect(r.servers[0].timeout == 30 && r.servers[0].scope == .project)
        #expect(r.servers[1].transport == .http(url: "https://x.test/mcp", headers: ["Authorization": "Bearer ${TOKEN}"]))
        #expect(r.errors["c"] == "SSE servers aren't supported; use streamable HTTP")
        #expect(r.errors["f"] != nil && r.errors["d"] == nil)
        #expect(r.servers[0].key != r.servers[1].key)
        let changed = MCPConfig.parse(Data(json.replacingOccurrences(of: "\"pkg\"", with: "\"other\"").utf8), scope: .project)
        #expect(changed.servers[0].key != r.servers[0].key && changed.servers[1].key == r.servers[1].key)
        let bad = MCPConfig.parse(Data("{nope".utf8), scope: .app)
        #expect(bad.servers.isEmpty && bad.errors["(file)"] != nil)
    }

    @Test func expandVariables() {
        let env = ["HOME_X": "/h", "EMPTY": ""]
        #expect(MCPConfig.expand("${HOME_X}/bin", env: env) == "/h/bin")
        #expect(MCPConfig.expand("${NOPE}x", env: env) == "x")
        #expect(MCPConfig.expand("${NOPE:-dflt}", env: env) == "dflt")
        #expect(MCPConfig.expand("${HOME_X:-dflt}", env: env) == "/h")
        #expect(MCPConfig.expand("${EMPTY:-dflt}", env: env) == "dflt")
        #expect(MCPConfig.expand("a$b ${", env: env) == "a$b ${")
    }

    @Test func toolNames() {
        #expect(MCPTool.mcpName("my server", "do.thing") == "mcp__my_server__do_thing")
        #expect(MCPTool.mcpName("gh-1", "list_x") == "mcp__gh-1__list_x")
        let long1 = MCPTool.mcpName("server", String(repeating: "a", count: 80) + "1")
        let long2 = MCPTool.mcpName("server", String(repeating: "a", count: 80) + "2")
        #expect(long1.count == 64 && long2.count == 64 && long1 != long2)
        #expect(long1.hasPrefix("mcp__server__aaa"))
    }

    @Test func trustFollowsTheFile() throws {
        let suite = "mcp-trust-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-fixture-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = MCPTrust(defaults: defaults)
        #expect(trust.isTrusted(root))  // no .mcp.json
        let file = MCPConfig.projectFile(root)
        try #"{"mcpServers": {}}"#.write(to: file, atomically: true, encoding: .utf8)
        #expect(!trust.isTrusted(root))
        trust.trust(root)
        #expect(trust.isTrusted(root))
        try #"{"mcpServers": {"x": {"command": "y"}}}"#.write(to: file, atomically: true, encoding: .utf8)
        #expect(!trust.isTrusted(root))
        trust.trust(root)
        #expect(trust.isTrusted(root))
        trust.revoke(root)
        #expect(!trust.isTrusted(root))
    }

    @Test func hubReturnsToolsAndRecordsFailures() async throws {
        let fx = try Fixture()
        defer { fx.cleanup() }
        let good = try fx.stdioConfig(name: "fx server")
        let bad = MCPServerConfig(name: "missing", scope: .app,
                                  transport: .stdio(command: "/nonexistent/mcp-fixture-nothing", args: [], env: [:], cwd: nil))
        let hub = MCPHub()
        let (tools, groups) = await hub.tools(for: [good, bad], root: fx.dir, timeout: 15)
        #expect(tools.count == 6)
        #expect(tools.first?.name == "mcp__fx_server__echo")
        #expect(groups.count == 1)
        #expect(groups[0].name == "mcp_fx_server" && groups[0].summary == "Fixture server." && groups[0].tools.count == 6)
        #expect(await hub.status[good.key] == .connected(tools: 6))
        if case .failed(let why)? = await hub.status[bad.key] {
            #expect(why.contains("exited"))
        } else {
            Issue.record("the missing server should be .failed")
        }
        // A tool runs through the hub's connection.
        let echo = try #require(tools.first)
        let out = try await echo.run(ToolArgs(["text": "via tool"]), ToolContext(root: fx.dir))
        #expect(out.text == "via tool")
        let preview = try echo.preview(ToolArgs(["text": "x"]), ToolContext(root: fx.dir))
        #expect(preview.kind == .run && preview.command == "mcp__fx_server__echo" && preview.title == "fx server: echo")
        // Asking again reuses the connection.
        let again = await hub.tools(for: [good], root: fx.dir, timeout: 15)
        #expect(again.tools.count == 6)
        await hub.shutdown()
    }
}
