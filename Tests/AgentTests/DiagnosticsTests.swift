import Foundation
import Testing
@testable import Agent

struct DiagnosticsTests {
    let root = URL(fileURLWithPath: "/proj")
    func D(_ p: String, _ l: Int, _ c: Int?, _ s: String, _ m: String) -> DiagnosticsTool.Diagnostic {
        .init(path: p, line: l, column: c, severity: s, message: m)
    }

    @Test func parsesSwiftAndRust() {
        let out = """
        /proj/Sources/a.swift:3:14: error: cannot convert value of type 'String' to specified type 'Int'
        let x: Int = "a"
                     ^
        /proj/Sources/a.swift:3:14: note: something
        /proj/Sources/b.swift:9:2: warning: variable 'y' was never used
        /proj/Sources/b.swift:9:2: warning: variable 'y' was never used
        src/main.rs:1:5: error[E0308]: mismatched types
        """
        #expect(DiagnosticsTool.parse(out, root: root) == [
            D("Sources/a.swift", 3, 14, "error", "cannot convert value of type 'String' to specified type 'Int'"),
            D("Sources/b.swift", 9, 2, "warning", "variable 'y' was never used"),
            D("src/main.rs", 1, 5, "error", "mismatched types"),
        ])
    }

    @Test func parsesTscPyrightRuffGoCompileall() {
        #expect(DiagnosticsTool.parse("src/a.ts(10,5): error TS2322: Type 'string' is not assignable to type 'number'.", root: root)
                == [D("src/a.ts", 10, 5, "error", "TS2322: Type 'string' is not assignable to type 'number'.")])
        #expect(DiagnosticsTool.parse("  /proj/m.py:4:9 - error: \"x\" is not defined (reportUndefinedVariable)\n  /proj/m.py:5:1 - information: hi", root: root)
                == [D("m.py", 4, 9, "error", "\"x\" is not defined (reportUndefinedVariable)")])
        #expect(DiagnosticsTool.parse("m.py:1:8: F401 `os` imported but unused", root: root)
                == [D("m.py", 1, 8, "error", "F401 `os` imported but unused")])
        #expect(DiagnosticsTool.parse("./main.go:7:2: undefined: foo", root: root) == [D("main.go", 7, 2, "error", "undefined: foo")])
        let py = """
        *** Error compiling './bad.py'...
          File "./bad.py", line 1
            def f(:
                  ^
        SyntaxError: invalid syntax
        """
        #expect(DiagnosticsTool.parse(py, root: root) == [D("bad.py", 1, nil, "error", "SyntaxError: invalid syntax")])
    }

    func folder(_ files: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in files { try "x".write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8) }
        return dir.resolvingSymlinksInPath()
    }

    @Test func detection() throws {
        #expect(DiagnosticsTool.detect(root: try folder(["Package.swift"]))?.kind == .swift)
        #expect(DiagnosticsTool.detect(root: try folder(["tsconfig.json"]))?.kind == .typescript)
        #expect(DiagnosticsTool.detect(root: try folder(["go.mod"]))?.kind == .go)
        #expect(DiagnosticsTool.detect(root: try folder(["Cargo.toml"]))?.kind == .rust)
        #expect(DiagnosticsTool.detect(root: try folder(["a.py"]))?.kind == .python)
        #expect(DiagnosticsTool.detect(root: try folder([])) == nil)
        let x = try folder([])
        try FileManager.default.createDirectory(at: x.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        #expect(DiagnosticsTool.detect(root: x)?.kind == .xcode)
    }

    @Test func nothingDetectedIsAnError() async throws {
        let ctx = ToolContext(root: try folder([]))
        await #expect(throws: ToolError.self) { _ = try await DiagnosticsTool().run(ToolArgs([:]), ctx) }
    }

    @Test func brokenPythonFile() async throws {
        let dir = try folder([])
        try "def f(:\n    pass\n".write(to: dir.appendingPathComponent("bad.py"), atomically: true, encoding: .utf8)
        let out = try await DiagnosticsTool().run(ToolArgs([:]), ToolContext(root: dir))
        #expect(!out.isError)
        #expect(out.text.contains("bad.py:1"), Comment(rawValue: out.text))
        #expect(out.text.contains("1 error") || out.text.contains("errors"))
    }

    @Test func swiftPackageTypeError() async throws {
        let dir = try folder([])
        try "// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"T\", targets: [.executableTarget(name: \"T\", path: \"Sources\")])\n"
            .write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "let x: Int = \"a\"\nprint(x)\n".write(to: dir.appendingPathComponent("Sources/main.swift"), atomically: true, encoding: .utf8)
        let out = try await DiagnosticsTool().run(ToolArgs([:]), ToolContext(root: dir))
        #expect(out.text.hasPrefix("1 error"), Comment(rawValue: out.text))
        #expect(out.text.contains("Sources/main.swift:1:"), Comment(rawValue: out.text))
        #expect(!out.isError)
    }
    @Test func swiftPackageInTheSandbox() async throws {
        let dir = try folder([])
        try "// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"T\", targets: [.executableTarget(name: \"T\", path: \"Sources\")])\n"
            .write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "let x: Int = \"a\"\nprint(x)\n".write(to: dir.appendingPathComponent("Sources/main.swift"), atomically: true, encoding: .utf8)
        let ctx = ToolContext(root: dir)
        ctx.sandbox = CommandSandbox.forProject(dir)
        let out = try await DiagnosticsTool().run(ToolArgs([:]), ctx)
        #expect(out.text.hasPrefix("1 error"), Comment(rawValue: out.text))
        #expect(out.text.contains("--disable-sandbox"), Comment(rawValue: out.text))
    }

    @Test func innerSandboxFlags() {
        #expect(CommandSandbox.withoutInnerSandbox("swift build 2>&1") == "swift build --disable-sandbox 2>&1")
        #expect(CommandSandbox.withoutInnerSandbox("swift test") == "swift test --disable-sandbox")
        #expect(CommandSandbox.withoutInnerSandbox("swift build --disable-sandbox") == "swift build --disable-sandbox")
        #expect(CommandSandbox.withoutInnerSandbox("xcodebuild -quiet build") == "xcodebuild -IDEPackageSupportDisableManifestSandbox=YES -quiet build")
        #expect(CommandSandbox.withoutInnerSandbox("swiftlint") == "swiftlint")
        #expect(CommandSandbox.looksNested("sandbox-exec: sandbox_apply: Operation not permitted"))
    }
}
