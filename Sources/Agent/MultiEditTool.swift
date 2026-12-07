import Foundation
import LLMClient

/// Several exact-text replacements in one file in one call: applied in order on the text in memory, all or nothing.
public struct MultiEditTool: AgentTool {
    public init() {}
    public let name = "multi_edit"
    public let description = "Make several exact-text replacements in one file at once, applied in order; all succeed or none are applied. Each edit is like edit_file (old_string must match exactly and once unless replace_all). Read the file first unless you have seen its exact text."
    public var parameters: JSONValue {
        let str = JSONValue.object(["type": .string("string")])
        return .object([
            "type": .string("object"),
            "required": .array([.string("path"), .string("edits")]),
            "properties": .object([
                "path": .object(["type": .string("string"), "description": .string("File path")]),
                "edits": .object([
                    "type": .string("array"), "description": .string("The replacements, in order"),
                    "items": .object([
                        "type": .string("object"),
                        "required": .array([.string("old_string"), .string("new_string")]),
                        "properties": .object(["old_string": str, "new_string": str,
                                               "replace_all": .object(["type": .string("boolean")])]),
                    ]),
                ]),
            ]),
        ])
    }
    public let effect = ToolEffect.edit

    struct Edit { var old: String; var new: String; var all: Bool }

    /// The `edits` argument: an array of objects, or (some models) the same array as a JSON string.
    static func edits(_ args: ToolArgs) throws -> [Edit] {
        var value = args.raw["edits"]
        if let s = value as? String {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) else {
                throw ToolError("edits isn't a JSON array: \(s.prefix(200))")
            }
            value = obj
        }
        guard let list = value as? [Any] else { throw ToolError("missing \"edits\" (an array of {old_string, new_string})") }
        if list.isEmpty { throw ToolError("edits is empty") }
        return try list.enumerated().map { i, item in
            guard let d = item as? [String: Any], let old = d["old_string"] as? String, let new = d["new_string"] as? String else {
                throw ToolError("edit \(i + 1) of \(list.count): needs old_string and new_string")
            }
            return Edit(old: old, new: new, all: ToolArgs.flag(d["replace_all"]) ?? false)
        }
    }

    func apply(_ args: ToolArgs, _ ctx: ToolContext) throws -> (url: URL, before: String, after: String, count: Int) {
        let url = ctx.resolve(try args.required("path"))
        let edits = try Self.edits(args)
        guard let before = try? String(contentsOf: url, encoding: .utf8) else { throw ToolError("can't read \(ctx.display(url))") }
        var text = before
        let n = edits.count
        for (i, e) in edits.enumerated() {
            let at = "edit \(i + 1) of \(n): "
            guard e.old != e.new else { throw ToolError(at + "old_string and new_string are the same") }
            let count = text.components(separatedBy: e.old).count - 1
            if e.old.isEmpty || count == 0 { throw ToolError(at + "old_string isn't in \(ctx.display(url)) (it must match exactly)") }
            if count > 1, !e.all {
                throw ToolError(at + "old_string is in \(ctx.display(url)) \(count) times: add context to make it unique, or set replace_all")
            }
            text = e.all ? text.replacingOccurrences(of: e.old, with: e.new)
                : text.replacingCharacters(in: text.range(of: e.old)!, with: e.new)
        }
        return (url, before, text, n)
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(try args.required("path"))
        try ctx.checkFresh(url, unreadOK: true)
        let r = try apply(args, ctx)
        var p = ToolPreview(kind: .diff, title: "Edit \(ctx.display(url)) (\(r.count) changes)", paths: [url])
        p.detail = UnifiedDiff.text(r.before, r.after)
        (p.added, p.removed) = UnifiedDiff.counts(r.before, r.after)
        return p
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let url = ctx.resolve(try args.required("path"))
        try ctx.checkFresh(url, unreadOK: true)
        let r = try apply(args, ctx)
        if let cp = ctx.checkpoints, let turn = ctx.turnID { try await cp.save(url, turn: turn) }
        try r.after.write(to: url, atomically: true, encoding: .utf8)
        ctx.markRead(url)
        let (a, d) = UnifiedDiff.counts(r.before, r.after)
        return ToolOutput("Edited \(ctx.display(url)) with \(r.count) changes (+\(a) −\(d)).")
    }
}
