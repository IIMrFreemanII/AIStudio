import AIStudioLibrary
import MovieCore
import AppKit
import Foundation
import LLMClient
import UserNotifications

/// What a session is doing, for its tab, the sidebar and the dock badge.
package enum SessionStatus: String, Equatable {
    case working, waiting, failed, unread, idle
}

extension ChatTranscript {
    /// For sessions that aren't loaded: failed / unread / idle.
    var savedStatus: SessionStatus {
        if let e = turns.last?.error, e != "Stopped" { return .failed }
        if updated > (lastViewed ?? .distantPast) { return .unread }
        return .idle
    }
}

extension ChatDocument {
    /// Waiting for the user (a permission, question or plan card), working (a reply or a summary in progress), failed,
    /// unread (changed since it was last in front) or idle.
    package var status: SessionStatus {
        if permission != nil || question != nil || plan != nil || costGate != nil { return .waiting }
        if isStreaming || compacting { return .working }
        return transcript.savedStatus
    }

    /// A reply is streaming, the user is asked something, or background commands are running.
    var isBusy: Bool {
        isStreaming || permission != nil || question != nil || plan != nil || costGate != nil || !runningJobs.isEmpty
    }

    /// Short text of what the session is waiting for.
    package var pendingText: String? {
        if let p = permission { return [p.preview.title, p.preview.detail].compactMap { $0 }.joined(separator: ": ") }
        if let q = question { return q.questions.first?.question ?? "A question" }
        if plan != nil { return "A plan to approve" }
        if let g = costGate { return "\(g.estimate.title): \(CostEstimate.format(g.estimate.usd))" }
        return nil
    }
}

extension ChatsModel {
    /// A session's status as shown: the live one when it's loaded, else the saved one. The one in front is never unread.
    package func status(of doc: ChatDocument) -> SessionStatus {
        let s = doc.status
        return s == .unread && isInFront(doc) ? .idle : s
    }

    package func status(of summary: ChatSummary) -> SessionStatus {
        if let doc = (chats + host.helperChats).first(where: { $0.id == summary.id }) { return status(of: doc) }
        return summary.status
    }

    /// The session is the chat tab in front, or the helper docked next to the shown workflow.
    func isInFront(_ doc: ChatDocument) -> Bool {
        if activeChatID == doc.id { return true }
        return activeChatID == nil && host.dockedHelper === doc
    }

    /// Marks the session in front as viewed.
    package func markFrontViewed() {
        if let doc = activeChat { doc.transcript.lastViewed = Date() }
        else if let h = host.dockedHelper { h.transcript.lastViewed = Date() }
    }

    var notifySessions: Bool { AppDefaults.shared.object(forKey: "notifySessions") as? Bool ?? true }

    /// Models of every session that is working or waiting: kept warm.
    var workingModels: Set<LLMKey> {
        let now = Date()
        return Set((chats + host.helperChats).filter { doc in
            (doc.status == .working || doc.status == .waiting) && !inLongToolWait(doc, now: now)
        }.compactMap(\.modelKey))
    }

    /// The shortest time a reply's model is kept warm while the reply waits on its tools.
    package static let keepWarmToolMinimum: TimeInterval = 300

    /// How long a model is kept warm while a reply waits on its tools: about one cold start (at least 5 minutes).
    /// Keeping it up costs its GPU's price a minute; letting it go costs a cold start later. Paying for warmth only
    /// as long as a cold start takes keeps the worst case near twice the best (the 2026-12-01 3D run kept an H100 up
    /// 13 extra minutes while a mesh waited for a free L40S). After that the keepalives stop, the server shuts the
    /// GPU down after its idle time, and the next request starts the model again.
    package func keepWarmToolCap(_ key: LLMKey?) -> TimeInterval {
        max(Self.keepWarmToolMinimum, key.flatMap { llm.status($0)?.coldStart?.typicalSeconds } ?? 0)
    }

    /// The reply has been waiting on running tools for longer than `keepWarmToolCap`.
    package func inLongToolWait(_ doc: ChatDocument, now: Date = Date()) -> Bool {
        guard let since = doc.transcript.runningToolsSince else { return false }
        return now.timeIntervalSince(since) > keepWarmToolCap(doc.modelKey)
    }

    /// A session's pending card or streaming state changed: the dock badge, and a notification when it's not in front
    /// and now needs the user (or, with `finished`, has finished).
    package func sessionChanged(_ doc: ChatDocument, finished: Bool = false) {
        let front = isInFront(doc)
        if front { doc.transcript.lastViewed = Date() }
        if !Self.isAutomatedRun {
            let n = (chats + host.helperChats).filter { $0.status == .waiting }.count
            NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
        }
        guard notifySessions, !Self.isAutomatedRun, !(front && NSApp?.isActive == true) else { return }
        if doc.status == .waiting, let text = doc.pendingText {
            SessionNotifier.post(id: doc.id, title: "\u{201C}\(doc.title)\u{201D} needs you", body: text)
        } else if finished {
            let last = doc.transcript.turns.last
            if last?.error == "Stopped" { return }
            let reply = doc.transcript.turns.last { $0.role == .assistant && !$0.text.isEmpty }?.text
            let body = last?.error ?? String((reply ?? "Done.").prefix(120))
            SessionNotifier.post(id: doc.id, title: "\u{201C}\(doc.title)\u{201D} finished", body: body)
        }
    }
}

/// Posts the session notifications; clicking one opens the session.
@MainActor
enum SessionNotifier {
    private static let delegate = Delegate()
    private static var configured = false
    /// Opens a session from its notification (the app's chats; weak, the app owns them).
    static weak var chats: ChatsModel?

    static func post(id: UUID, title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        if !configured {
            configured = true
            center.delegate = delegate
        }
        let sessionID = id.uuidString
        Task {
            // Asks the first time only.
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["session": sessionID]
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .sound])
        }

        nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                                withCompletionHandler completionHandler: @escaping () -> Void) {
            let s = response.notification.request.content.userInfo["session"] as? String
            Task { @MainActor in
                if let s, let id = UUID(uuidString: s) {
                    NSApp.activate(ignoringOtherApps: true)
                    SessionNotifier.chats?.openChat(id)
                }
            }
            completionHandler()
        }
    }
}
