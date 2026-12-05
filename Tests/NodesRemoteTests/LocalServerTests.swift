import Foundation
@testable import NodesRemote
import Testing

@MainActor
struct LocalServerTests {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("localserver-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func findsUVOnPath() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let uv = dir.appendingPathComponent("uv")
        try "#!/bin/sh\n".write(to: uv, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        let server = LocalServer(root: dir, llamaRoot: dir, environment: ["PATH": dir.path])
        #expect(server.uvPath?.path == uv.path)
        // Nothing on PATH: only the fixed folders, where this test's name can't be found.
        #expect(LocalServer.locate("uv-does-not-exist-\(UUID().uuidString)", environment: ["PATH": dir.path]) == nil)
    }

    @Test func rootAndPathsFollowTheEnvironment() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = LocalServer(llamaRoot: dir, environment: ["AISTUDIO_LOCAL_LLM_ROOT": dir.path])
        #expect(server.root.path == dir.path)
        #expect(server.modelsDir.path == dir.appendingPathComponent("models").path)
        #expect(server.dataDir.path == dir.appendingPathComponent("data").path)
        #expect(server.tokenFile.lastPathComponent == "token")
        #expect(server.logURL.lastPathComponent == "server.log")
        #expect(server.pidFile.lastPathComponent == "server.pid")
        try "abc  extra\n".write(to: server.tokenFile, atomically: true, encoding: .utf8)
        #expect(server.token == "abc")
    }

    @Test func serverDirNeedsTheMainModule() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["AISTUDIO_LOCAL_SERVER_DIR": dir.path]
        let empty = LocalServer(root: dir, llamaRoot: dir, environment: env)
        #expect(empty.serverDir == nil)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("aistudio_gpu"), withIntermediateDirectories: true)
        try "".write(to: dir.appendingPathComponent("aistudio_gpu/__main__.py"), atomically: true, encoding: .utf8)
        let full = LocalServer(root: dir, llamaRoot: dir, environment: env)
        #expect(full.serverDir?.path == dir.path)
    }

    @Test func llamaCommitComesFromTheCurrentLink() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let commit = dir.appendingPathComponent("abcdef1234567")
        try FileManager.default.createDirectory(at: commit.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let bin = commit.appendingPathComponent("bin/llama-server")
        try "#!/bin/sh\n".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let server = LocalServer(root: dir, llamaRoot: dir, environment: [:])
        #expect(server.llamaCommit == nil)
        #expect(server.llamaServer == nil)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("current").path, withDestinationPath: commit.path)
        #expect(server.llamaCommit == "abcdef1234567")
        server.recheck()
        #expect(server.llamaServer != nil)
    }

    @Test func freePortIsPositive() throws {
        guard let port = LocalServer.freePort() else { return }  // binding may be refused in a sandbox
        #expect(port > 0)
    }
}
