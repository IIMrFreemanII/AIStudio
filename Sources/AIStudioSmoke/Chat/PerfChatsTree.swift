import AIStudioAppCore
import AppKit
import ChatKit
import Foundation
import LLMClient
import MGChat
import QuartzCore

extension SmokeTest {
    /// `--perf-chats` and `--perf-stream` with the chat flag on: the same chats and steps as the SwiftUI runs, timed
    /// on the MetalGraphics chat. A switch is timed from `activateChat` on main to the window's thread having laid out
    /// and drawn the frame with the chat in front; a scroll step from the wheel's scroll to its frame drawn.
    static func runPerfChatsTree(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[perf] \(s)"); fflush(stdout) }
        func settle(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        let probe = ChatPerfProbe.shared
        /// Runs `change` and waits for the window's thread to measure `key` again; its seconds.
        func measured(_ key: String, timeout: Double = 10, _ change: () -> Void) async -> Double? {
            let before = probe.measured(key).count
            change()
            let deadline = CACurrentMediaTime() + timeout
            while CACurrentMediaTime() < deadline {
                let m = probe.measured(key)
                if m.count > before { return m.seconds }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return nil
        }
        func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }
        func summary(_ xs: [Double]) -> String {
            let s = xs.sorted()
            guard !s.isEmpty else { return "none" }
            let p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            return "median \(ms(s[s.count / 2])), p95 \(ms(p95)), max \(ms(s.last!)), "
                + "\(s.filter { $0 > 1.0 / 60 }.count)/\(s.count) over 16 ms"
        }
        func place(_ chat: UUID) async -> ChatPerfProbe.Place? {
            await withCheckedContinuation { c in probe.place(chat: chat.uuidString) { c.resume(returning: $0) } }
        }
        let pairs = Int(argument("--perf-chats") ?? "") ?? 30
        await settle(1.0)
        // The window in front: a covered window's tree is not drawn (macOS stops its frames).
        NSApp.activate(ignoringOtherApps: true)
        let window = NSApp.windows.first { $0.isVisible && $0.frame.width >= 900 }
        let level = window?.level
        window?.level = .floating
        window?.orderFrontRegardless()
        defer { if let level { window?.level = level } }
        await settle(0.5)
        say("MetalGraphics chat (the chat flag is on), timed on the window's thread: the surfaces built, then the frame from its start to its end; the window is \(window?.occlusionState.contains(.visible) == true ? "visible" : "covered")")
        let a = ChatDocument(transcript: perfTranscript(title: "Perf A", pairs: pairs, seed: 1))
        let b = ChatDocument(transcript: perfTranscript(title: "Perf B", pairs: pairs, seed: 2))
        model.chats += [a, b]
        let chars = a.transcript.turns.reduce(0) { $0 + $1.text.count + ($1.reasoning?.count ?? 0) }
        say("\(pairs) question/answer pairs per chat, \(chars / 1024) KB of text each")

        var builds: [Double] = [], frames: [Double] = []
        func switchTo(_ id: UUID) async -> Double? {
            guard model.activeChatID != id else { return nil }
            let t = await measured("front:" + id.uuidString) {
                model.chatsModel.activateChat(id)
                ChatBridge.current?.places()
            }
            if t == nil {
                say("  no frame for \(id.uuidString.prefix(8)): in front \(model.activeChatID == id), the Centre's front \(ChatSurfaceStore.shared.centre.front.prefix(8)), kept \(ChatSurfaceStore.shared.centre.kept.count)")
            } else {
                let p = probe.parts("front:" + id.uuidString)
                builds.append(p.before)
                frames.append(p.frame)
            }
            return t
        }
        func parts() -> String {
            let b = builds.sorted(), f = frames.sorted()
            defer { builds = []; frames = [] }
            guard !b.isEmpty else { return "" }
            return " (building \(ms(b[b.count / 2])), the frame \(ms(f[f.count / 2]))"
        }
        _ = await switchTo(a.id)
        await settle(0.8)
        var switches: [Double] = []
        for i in 0..<12 {
            if let t = await switchTo(i % 2 == 0 ? b.id : a.id) { switches.append(t) } else { say("a switch was not drawn") }
            await settle(0.4)
        }
        say("switch: " + summary(Array(switches.dropFirst(2))) + parts())

        let more = (3...6).map { ChatDocument(transcript: perfTranscript(title: "Perf \($0)", pairs: pairs, seed: $0)) }
        model.chats += more
        let ring = [a, b] + more
        var cold: [Double] = []
        for i in 0..<12 {
            if let t = await switchTo(ring[i % ring.count].id) { cold.append(t) }
            await settle(0.4)
        }
        say("open a chat not used lately: " + summary(Array(cold.dropFirst(2))) + parts())

        let e1 = ChatDocument(transcript: LLMClient.ChatTranscript(title: "Empty 1", serverID: "perf", modelID: "perf-model"))
        let e2 = ChatDocument(transcript: LLMClient.ChatTranscript(title: "Empty 2", serverID: "perf", modelID: "perf-model"))
        // Each made recent as it comes: the recent chats are kept to a few, and an unused new one would drop out.
        model.chats.append(e1)
        model.chatsModel.activateChat(e1.id)
        model.chats.append(e2)
        model.chatsModel.activateChat(e2.id)
        var empty: [Double] = []
        for i in 0..<12 {
            if let t = await switchTo(i % 2 == 0 ? e1.id : e2.id) { empty.append(t) }
            await settle(0.4)
        }
        say("switch between empty chats: " + summary(Array(empty.dropFirst(2))) + parts())
        model.chatsModel.openChat(a.id)
        _ = await switchTo(a.id)
        await settle(0.5)
        if CommandLine.arguments.contains("--perf-switch-only") { return true }
        guard let shown = model.activeChat else { say("no chat in front"); return false }

        if CommandLine.arguments.contains("--perf-stream") {
            return await perfStreamTree(shown, say: say, place: place)
        }

        // Scrolling: top to bottom, 120 pt a step, as the wheel does.
        let chat = shown.id.uuidString
        _ = await measured("scroll:" + chat) { probe.scroll(chat: chat, toBottom: false) }
        await settle(0.5)
        var steps: [Double] = []
        var last = await place(shown.id)
        while let p = last, p.offset < p.scrollable - 1, steps.count < 20000 {
            if let t = await measured("scroll:" + chat, { probe.scroll(chat: chat, by: 120) }) { steps.append(t) } else { break }
            last = await place(shown.id)
        }
        let end = await place(shown.id)
        say("scroll (\(steps.count) steps of 120 pt, document \(Int(end?.scrollable ?? 0)) pt): " + summary(steps))
        say("total scroll time \(ms(steps.reduce(0, +)))")
        return !steps.isEmpty
    }

    /// `--perf-stream` on the MetalGraphics chat: a reply streamed at 20 updates a second must keep the end in view;
    /// after a scroll up mid-reply the view must stay where it was put.
    static func perfStreamTree(_ doc: ChatDocument, say: (String) -> Void,
                               place: (UUID) async -> ChatPerfProbe.Place?) async -> Bool {
        func settle(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        var reply = ChatTurn(role: .assistant, text: "")
        reply.model = "perf-model"
        doc.transcript.append(reply)
        doc.liveTurnID = reply.id
        await settle(0.5)
        let words = perfAnswer(7).split(separator: " ", omittingEmptySubsequences: false)
        var i = 0
        func push(_ n: Int) {
            let chunk = words[i..<min(i + n, words.count)].joined(separator: " ") + " "
            i = (i + n) % max(words.count - n, 1)
            doc.transcript.update(reply.id) { $0.text += chunk }
        }
        let start = await place(doc.id)?.scrollable ?? 0
        var followed = 0
        for _ in 0..<80 {
            push(6)
            await settle(0.05)
            if let p = await place(doc.id), p.distanceFromEnd < 120 { followed += 1 }
        }
        let grew = (await place(doc.id)?.scrollable ?? 0) - start
        say("streaming, following: \(followed)/80 updates with the end in view (the transcript grew \(Int(grew)) pt)")
        guard grew > 300 else { say("the transcript didn't grow: not the chat on screen"); doc.liveTurnID = nil; return false }
        ChatPerfProbe.shared.scroll(chat: doc.id.uuidString, by: -1500)
        await settle(0.3)
        let up = await place(doc.id)?.offset ?? 0
        say("scrolled up: \(Int(await place(doc.id)?.distanceFromEnd ?? 0)) pt above the end")
        var drift: Float = 0
        for _ in 0..<40 {
            push(6)
            await settle(0.05)
            if let p = await place(doc.id) { drift = max(drift, abs(p.offset - up)) }
        }
        say("after scrolling up: the view moved \(Int(drift)) pt in 40 updates (0 = stayed put), "
            + "\(Int(await place(doc.id)?.distanceFromEnd ?? 0)) pt above the end")
        doc.liveTurnID = nil
        return followed >= 70 && drift < 40
    }
}
